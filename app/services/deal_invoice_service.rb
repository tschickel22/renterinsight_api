# frozen_string_literal: true

# Creates and syncs the AR invoice that backs a closed deal.
#
# Called after a deal is GL-approved. The invoice mirrors the deal's selling price
# plus tax and add-on fees, less the buyer's trade-in, and optionally attaches a draw schedule derived from
# the location's (or company's) default DrawScheduleTemplate so the cash flow
# forecast and portal payment UI can track draws independently.
class DealInvoiceService
  # Effective fee accessors on Deal source from `category:fee` line items when present
  # (Phase 3), falling back to the deprecated columns for legacy/API deals. Mirrors the
  # original column set: setup + delivery + skirting + doc (accessories NOT billed here).
  ADDON_FEE_METHODS = %i[effective_setup_fee effective_delivery_fee effective_skirting_fee effective_doc_fee].freeze

  def initialize(deal, user: nil)
    @deal = deal
    @user = user
    @company = deal.company
  end

  PLAN_TYPES = %w[single draws financed].freeze

  # The note drafts used to carry. Notes print for the customer, so drafts now
  # carry none (staff see the awaiting-approval banner instead); approval still
  # clears this one from any draft made before that.
  PENDING_NOTE = 'Awaiting accounting approval. This invoice is made from the deal and follows it: ' \
                 'change the deal, not the invoice.'

  # Returns the existing invoice if already created; otherwise builds one, or
  # takes over the draft the deal got when it closed (see create_pending_invoice!).
  # Idempotent: safe to call repeatedly from the approve action.
  #
  # plan (from the approval screen; nil keeps the default: the location's or
  # company's default draw template, none for a cash deal):
  #   { type: 'single', due_date: }                    one payment, no draws
  #   { type: 'draws', template_id: }                  that draw template
  #   { type: 'financed', lender_amount:, lender_due_date: }
  #       the customer's share due at close, then the lender's funding as its
  #       own draw on the same invoice
  #
  # Deposits already taken on the deal are applied to the invoice.
  def create_invoice!(plan: nil)
    existing = existing_invoice
    return existing if existing

    base_date = resolve_base_date
    total = calculate_total
    schedule = plan.present? ? schedule_for_plan(plan, total, base_date) : build_schedule(resolve_template, total, base_date)
    single_due = plan.present? && plan[:type].to_s == 'single' ? (parse_date(plan[:due_date]) || base_date) : nil

    invoice = pending_invoice

    Invoice.transaction do
      invoice ||= Invoice.new(company: @company, source: @deal, billing_category: 'home_sale', sales_rep: @user)
      invoice.assign_attributes(
        contact: @deal.contact,
        deal: @deal,
        location: @deal.location,
        invoice_date: base_date,
        due_date: schedule_last_due_date(schedule) || single_due || (base_date + 30.days),
        status: 'sent',
        notes: invoice.notes.blank? || invoice.notes == PENDING_NOTE ? 'Auto-generated from deal close' : invoice.notes,
        draw_schedule: schedule
      )
      fill_line(invoice, total)
      invoice.save!

      @deal.update_columns(deal_invoice_id: invoice.id)
    end

    apply_deposits!(invoice)
    invoice
  end

  # The deal's invoice made when it closes, before accounting approves it, so
  # people can see and send it instead of making their own. It stays a draft:
  # it posts nothing (the closing entry books the sale), takes no payments
  # (money before approval is a deposit on the deal) and follows the deal.
  # Approval takes it over through create_invoice!.
  def create_pending_invoice!
    return nil if @deal.gl_posted? || existing_invoice
    return sync_pending_invoice! if pending_invoice
    # The deal already has its sale invoice, made by hand or from a quote:
    # a draft beside it billed the sale twice (Easy Homesource's D-000030,
    # INV-001000 and INV-001005, 2026-11-20).
    return nil if other_sale_invoice?

    total = pending_total
    # A deal with no price yet bills nothing; its draft comes once it has one.
    return nil unless total.positive?
    base_date = resolve_base_date
    schedule = build_schedule(resolve_template, total, base_date)
    invoice = Invoice.new(
      company: @company, source: @deal, billing_category: 'home_sale', sales_rep: @user,
      contact: @deal.contact, deal: @deal, location: @deal.location,
      invoice_date: base_date,
      due_date: schedule_last_due_date(schedule) || (base_date + 30.days),
      status: 'draft', draw_schedule: schedule
    )
    fill_line(invoice, total)
    invoice.save!
    invoice
  end

  # Brings the draft in line with the deal after the deal changes. Writes only
  # when something the invoice shows moved.
  def sync_pending_invoice!
    invoice = pending_invoice
    return nil unless invoice

    total = pending_total
    base_date = resolve_base_date
    description = invoice_line_description(total)
    line = invoice.invoice_items.first
    unchanged = invoice.invoice_items.size == 1 && line && line.amount.to_d == total && line.description == description &&
                invoice.contact_id == @deal.contact_id && invoice.location_id == @deal.location_id &&
                invoice.invoice_date == base_date
    return invoice if unchanged

    schedule = build_schedule(resolve_template, total, base_date)
    Invoice.transaction do
      invoice.assign_attributes(
        contact: @deal.contact, location: @deal.location, invoice_date: base_date,
        due_date: schedule_last_due_date(schedule) || (base_date + 30.days), draw_schedule: schedule
      )
      fill_line(invoice, total)
      invoice.save!
    end
    invoice
  end

  def other_sale_invoice?
    @company.invoices.not_deleted.where(deal_id: @deal.id).where.not(status: 'cancelled')
            .where(source_type: [nil, 'Quote']).where(billing_category: [nil, 'home_sale']).exists?
  end

  # The deal reopened or was lost before approval: its draft goes.
  def cancel_pending_invoice!(reason = 'The deal is no longer closed.')
    invoice = pending_invoice
    return nil unless invoice

    invoice.update!(status: 'cancelled', notes: [invoice.notes.presence, "Cancelled: #{reason}"].compact.join("\n\n"))
    invoice
  end

  # The draft made at close, while the deal awaits approval.
  def pending_invoice
    return @pending_invoice if defined?(@pending_invoice) && @pending_invoice&.persisted?

    @pending_invoice = @company.invoices.not_deleted.awaiting_deal_approval.where(source_id: @deal.id).order(:id).last
  end

  # Money taken on the deal before it had an invoice, applied to it oldest
  # first. Returns the total applied.
  def apply_deposits!(invoice)
    applied = 0.to_d
    @company.cash_receipts.posted.not_deleted.where(deal_id: @deal.id).where('amount_unapplied > 0')
            .order(:receipt_date, :id).each do |receipt|
      break unless invoice.reload.amount_due.to_d.positive?

      app = receipt.apply_deposit_to!(invoice, receipt.amount_unapplied, user: @user)
      applied += app.amount_applied.to_d if app
    end
    applied
  end

  # Fills an invoice's draws in order with everything paid or credited on it,
  # so the stored schedule matches the invoice whichever way the money came in
  # (deal payment, deposit, portal, card).
  def self.refresh_draws!(invoice)
    schedule = invoice.draw_schedule
    return unless schedule.is_a?(Hash) && schedule['draws'].is_a?(Array) && schedule['draws'].any?

    schedule = schedule.deep_dup
    left = invoice.amount_paid.to_d + invoice.amount_credited.to_d
    schedule['draws'].sort_by { |d| d['position'].to_i }.each do |draw|
      amount = draw['amount'].to_d
      paid = [left, amount].min
      left -= paid
      draw['paid_amount'] = paid.round(2).to_f
      draw['status'] = if amount - paid <= BigDecimal('0.001') then 'paid'
                       elsif paid.positive? then 'partial'
                       else 'pending'
                       end
    end
    invoice.update_column(:draw_schedule, schedule) if schedule != invoice.draw_schedule
  end

  # The pieces the invoice will bill, for the approval screen to show the
  # total with the tax it is about to post.
  def total_parts
    base = (@deal.try(:selling_price) || 0).to_d
    used_products_total = base.zero?
    base = (@deal.try(:calculated_value) || @deal.try(:value) || 0).to_d if used_products_total
    fees = used_products_total ? 0.to_d : ADDON_FEE_METHODS.sum { |m| (@deal.try(m) || 0).to_d }
    # Everything billed besides the price: other line items when the books
    # carry them, else the fee types.
    fees = booked_receivable + trade_credit - base if booked_receivable
    tax = billed_tax
    # Before approval nothing is posted yet: show the tax approval will post.
    unless tax.positive? || @deal.gl_posted_at.present?
      tax = Accounting::DealAccountingService.new(@deal).sales_tax_lines.sum { |l| l[:credit_amount].to_d }
    end
    # trade: what the trade-in takes off (below 0), so the parts add up to the bill.
    { base: base.round(2).to_f, fees: fees.round(2).to_f, tax: tax.round(2).to_f, trade: -trade_credit.round(2).to_f }
  end

  # The plan the approval screen starts from.
  def default_plan
    type = @deal.try(:payment_type).to_s
    financed = (@deal.try(:financed_amount) || 0).to_d
    if %w[financed cash_and_finance].include?(type) && financed.positive?
      { type: 'financed', lender_amount: financed.to_f, lender_due_date: (resolve_base_date + 30.days).iso8601 }
    elsif type != 'cash' && (template = resolve_template)
      { type: 'draws', template_id: template.id }
    else
      { type: 'single', due_date: resolve_base_date.iso8601 }
    end
  end

  # Recalculate totals and refresh unpaid draw amounts. Already-paid draws keep
  # their amount and status; the next draw absorbs any rounding drift.
  def sync_invoice!(invoice)
    total = calculate_total

    Invoice.transaction do
      invoice.invoice_items.destroy_all
      invoice.invoice_items.create!(
        description: invoice_line_description(total),
        quantity: 1,
        rate: total,
        amount: total,
        position: 1
      )

      if invoice.draw_schedule.present? && invoice.draw_schedule['draws'].is_a?(Array)
        invoice.draw_schedule = recompute_unpaid_draws(invoice.draw_schedule, total)
      end

      invoice.save!
    end

    invoice
  end

  # What the deal's invoice bills (price, posted tax and fees), for a deal
  # that has no invoice yet.
  def deal_total
    calculate_total
  end

  private

  def parse_date(value)
    value.is_a?(Date) ? value : Date.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def schedule_for_plan(plan, total, base_date)
    case plan[:type].to_s
    when 'draws'
      template = @company.draw_schedule_templates.active.find_by(id: plan[:template_id])
      raise ArgumentError, 'Pick a draw schedule' unless template

      build_schedule(template, total, base_date, force: true)
    when 'financed'
      lender = [plan[:lender_amount].to_d, total.to_d].min.round(2)
      raise ArgumentError, 'Enter what the lender is funding' unless lender.positive?

      lender_due = parse_date(plan[:lender_due_date]) || (base_date + 30.days)
      down = (total.to_d - lender).round(2)
      lender_name = @deal.try(:lender_name).presence
      draws = []
      draws << plan_draw(1, 'Down payment', down, total, base_date).merge('kind' => 'down_payment') if down.positive?
      draws << plan_draw(draws.size + 1, ['Lender funding', lender_name].compact.join(', '), lender, total, lender_due).merge('kind' => 'lender')
      { 'plan' => 'financed', 'total_amount' => total.to_f, 'base_date' => base_date.iso8601, 'draws' => draws }
    else
      nil
    end
  end

  def plan_draw(position, description, amount, total, due)
    {
      'position' => position, 'description' => description, 'amount' => amount.to_f,
      'percentage' => total.to_d.positive? ? (amount / total.to_d * 100).round(4).to_f : 0,
      'due_date' => due.iso8601, 'days_after_close' => 0, 'status' => 'pending', 'paid_amount' => 0.0
    }
  end

  # One line for the sale: what the home is and what is owed. Never cost.
  def fill_line(invoice, total)
    invoice.invoice_items.destroy_all if invoice.persisted?
    invoice.invoice_items.build(description: invoice_line_description(total), quantity: 1, rate: total, amount: total, position: 1)
  end

  # Before approval nothing is posted, so the tax is the tax approval will post.
  def pending_total
    [total_parts.values.sum.to_d.round(2), 0.to_d].max
  end

  def existing_invoice
    return nil if @deal.deal_invoice_id.blank?
    @company.invoices.find_by(id: @deal.deal_invoice_id)
  end

  def resolve_template
    location_default = DrawScheduleTemplate
      .where(company_id: @company.id, location_id: @deal.location_id, is_default: true)
      .active
      .first
    return location_default if location_default

    @company.draw_schedule_templates
      .active
      .where(is_default: true, location_id: nil)
      .first
  end

  def resolve_base_date
    @deal.try(:actual_close_date) || @deal.try(:expected_close_date) || Date.current
  end

  def calculate_total
    # `selling_price` is the home-line-item price only; deals without a typed home
    # line item leave it at 0 even when `value` (line-items total) is non-zero.
    # Fall back to `calculated_value`, which already prefers products → selling_price → value.
    base = (@deal.try(:selling_price) || 0).to_d
    used_products_total = base.zero?
    base = (@deal.try(:calculated_value) || @deal.try(:value) || 0).to_d if used_products_total
    tax_amount = billed_tax
    # The invoice bills what approval books as owed: the price and every other
    # line item on the deal (accessories, fees, F&I products), so the invoice
    # and the books agree. It used to add only four fee types, and a $5,000 F&I
    # product on staging's D-000042 was owed on the books but not invoiced.
    booked = booked_receivable
    # Never below 0: a trade worth more than the sale is money back to the buyer,
    # which the books show as a credit on their account.
    return [(booked + tax_amount).round(2), 0.to_d].max if booked

    # Add fees ONLY when base is the home price. When we fell back to calculated_value
    # (= sum of ALL deal_products, which already includes the category:fee line items),
    # adding them again would double-count the fees.
    addons = used_products_total ? 0.to_d : ADDON_FEE_METHODS.sum { |m| (@deal.try(m) || 0).to_d }
    [(base + tax_amount + addons - trade_credit).round(2), 0.to_d].max
  end

  # Sales tax posted at approval lands in total_tax_amount; tax_amount is the
  # deal sheet's figure and is often 0, not nil, which used to leave the
  # posted tax off the invoice while the ledger billed it.
  def billed_tax
    posted_tax = (@deal.try(:total_tax_amount) || 0).to_d
    posted_tax.positive? ? posted_tax : (@deal.try(:tax_amount) || 0).to_d
  end

  def trade_credit
    @trade_credit ||= Accounting::DealAccountingService.new(@deal).trade_credit
  end

  # What the closing entry debits to receivables (before sales tax, which
  # posts separately), or nil when it books none (no AR account set up).
  def booked_receivable
    return @booked_receivable if defined?(@booked_receivable)

    ar = AccountingSettings.for_company(@company).default_ar_account
    @booked_receivable = if ar
                           lines = Accounting::DealAccountingService.new(@deal).closing_lines
                           sum = lines.select { |l| l[:chart_of_account_id] == ar.id }
                                      .sum { |l| l[:debit_amount].to_d - l[:credit_amount].to_d }
                           # A trade can bring it to 0 or below, and that is still the answer.
                           sum.positive? || (lines.any? && trade_credit.positive?) ? sum : nil
                         end
  rescue => e
    Rails.logger.warn("[DealInvoiceService] Booked receivable failed for deal #{@deal.id}: #{e.message}")
    @booked_receivable = nil
  end

  def build_schedule(template, total, base_date, force: false)
    return nil unless template
    return nil if !force && @deal.try(:payment_type).to_s == 'cash'

    # Mirror calculate_total's fallback — without it, the schedule applies percentages
    # against $0 when the deal has no typed home line item.
    home_price = (@deal.try(:selling_price) || 0).to_f
    home_price = (@deal.try(:calculated_value) || @deal.try(:value) || 0).to_f if home_price.zero?
    template.to_invoice_schedule_with_dates(
      total.to_f,
      base_date: base_date,
      delivery_date: @deal.try(:delivery_date),
      home_price: home_price
    )
  end

  def schedule_last_due_date(schedule)
    return nil unless schedule.is_a?(Hash)
    draws = schedule['draws'] || schedule[:draws]
    return nil unless draws.is_a?(Array) && draws.any?
    dates = draws.map { |d| d['due_date'] || d[:due_date] }.compact
    return nil if dates.empty?
    Date.parse(dates.max)
  rescue ArgumentError, TypeError
    nil
  end

  # The home, and when there is a trade how the price came down to the total: the
  # invoice is one line, so this is where the buyer sees their trade.
  def invoice_line_description(total)
    vehicle = @deal.try(:vehicle)
    label = [vehicle.try(:year), vehicle.try(:make), vehicle.try(:model)].compact.join(' ') if vehicle
    label = label.presence || @deal.try(:name).presence || "Deal #{@deal.deal_number || @deal.id}"
    allowance = @deal.try(:trade_allowance).to_d
    payoff = @deal.try(:trade_payoff).to_d
    return label unless allowance.positive? || payoff.positive?

    money = ->(amount) { ActiveSupport::NumberHelper.number_to_currency(amount) }
    steps = []
    steps << "total price #{money.(total + trade_credit)}" if total.positive?
    steps << "less your trade-in #{money.(allowance)}" if allowance.positive?
    steps << "plus the payoff on your trade-in #{money.(payoff)}" if payoff.positive?
    "#{label}: #{steps.join(', ')}"
  end

  # Rebuild unpaid draw amounts proportionally to the new total while preserving
  # paid draws verbatim. Any rounding remainder lands on the last unpaid draw.
  def recompute_unpaid_draws(schedule, new_total)
    schedule = schedule.deep_dup
    draws = Array(schedule['draws'])

    paid_total = draws
      .select { |d| draw_paid?(d) }
      .sum { |d| (d['amount'] || 0).to_f }

    remaining_total = (new_total.to_f - paid_total).round(2)
    unpaid = draws.reject { |d| draw_paid?(d) }
    pct_sum = unpaid.sum { |d| (d['percentage'] || 0).to_f }

    if pct_sum > 0
      running = 0.0
      unpaid.each_with_index do |draw, idx|
        pct = (draw['percentage'] || 0).to_f
        amt = if idx == unpaid.length - 1
                (remaining_total - running).round(2)
              else
                share = (remaining_total * pct / pct_sum).round(2)
                running += share
                share
              end
        draw['amount'] = amt
      end
    end

    schedule['total_amount'] = new_total.to_f
    schedule['draws'] = draws
    schedule
  end

  def draw_paid?(draw)
    %w[paid partial].include?(draw['status'].to_s) || (draw['paid_amount'] || 0).to_f > 0
  end
end

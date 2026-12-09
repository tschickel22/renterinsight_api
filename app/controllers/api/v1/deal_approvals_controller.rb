# frozen_string_literal: true

class Api::V1::DealApprovalsController < ApplicationController
  before_action :set_company_scope
  # Looking (the pending list, Posted History, one deal, the counts) needs
  # accounting read; saving and approving need accounting update. Neither asks
  # for the commissions permission: approving a deal for the books is
  # bookkeeping, and Deals and Commissions shows these tabs to anyone with
  # Accounting.
  LOOK_ACTIONS = %i[pending show stats].freeze
  before_action :authorize_accounting_read!, only: LOOK_ACTIONS
  before_action :authorize_accounting_update!, except: LOOK_ACTIONS
  before_action :load_deal, only: [:show, :update, :approve, :approve_commission]

  # Which stage keys count as "closed" for approval purposes. Tenant-aware —
  # 'closed'/'completed' are also recognized as legacy fallbacks.
  def closed_stages_for_company
    @closed_stages_for_company ||= (@company.closed_deal_stage_keys | %w[closed completed]).freeze
  end

  VALID_STATUSES = %w[pending commission_pending posted].freeze
  DEFAULT_PER_PAGE = 50
  MAX_PER_PAGE = 200

  # GET /api/v1/deal_approvals/pending
  # Params:
  #   status     — pending (default) | commission_pending | posted
  #   start_date — filters actual_close_date / won_at (inclusive)
  #   end_date   — filters actual_close_date / won_at (inclusive)
  #   page       — defaults to 1
  #   per_page   — defaults to 50, capped at 200
  def pending
    status = (params[:status].presence || 'pending').to_s
    unless VALID_STATUSES.include?(status)
      render json: { error: "Invalid status. Allowed: #{VALID_STATUSES.join(', ')}" }, status: :bad_request
      return
    end

    page = [params[:page].to_i, 1].max
    per_page = [[params[:per_page].to_i, DEFAULT_PER_PAGE].max, MAX_PER_PAGE].min

    relation = deals_for_status(status)
    relation = apply_date_range(relation, params[:start_date], params[:end_date])

    total_count = relation.count
    deals = relation.limit(per_page).offset((page - 1) * per_page).to_a

    render json: {
      deals: deals.map { |d| pending_row(d) },
      total_count: total_count,
      page: page,
      per_page: per_page,
      status: status
    }
  end

  # GET /api/v1/deal_approvals/:id
  def show
    summary = Accounting::DealAccountingService.new(@deal).profitability_summary

    # Resolve vehicle display
    vehicle = @deal.try(:vehicle)
    vehicle_display = if vehicle
      [vehicle.try(:year), vehicle.try(:make), vehicle.try(:model)].compact.join(' ').presence
    else
      deal_name = @deal.try(:name).to_s
      deal_name.split(' \u2014 ').first.presence if deal_name.include?(' \u2014 ')
    end

    # Resolve customer name
    contact = @deal.try(:contact)
    customer_name = @deal.try(:customer_name).presence ||
      (contact && [contact.try(:first_name), contact.try(:last_name)].compact.join(' ').presence) ||
      contact&.try(:name) ||
      contact&.try(:email)

    render json: summary.merge(
      id: @deal.id,
      name: @deal.try(:name),
      deal_number: @deal.try(:deal_number),
      customer_name: customer_name,
      vehicle_display: vehicle_display,
      editable: editable_fields(@deal),
      vehicle: (vehicle_payload(vehicle) || {}).merge(display_name: vehicle_display),
      contact: contact_payload(contact),
      owner: owner_payload(@deal.try(:owner) || @deal.try(:user)),
      location: location_payload(@deal.try(:location)),
      deal_products: (@deal.try(:deal_products) || []).map { |p| product_payload(p) },
      commission_posted: @deal.try(:commission_posted) || false,
      gl_posted: @deal.try(:gl_posted) || false,
      delivery_state: @deal.try(:delivery_state),
      total_tax_amount: @deal.try(:total_tax_amount),
      # The review header shows how the buyer is paying and when it closed; both
      # read blank (shown as Cash and a dash) because they were never sent.
      payment_type: @deal.try(:payment_type),
      lender_name: @deal.try(:lender_name),
      financed_amount: @deal.try(:financed_amount),
      actual_close_date: @deal.try(:actual_close_date),
      closed_at: @deal.try(:won_at),
      gl_preview: gl_preview_for(@deal),
      # Top-level editable financials so the modal's fromDeal() hydrates on first open
      # (it reads these flat, not from `editable`). unit_cost is the home cost approval
      # will post (Deal#vehicle_landed_cost, the same figure closing_lines relieves), so
      # a closed deal whose home_cost was never snapshotted shows the home's cost
      # instead of 0.
      selling_price: @deal.try(:selling_price),
      unit_cost: approval_home_cost(@deal),
      reconditioning_cost: @deal.try(:reconditioning_cost),
      floor_plan_interest: @deal.try(:floor_plan_interest),
      delivery_setup_cost: @deal.try(:delivery_setup_cost),
      pack_amount: @deal.try(:pack_amount),
      commission: @deal.try(:commission_amount),
      state_tax_rate: @deal.try(:state_tax_rate),
      county_tax_rate: @deal.try(:county_tax_rate),
      city_tax_rate: @deal.try(:city_tax_rate),
      tax_preview: tax_preview,
      funding: funding_payload
    )
  end

  # PATCH /api/v1/deal_approvals/:id
  def update
    if @deal.update(deal_update_params)
      service = Accounting::DealAccountingService.new(@deal)
      summary = service.profitability_summary
      # Gross and net are worked out here from the saved deal, the same way the
      # closing entry costs it, never taken from the browser's own arithmetic.
      @deal.update_columns(front_gross: summary[:front_gross], total_gross: summary[:total_gross],
                           net_deal_profit: summary[:net_profit])

      # Return full deal data so the modal can re-hydrate all fields
      contact = @deal.try(:contact)
      customer_name = @deal.try(:customer_name).presence ||
        (contact && [contact.try(:first_name), contact.try(:last_name)].compact.join(' ').presence) ||
        contact&.try(:name)

      vehicle = @deal.try(:vehicle)
      vehicle_display = if vehicle
        [vehicle.try(:year), vehicle.try(:make), vehicle.try(:model)].compact.join(' ').presence
      else
        deal_name = @deal.try(:name).to_s
        deal_name.split(' \u2014 ').first.presence if deal_name.include?(' \u2014 ')
      end

      render json: summary.merge(
        gl_preview: gl_preview_for(@deal),
        id: @deal.id,
        name: @deal.try(:name),
        deal_number: @deal.try(:deal_number),
        customer_name: customer_name,
        vehicle_display: vehicle_display,
        vehicle: (vehicle_payload(vehicle) || {}).merge(display_name: vehicle_display),
        delivery_state: @deal.try(:delivery_state),
        state_tax_rate: @deal.try(:state_tax_rate),
        county_tax_rate: @deal.try(:county_tax_rate),
        city_tax_rate: @deal.try(:city_tax_rate),
        total_tax_amount: @deal.try(:total_tax_amount),
        commission_amount: @deal.try(:commission_amount),
        unit_cost: approval_home_cost(@deal),
        reconditioning_cost: @deal.try(:reconditioning_cost),
        floor_plan_interest: @deal.try(:floor_plan_interest),
        delivery_setup_cost: @deal.try(:delivery_setup_cost),
        pack_amount: @deal.try(:pack_amount),
        selling_price: @deal.try(:selling_price),
        gl_posted: @deal.try(:gl_posted) || false,
        commission_posted: @deal.try(:commission_posted) || false,
        tax_preview: tax_preview,
        funding: funding_payload
      )
    else
      render json: { errors: @deal.errors }, status: :unprocessable_entity
    end
  end

  # POST /api/v1/deal_approvals/:id/approve
  # Optional funding (E78): { plan: { type: single|draws|financed, ... },
  # receipts: [{ amount, payment_date, payment_method, bank_account_id,
  # reference_number }], replace_invoice_ids: [] }. The plan shapes the deal's
  # invoice; each receipt is money taken at closing, recorded against that
  # invoice. Deposits already taken on the deal apply on their own.
  # replace_invoice_ids names invoices someone made by hand on the deal for the
  # sale itself: approval cancels them and reverses what they posted, since the
  # closing entry and the deal's own invoice bill the sale. Everything is
  # checked before the deal posts, so a bad row never leaves a half-approved deal.
  def approve
    if @deal.gl_posted?
      render json: { error: 'Deal already posted to GL' }, status: :unprocessable_entity
      return
    end

    funding = params[:funding].present? ? params.require(:funding).permit(
      :adopt_invoice_id,
      plan: %i[type due_date template_id lender_amount lender_due_date],
      receipts: %i[amount payment_date payment_method bank_account_id reference_number memo],
      replace_invoice_ids: []
    ) : {}
    plan = funding[:plan].presence&.to_h&.symbolize_keys
    payments = DealPaymentService.new(@deal, user: current_user)
    begin
      plan_error = plan_problem(plan)
      return render(json: { error: plan_error }, status: :unprocessable_entity) if plan_error

      entries = Array(funding[:receipts]).map { |r| payments.build_entry(r) }
    rescue DealPaymentService::Error => e
      return render(json: { error: e.message }, status: :unprocessable_entity)
    end
    if entries.any? && !current_user.has_permission?('accounting', 'create')
      return render(json: { error: 'Recording payments needs permission to create accounting entries' }, status: :forbidden)
    end
    replacing, replace_error = invoices_to_replace(funding[:replace_invoice_ids])
    return render(json: { error: replace_error }, status: :unprocessable_entity) if replace_error
    adopting, adopt_error = invoice_to_adopt(funding[:adopt_invoice_id], replacing)
    return render(json: { error: adopt_error }, status: :unprocessable_entity) if adopt_error
    if replacing.any? && !current_user.has_permission?('finance', 'delete')
      return render(json: { error: 'Cancelling an invoice needs permission to delete invoices' }, status: :forbidden)
    end

    service = Accounting::DealAccountingService.new(@deal)
    result = service.post_closing_entries!(user: current_user)

    if result[:error]
      render json: { error: result[:error], code: result[:code] }.compact, status: :unprocessable_entity
    else
      @deal.reload

      # Generate commission payment records now that the deal is GL-approved. This is the
      # single gate: commissions become payable ONLY after approval (the close callback was
      # removed). Best-effort — a failure here must not revert the successful GL post.
      begin
        @deal.generate_commission_payments!
      rescue => e
        Rails.logger.error("[DealApprovals] Commission generation failed for deal #{@deal.id}: #{e.message}")
      end

      funding_errors = []
      # Commission is booked here, once, at approval (Tom, 2026-11-24). It is
      # no longer in the closing entry. A deal with no plan books the
      # commission amount typed at approval.
      begin
        accrual = Accounting::DealCommissionAccrual.new(@deal.reload).sync!(user: current_user)
        funding_errors << accrual[:error] if accrual[:error]
      rescue => e
        Rails.logger.error("[DealApprovals] Commission accrual failed for deal #{@deal.id}: #{e.message}")
        funding_errors << 'Commission was not booked. Use Approve on the Commission Approval tab to book it.'
      end

      # Auto-create invoice with draw schedule. GL posting succeeded; treat invoice
      # creation as best-effort so a failure here never reverts the approval.
      invoice_id = nil
      invoice = nil
      replaced = replacing.filter_map do |inv|
        replace_invoice!(inv)
        inv.invoice_number
      rescue => e
        Rails.logger.error("[DealApprovals] Replacing invoice #{inv.id} failed for deal #{@deal.id}: #{e.message}")
        funding_errors << "Invoice #{inv.invoice_number} was not cancelled (#{e.message}). Cancel it by hand so the sale is not billed twice."
        nil
      end
      if adopting
        begin
          adopt_invoice!(adopting)
        rescue => e
          Rails.logger.error("[DealApprovals] Adopting invoice #{adopting.id} failed for deal #{@deal.id}: #{e.message}")
          funding_errors << "Invoice #{adopting.invoice_number} was not taken over (#{e.message}). The sale may be booked twice: reverse its entry by hand."
        end
      end
      begin
        invoice = DealInvoiceService.new(@deal, user: current_user).create_invoice!(plan: plan)
        invoice_id = invoice&.id
        Rails.logger.info("[DealApprovals] Auto-created invoice #{invoice_id} for deal #{@deal.id}") if invoice_id
      rescue => e
        Rails.logger.error("[DealApprovals] Invoice creation failed for deal #{@deal.id}: #{e.message}")
        funding_errors << "The deal's invoice could not be made (#{e.message}), so no payments were recorded. Use Create invoice on the Deal Funding report."
      end

      receipts = []
      if invoice
        entries.each do |entry|
          receipts << payments.record!(entry, invoice: invoice.reload)
        rescue => e
          Rails.logger.error("[DealApprovals] Receipt failed for deal #{@deal.id}: #{e.message}")
          funding_errors << "A payment of #{entry.amount.to_s('F')} was not recorded: #{e.message}"
        end
        invoice.reload
      end

      render json: {
        success: true,
        gl_posted: @deal.gl_posted?,
        gl_journal_entry_id: @deal.gl_journal_entry_id,
        deal_invoice_id: invoice_id || @deal.deal_invoice_id,
        funding: invoice && {
          total: invoice.total.to_f,
          received: invoice.amount_paid.to_f,
          owed: invoice.amount_due.to_f,
          receipts_recorded: receipts.size,
          errors: funding_errors
        },
        funding_errors: funding_errors,
        replaced_invoices: replaced,
        adopted_invoice: adopting&.invoice_number,
        tax: result[:tax],
        lines_count: result[:lines_count],
        message: result[:message]
      }
    end
  end

  # POST /api/v1/deal_approvals/:id/approve_commission
  def approve_commission
    # CRITICAL: Deal must be GL-posted before commission can be approved
    unless @deal.gl_posted?
      render json: { error: 'Cannot approve commission: deal must be GL-approved first' }, status: :unprocessable_entity
      return
    end

    result = post_commission_for_deal(@deal)

    if result[:error]
      render json: { error: result[:error] }, status: :unprocessable_entity
    else
      render json: { success: true, journal_entry: result[:journal_entry] }
    end
  end

  # POST /api/v1/deal_approvals/bulk_approve_commissions
  # Body: { deal_ids: [1, 2, 3] }
  def bulk_approve_commissions
    deal_ids = Array(params[:deal_ids]).map { |id| id.to_s.to_i }.reject(&:zero?).uniq

    if deal_ids.empty?
      render json: { error: 'deal_ids is required' }, status: :bad_request
      return
    end

    deals = @company.deals.where(id: deal_ids)
    found_ids = deals.pluck(:id)
    missing_ids = deal_ids - found_ids

    approved = 0
    failed = 0
    errors = missing_ids.map { |mid| { deal_id: mid, error: 'Deal not found' } }

    deals.find_each do |deal|
      result = post_commission_for_deal(deal)
      if result[:error]
        failed += 1
        errors << { deal_id: deal.id, error: result[:error] }
      else
        approved += 1
      end
    end

    failed += missing_ids.size

    render json: {
      approved: approved,
      failed: failed,
      errors: errors
    }
  end

  # GET /api/v1/deal_approvals/stats
  def stats
    closed = @company.deals.where(stage: closed_stages_for_company)
    pending_scope = closed.where(gl_posted: [false, nil])
    commission_pending_scope = closed
                                 .where(gl_posted: true)
                                 .where(commission_posted: [false, nil])
                                 .where('commission_amount > 0')

    posted_today = @company.deals.where(gl_posted: true).where(gl_posted_at: Date.current.all_day).count
    total_posted_this_month = @company.deals.where(gl_posted: true)
                                       .where(gl_posted_at: Date.current.all_month).count

    render json: {
      pending_deals: pending_scope.count,
      # Closed deals that cannot post until someone enters the home's cost.
      pending_missing_cost: pending_scope.includes(:vehicle, :deal_products).to_a
                                         .count { |d| Accounting::DealAccountingService.new(d).missing_cost_problem },
      pending_commissions: commission_pending_scope.count,
      posted_today: posted_today,
      total_posted_this_month: total_posted_this_month,
      total_revenue_pending: pending_scope.sum(:selling_price).to_f,
      total_commission_pending: commission_pending_scope.sum(:commission_amount).to_f,
      # Retained for backwards compatibility
      total_posted: @company.deals.where(gl_posted: true).count
    }
  end

  private

  # What the approval screen needs to record the payment plan and money
  # received: the invoice's parts, deposits already held, the plans on offer.
  def funding_payload
    invoices = DealInvoiceService.new(@deal)
    payments = DealPaymentService.new(@deal)
    held = payments.held_deposits.to_a
    templates = @company.draw_schedule_templates.active.where(location_id: [nil, @deal.location_id]).order(:name)
    {
      parts: invoices.total_parts,
      default_plan: invoices.default_plan,
      payment_type: @deal.payment_type,
      lender_name: @deal.lender_name,
      financed_amount: @deal.financed_amount&.to_f,
      close_date: (@deal.actual_close_date || @deal.expected_close_date || Date.current).iso8601,
      deposits: held.map { |r| { id: r.id, receipt_number: r.receipt_number, receipt_date: r.receipt_date, amount: r.amount_unapplied.to_f, payment_method: r.payment_method } },
      deposits_total: held.sum { |r| r.amount_unapplied.to_d }.to_f,
      draw_templates: templates.map { |t| { id: t.id, name: t.name, is_default: t.is_default, location_id: t.location_id } },
      can_record_payments: current_user.has_permission?('accounting', 'create'),
      other_invoices: other_deal_invoices.map { |inv| other_invoice_payload(inv) },
      pending_invoice: invoices.pending_invoice&.slice(:id, :invoice_number),
      can_replace_invoices: current_user.has_permission?('finance', 'delete')
    }
  end

  # Invoices already on the deal besides its own sale invoice. Approval makes
  # that invoice, so one of these billing the home bills the customer twice.
  # The draft the deal got when it closed is not one of them: approval takes it over.
  def other_deal_invoices
    @company.invoices.not_deleted.where(deal_id: @deal.id).where.not(status: 'cancelled')
            .where.not(id: @deal.deal_invoice_id)
            .where.not(id: @company.invoices.awaiting_deal_approval.where(source_id: @deal.id).select(:id))
            .order(:invoice_date, :id)
  end

  def other_invoice_payload(inv)
    taken = inv.amount_paid.to_d + inv.amount_credited.to_d
    {
      id: inv.id, invoice_number: inv.invoice_number, invoice_date: inv.invoice_date,
      status: inv.status, total: inv.total.to_f, amount_paid: taken.to_f,
      can_replace: taken.zero?,
      # Money on it: it cannot be cancelled, but approval can make it the
      # deal's own invoice (Easy Homesource's INV-001000 and INV-001001).
      can_adopt: taken.positive?
    }
  end

  # The hand-made invoice, with money on it, that bills the sale itself.
  # [invoice or nil, error].
  def invoice_to_adopt(id, replacing)
    return [nil, nil] if id.blank?

    inv = other_deal_invoices.find_by(id: id)
    return [nil, 'That invoice is not one of this deal\'s other invoices'] unless inv
    return [nil, "Invoice #{inv.invoice_number} is being cancelled, so it cannot also be the deal's invoice"] if replacing.include?(inv)

    [inv, nil]
  end

  # Makes a hand-made sale invoice the deal's own invoice. The closing entry
  # now books the sale, its receivable and tax, so what the invoice posted for
  # itself is reversed on its own date (the sale is booked once, not twice);
  # its payments stay on it and keep counting against the receivable. Easy
  # Homesource (2026-12-08): INV-001000 and INV-001001 were made by hand and
  # paid in part before their deals were approved.
  def adopt_invoice!(inv)
    Invoice.transaction do
      @company.journal_entries.excluding_void_pairs
              .where(source_entity_type: 'Invoice', source_entity_id: inv.id)
              .find_each { |je| je.void!(current_user, entry_date: je.entry_date) }
      # The draft the deal got when it closed would otherwise sit beside it.
      DealInvoiceService.new(@deal, user: current_user)
                        .cancel_pending_invoice!("#{inv.invoice_number} is this deal's invoice.")
      @deal.update_columns(deal_invoice_id: inv.id)
      note = "Taken over at deal approval: the deal's closing entry books this sale."
      # Only the note: its totals and payments stay exactly as they are.
      inv.update_columns(notes: [inv.notes.presence, note].compact.join("\n\n"), updated_at: Time.current)
    end
  end

  # [invoices, error]. Only this deal's other invoices, and only unpaid ones:
  # money on an invoice has to be moved by hand before it can go.
  def invoices_to_replace(ids)
    ids = Array(ids).map(&:to_i).uniq
    return [[], nil] if ids.empty?

    found = other_deal_invoices.where(id: ids).to_a
    return [[], 'That invoice is not one of this deal\'s other invoices'] if found.size != ids.size

    paid = found.find { |inv| (inv.amount_paid.to_d + inv.amount_credited.to_d).positive? }
    return [[], "Invoice #{paid.invoice_number} has money on it. Move or refund that payment first, then cancel it."] if paid

    [found, nil]
  end

  # Cancels a hand-made invoice for the sale and reverses its journal entry,
  # since the closing entry already books the sale and its receivable.
  def replace_invoice!(inv)
    Invoice.transaction do
      @company.journal_entries.excluding_void_pairs
              .where(source_entity_type: 'Invoice', source_entity_id: inv.id)
              .find_each { |je| je.void!(current_user) }
      note = "Cancelled at deal approval: the deal's own invoice bills this sale."
      inv.update!(status: 'cancelled', notes: [inv.notes.presence, note].compact.join("\n\n"))
    end
  end

  # What approval will post as sales tax, by the taxing state's rules, so the
  # screen previews the same figure instead of price times the typed rates.
  def tax_preview
    Accounting::DealAccountingService.new(@deal).sales_tax_preview
  rescue => e
    Rails.logger.warn("[DealApprovals] Tax preview failed for deal #{@deal.id}: #{e.message}")
    nil
  end

  def plan_problem(plan)
    return nil if plan.blank?
    return 'Pick a payment plan' unless DealInvoiceService::PLAN_TYPES.include?(plan[:type].to_s)

    case plan[:type].to_s
    when 'draws'
      'Pick a draw schedule' unless @company.draw_schedule_templates.active.exists?(id: plan[:template_id])
    when 'financed'
      'Enter what the lender is funding' unless plan[:lender_amount].to_d.positive?
    end
  end

  def authorize_accounting_read!
    authorize_action!('accounting', 'read')
  end

  def authorize_accounting_update!
    authorize_action!('accounting', 'update')
  end

  def load_deal
    @deal = @company.deals.find_by(id: params[:id])
    render json: { error: 'Deal not found' }, status: :not_found unless @deal
  end

  def pending_deals_scope
    @company.deals
            .includes(:vehicle, :contact, :owner, :user)
            .where(stage: closed_stages_for_company)
            .where(gl_posted: [false, nil])
            .order(Arel.sql('COALESCE(actual_close_date, won_at::date, updated_at::date) DESC'))
  end

  def deals_for_status(status)
    case status
    when 'commission_pending'
      @company.deals
              .includes(:vehicle, :contact, :owner, :user)
              .where(stage: closed_stages_for_company)
              .where(gl_posted: true)
              .where(commission_posted: [false, nil])
              .where('commission_amount > 0')
              .order(Arel.sql('COALESCE(actual_close_date, won_at::date, updated_at::date) DESC'))
    when 'posted'
      @company.deals
              .includes(:vehicle, :contact, :owner, :user)
              .where(gl_posted: true)
              .order(gl_posted_at: :desc)
    else
      pending_deals_scope
    end
  end

  def apply_date_range(relation, start_date, end_date)
    return relation if start_date.blank? && end_date.blank?

    start_d = parse_date(start_date)
    end_d   = parse_date(end_date)
    return relation if start_d.nil? && end_d.nil?

    if start_d && end_d
      relation.where(
        '(actual_close_date BETWEEN :s AND :e) OR (won_at::date BETWEEN :s AND :e)',
        s: start_d, e: end_d
      )
    elsif start_d
      relation.where('actual_close_date >= :s OR won_at::date >= :s', s: start_d)
    else
      relation.where('actual_close_date <= :e OR won_at::date <= :e', e: end_d)
    end
  end

  def parse_date(value)
    return nil if value.blank?
    Date.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def pending_row(deal)
    gl_je_id = deal.try(:gl_journal_entry_id)
    commission_je_id = deal.try(:commission_journal_entry_id)
    tax_je_ids = Array(deal.try(:tax_journal_entry_ids)).map(&:to_i).reject(&:zero?)
    related_je_ids = ([gl_je_id, commission_je_id] + tax_je_ids).compact.uniq
    je_numbers = je_numbers_by_id(related_je_ids)

    # Build profitability once and flatten key fields to top level
    accounting = Accounting::DealAccountingService.new(deal)
    prof = begin
      accounting.profitability_summary
    rescue => e
      Rails.logger.warn("[DealApprovals] profitability_summary failed for deal #{deal.id}: #{e.message}")
      {}
    end

    # Resolve customer name — prefer deal's own column, then contact
    contact = deal.try(:contact)
    customer_name = deal.try(:customer_name).presence ||
      (contact && [contact.try(:first_name), contact.try(:last_name)].compact.join(' ').presence) ||
      contact&.try(:name) ||
      contact&.try(:email) ||
      deal.try(:buyer_name)

    # Resolve vehicle — prefer association, fall back to deal name parsing
    vehicle = deal.try(:vehicle)
    vehicle_display = if vehicle
      [vehicle.try(:year), vehicle.try(:make), vehicle.try(:model)].compact.join(' ').presence
    else
      # Many deals store vehicle info in the deal name: "2024 Clayton Pulse — Williams..."
      deal_name = deal.try(:name).to_s
      deal_name.split(' — ').first.presence if deal_name.include?(' — ')
    end

    {
      id: deal.id,
      name: deal.try(:name),
      deal_number: deal.try(:deal_number),
      stage: deal.stage,
      actual_close_date: deal.try(:actual_close_date),
      closed_at: deal.try(:won_at),
      won_at: deal.try(:won_at),
      gl_posted_at: deal.try(:gl_posted_at)&.iso8601,
      # Financials — flat at top level for the FE table
      selling_price: deal.try(:selling_price),
      unit_cost: approval_home_cost(deal),
      front_gross: prof[:front_gross],
      back_gross: prof[:back_gross],
      total_gross: prof[:total_gross],
      commission_amount: deal.try(:commission_amount),
      commission: deal.try(:commission_amount),
      net_profit: prof[:net_profit],
      total_tax_amount: deal.try(:total_tax_amount),
      delivery_state: deal.try(:delivery_state),
      state_tax_rate: deal.try(:state_tax_rate),
      county_tax_rate: deal.try(:county_tax_rate),
      city_tax_rate: deal.try(:city_tax_rate),
      # Status flags
      gl_posted: deal.try(:gl_posted) || false,
      # Why Approve will refuse this deal, in words the queue shows as is. nil once
      # posted, or when nothing is in the way.
      posting_problem: (accounting.missing_cost_problem unless deal.try(:gl_posted)),
      commission_posted: deal.try(:commission_posted) || false,
      # Journal entry references
      gl_journal_entry_id: gl_je_id,
      gl_journal_entry_number: je_numbers[gl_je_id],
      commission_journal_entry_id: commission_je_id,
      commission_journal_entry_number: je_numbers[commission_je_id],
      tax_journal_entry_ids: tax_je_ids,
      tax_journal_entry_numbers: tax_je_ids.map { |id| je_numbers[id] }.compact,
      journal_entry_id: gl_je_id,
      journal_entry_number: je_numbers[gl_je_id],
      journal_entry_ids: related_je_ids,
      # Related entities
      customer_name: customer_name,
      vehicle_display: vehicle_display,
      salesperson_name: (deal.try(:owner) || deal.try(:user))&.then { |u| [u.try(:first_name), u.try(:last_name)].compact.join(' ').presence || u.try(:email) },
      vehicle: (vehicle_payload(vehicle) || {}).merge(display_name: vehicle_display),
      owner: owner_payload(deal.try(:owner) || deal.try(:user)),
      contact: contact_payload(contact),
      profitability: prof
    }
  end

  def je_numbers_by_id(ids)
    return {} if ids.empty?
    @company.journal_entries.where(id: ids).pluck(:id, :entry_number).to_h
  end

  def editable_fields(deal)
    {
      selling_price: deal.try(:selling_price),
      home_cost: deal.try(:home_cost),
      reconditioning_cost: deal.try(:reconditioning_cost),
      floor_plan_interest: deal.try(:floor_plan_interest),
      delivery_setup_cost: deal.try(:delivery_setup_cost),
      pack_amount: deal.try(:pack_amount),
      commission_amount: deal.try(:commission_amount),
      delivery_state: deal.try(:delivery_state),
      state_tax_rate: deal.try(:state_tax_rate),
      county_tax_rate: deal.try(:county_tax_rate),
      city_tax_rate: deal.try(:city_tax_rate)
    }
  end

  def vehicle_payload(vehicle)
    return nil unless vehicle
    {
      id: vehicle.id,
      year: vehicle.try(:year),
      make: vehicle.try(:make),
      model: vehicle.try(:model),
      stock_number: vehicle.try(:stock_number),
      vin: vehicle.try(:vin)
    }
  end

  def contact_payload(contact)
    return nil unless contact
    name = [contact.try(:first_name), contact.try(:last_name)].compact.join(' ').presence ||
           contact.try(:name) ||
           contact.try(:email)
    { id: contact.id, name: name, email: contact.try(:email) }
  end

  def owner_payload(user)
    return nil unless user
    name = [user.try(:first_name), user.try(:last_name)].compact.join(' ').presence || user.try(:email)
    { id: user.id, name: name, email: user.try(:email) }
  end

  def location_payload(location)
    return nil unless location
    { id: location.id, name: location.try(:name), state: location.try(:state) }
  end

  def product_payload(p)
    # notes carries the `category:<x>` tag; the modal parses it to split front-end
    # (home/accessory/fee/land) from back-end F&I, and to compute add-on margins.
    notes = p.try(:notes).to_s
    category = notes[/category:\s*(\w+)/i, 1]&.downcase
    {
      id: p.id,
      name: p.try(:name) || p.try(:product_name) || p.try(:product_type),
      product_name: p.try(:product_name),
      product_type: p.try(:product_type),
      category: category,
      notes: notes,
      quantity: p.try(:quantity) || 1,
      price: p.try(:unit_price) || p.try(:price),
      cost: p.try(:cost),
      total: p.try(:total),
      amount: p.try(:price) || p.try(:amount) || p.try(:total)
    }
  end

  # What approval will post (the closing entry and its sales tax), one row per
  # account, so the review's GL preview shows every line item's revenue and
  # not only the home's. Nothing is posted here.
  def gl_preview_for(deal)
    lines = Accounting::DealAccountingService.new(deal).posting_lines
    names = @company.chart_of_accounts.where(id: lines.map { |l| l[:chart_of_account_id] }.uniq)
                    .pluck(:id, :account_number, :name).to_h { |id, num, name| [id, [num, name].compact.join(' ')] }
    lines.group_by { |l| l[:chart_of_account_id] }.map do |id, ls|
      debit = ls.sum { |l| l[:debit_amount].to_d }
      credit = ls.sum { |l| l[:credit_amount].to_d }
      net = debit - credit
      { account: names[id] || "Account #{id}", debit: net.positive? ? net.to_f : 0.0, credit: net.negative? ? (-net).to_f : 0.0 }
    end.reject { |r| r[:debit].zero? && r[:credit].zero? }
  rescue StandardError => e
    Rails.logger.warn("[DealApprovals] GL preview for deal #{deal.id} failed: #{e.message}")
    nil
  end

  def deal_update_params
    permitted = params.require(:deal).permit(
      :selling_price, :home_cost, :unit_cost, :reconditioning_cost, :floor_plan_interest,
      :delivery_setup_cost, :pack_amount, :commission_amount, :commission, :delivery_state,
      :state_tax_rate, :county_tax_rate, :city_tax_rate, :total_tax_amount,
      :payment_type, :lender_name, :financed_amount, :delivery_date, :down_payment_due_date
    )
    # Map aliases: unit_cost to home_cost, commission to commission_amount. Front
    # gross, total gross and net profit are derived; update works them out itself.
    permitted[:home_cost] = permitted.delete(:unit_cost) if permitted.key?(:unit_cost) && !permitted.key?(:home_cost)
    permitted[:commission_amount] = permitted.delete(:commission) if permitted.key?(:commission) && !permitted.key?(:commission_amount)
    permitted
  end

  # The home cost approval posts to cost of goods (closing_lines reads
  # vehicle_landed_cost), so the review shows and edits the figure that will post.
  def approval_home_cost(deal)
    deal.respond_to?(:vehicle_landed_cost) ? deal.vehicle_landed_cost : (deal.try(:home_cost) || deal.try(:unit_cost))
  end

  # Books the deal's commission (Accounting::DealCommissionAccrual), the same
  # single place approval books it, so approving commission here after the
  # deal was approved never books it a second time. Returns
  # { journal_entry: {...} } or { error: '...' }.
  def post_commission_for_deal(deal)
    accrual = Accounting::DealCommissionAccrual.new(deal)
    return { error: 'Deal has no commission to post' } if accrual.owed_amount <= 0

    result = accrual.sync!(user: current_user)
    return { error: result[:error] } if result[:error]
    return { error: 'Commission already posted' } if result[:unchanged]
    return { error: result[:skipped] } if result[:skipped]

    je = result[:journal_entry]
    line_for = ->(debit) { je.journal_entry_lines.detect { |l| (debit ? l.debit_amount : l.credit_amount).to_d.positive? }&.chart_of_account }
    account_json = ->(a) { a && { id: a.id, account_number: a.account_number, name: a.name } }
    {
      journal_entry: {
        id: je.id, entry_date: je.entry_date, memo: je.memo, amount: result[:posted].abs,
        debit_account: account_json.call(line_for.call(true)), credit_account: account_json.call(line_for.call(false))
      }
    }
  end
end

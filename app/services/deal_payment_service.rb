# frozen_string_literal: true

# Records money received from a customer on a deal (E78).
#
# Before the deal has an invoice, the receipt is a deposit: it posts Dr bank /
# Cr the deposits account, tagged to the deal, and waits there. When the
# deal's invoice is made (approval, auto-post or Create invoice) the deposit is
# applied to it (DealInvoiceService#apply_deposits!).
#
# Once there is an invoice, the receipt is applied to it, filling draws in
# order. Anything over what the invoice still owes stays on the receipt as a
# deposit for the deal rather than being refused, so an overpayment is never
# lost or booked to the wrong place.
class DealPaymentService
  METHODS = CashReceipt::PAYMENT_METHODS

  class Error < StandardError; end

  Entry = Struct.new(:amount, :date, :payment_method, :bank_account, :reference_number, :memo, keyword_init: true)

  def initialize(deal, user: nil)
    @deal = deal
    @company = deal.company
    @user = user
  end

  # Checks one receipt's fields and returns an Entry, or raises Error with a
  # message the screen can show. Used up front by the approval screen so a bad
  # row stops the approval before anything posts.
  def build_entry(attrs)
    attrs = attrs.to_h.with_indifferent_access
    amount = BigDecimal(attrs[:amount].to_s) rescue BigDecimal('0')
    raise Error, 'Each payment needs an amount greater than 0' unless amount.positive?

    date = attrs[:payment_date].presence || attrs[:date].presence
    date = date ? (Date.parse(date.to_s) rescue nil) : Date.current
    raise Error, 'Each payment needs a valid date' unless date

    method = attrs[:payment_method].presence || 'check'
    raise Error, "Payment method must be one of: #{METHODS.join(', ')}" unless METHODS.include?(method)

    bank = @company.bank_accounts.find_by(id: attrs[:bank_account_id]) if attrs[:bank_account_id].present?
    raise Error, 'Pick the bank account the money went into' unless bank
    raise Error, self.class.bank_problem(@company, bank) if self.class.bank_problem(@company, bank)

    Entry.new(amount: amount.round(2), date: date, payment_method: method, bank_account: bank,
              reference_number: attrs[:reference_number].presence, memo: attrs[:memo].presence)
  end

  # Why money can't be deposited to this bank account, or nil. One linked to
  # receivables (staging's Summit Park "Chase" points at 1110) would post
  # Dr AR / Cr AR: the customer's payment would never show as received.
  #
  # Only an account that holds cash takes customer money: a credit card, or
  # one linked to a liability (production had 2 cards on 2100-style accounts),
  # would book the deposit as less owed on the card.
  def self.bank_problem(company, bank)
    return "#{bank.bank_name} is a credit card. Customer money goes into a checking or savings account." if bank.account_type == 'credit_card'

    gl = bank.chart_of_account
    return "#{bank.bank_name} isn't linked to a ledger account. Link it from its menu under Accounting > Bank Transactions." unless gl
    unless gl.account_type == 'asset'
      return "#{bank.bank_name} is linked to #{gl.account_number} #{gl.name}, which is not a cash account. Link it to its cash account from its menu under Accounting > Bank Transactions."
    end

    ar_id = AccountingSettings.for_company(company).default_ar_account_id
    if gl.sub_type == 'accounts_receivable' || gl.id == ar_id
      "#{bank.bank_name} is linked to #{gl.account_number} #{gl.name}, a receivables account, so the money would never show as received. Link it to its cash account first."
    end
  end

  # Records the entry on the deal. Returns the cash receipt.
  def record!(entry, invoice: current_invoice)
    unless invoice || deposits_account
      raise Error, 'Set the customer deposits account in Accounting Settings before taking a deposit'
    end

    applied = invoice ? [entry.amount, invoice.amount_due.to_d].min : 0.to_d
    receipt = nil
    ActiveRecord::Base.transaction do
      receipt = @company.cash_receipts.build(
        deal: @deal,
        contact_id: invoice&.contact_id || @deal.contact_id,
        account_id: invoice&.recipient_type == 'Account' ? invoice.recipient_id : @deal.account_id,
        bank_account: entry.bank_account,
        receipt_date: entry.date,
        amount: entry.amount,
        payment_method: entry.payment_method,
        reference_number: entry.reference_number,
        memo: entry.memo || default_memo(invoice),
        location_id: @deal.location_id || Current.location_id,
        customer_name: @deal.try(:customer_name),
        status: CashReceipt::STATUS_POSTED
      )
      receipt.created_by_id = @user&.id
      receipt.cash_receipt_applications.build(invoice_id: invoice.id, amount_applied: applied) if applied.positive?
      receipt.amount_applied = applied
      receipt.amount_unapplied = entry.amount - applied
      receipt.save!
      carry_to_deal_terms!(receipt) unless invoice
    end
    DealInvoiceService.refresh_draws!(invoice.reload) if invoice
    receipt
  end

  # Everything received on the deal: deposits and payments, posted.
  def received_total
    @company.cash_receipts.posted.not_deleted.where(deal_id: @deal.id).sum(:amount).to_d
  end

  # A deposit taken before there is a Deal Sheet becomes the contract's down
  # payment, so the sheet starts from the money already in hand instead of
  # $0. Weekly deposits keep raising it. It is written only while the down
  # payment is blank or still the figure deposits put there (remembered in
  # sale_details 'down_payment_from_deposits'): a figure a rep typed is theirs.
  # Once a Deal Sheet exists it is never written here: the sheet is the
  # contract, and it shows the deposits beside its down payment instead.
  # The first deposit's date fills Sale Details "Deposit received on".
  def carry_to_deal_terms!(receipt)
    @deal.reload
    details = @deal.sale_details.to_h.dup
    updates = {}
    unless @deal.home_builds.exists?
      current = @deal.contract_down_payment.to_d
      auto = details['down_payment_from_deposits']
      if current.zero? || (auto && current == auto.to_d)
        total = received_total
        updates[:contract_down_payment] = total
        details['down_payment_from_deposits'] = total.to_s('F')
      end
    end
    details['deposit_received_on'] ||= receipt.receipt_date.iso8601
    updates[:sale_details] = details if details != @deal.sale_details.to_h
    @deal.update_columns(updates.merge(updated_at: Time.current)) if updates.any?
  end

  # The deal's invoice, made now if the deal is approved but never got one.
  def current_invoice
    invoice = @company.invoices.find_by(id: @deal.deal_invoice_id) if @deal.deal_invoice_id
    return invoice if invoice
    return nil unless @deal.gl_posted_at.present?

    DealInvoiceService.new(@deal, user: @user).create_invoice!
  end

  # Money held on the deal: deposits not yet applied to an invoice.
  def held_deposits
    @company.cash_receipts.posted.not_deleted.where(deal_id: @deal.id).where('amount_unapplied > 0').order(:receipt_date, :id)
  end

  def deposits_account
    AccountingSettings.for_company(@company).deposits_account
  end

  # Deals a customer payment could belong to (Record Income, step 5): the
  # project's deal, or deals where the contact is the buyer or co-buyer.
  # An approved deal counts while its invoice still owes money; a deal not yet
  # approved and not lost can take a deposit.
  def self.open_deals_for(company, contact_id: nil, project_id: nil)
    scope = company.deals.where(deleted_at: nil)
    project = company.projects.not_deleted.find_by(id: project_id) if project_id.present?
    if project
      scope = scope.where(id: project.deal_id)
    elsif contact_id.present?
      scope = scope.where(contact_id: contact_id).or(scope.where(co_applicant_contact_id: contact_id))
    else
      return []
    end

    deals = scope.includes(:contact, :account).order(updated_at: :desc).limit(25).to_a
    invoices = company.invoices.where(id: deals.map(&:deal_invoice_id).compact).index_by(&:id)
    deals.filter_map do |deal|
      next if deal.stage_is_lost?

      invoice = invoices[deal.deal_invoice_id]
      approved = deal.gl_posted_at.present?
      owed = invoice&.amount_due&.to_d
      next if approved && invoice && !owed.positive?

      next_draw = nil
      if invoice
        draw = Array(invoice.draw_schedule.is_a?(Hash) ? invoice.draw_schedule['draws'] : nil)
               .sort_by { |d| d['position'].to_i }.find { |d| d['status'].to_s != 'paid' }
        next_draw = draw && { description: draw['description'], due_date: draw['due_date'],
                              balance: (draw['amount'].to_d - draw['paid_amount'].to_d).to_f }
      end
      {
        id: deal.id, deal_number: deal.deal_number, name: deal.name, customer_name: deal.customer_display_name,
        approved: approved, owed: owed&.to_f, next_draw: next_draw,
        # What a payment recorded now becomes on this deal.
        takes: approved ? 'payment' : 'deposit'
      }
    end.first(10)
  end

  private

  def default_memo(invoice)
    label = @deal.deal_number || @deal.id
    invoice ? "Payment for deal #{label}" : "Deposit for deal #{label}"
  end
end

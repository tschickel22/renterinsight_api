# frozen_string_literal: true

class Api::V1::CashReceiptsController < ApplicationController
  before_action :set_company_scope

  def index
    return unless authorize_action!('accounting', 'read')

    scope = @company.cash_receipts.not_deleted.includes(:account, :contact, :bank_account)
    scope = scope.for_current_location

    all_stats = {
      total: scope.count,
      posted: scope.posted.count,
      voided: scope.voided.count,
      total_received: scope.posted.sum(:amount),
      total_unapplied: scope.posted.sum(:amount_unapplied)
    }

    scope = scope.where(status: params[:status]) if params[:status].present?
    scope = scope.where(account_id: params[:account_id]) if params[:account_id].present?
    scope = scope.where('receipt_date >= ?', params[:date_from]) if params[:date_from].present?
    scope = scope.where('receipt_date <= ?', params[:date_to]) if params[:date_to].present?

    if params[:search].present?
      term = "%#{params[:search]}%"
      scope = scope.left_joins(:account)
        .where("cash_receipts.receipt_number ILIKE ? OR cash_receipts.customer_name ILIKE ? OR cash_receipts.reference_number ILIKE ? OR accounts.name ILIKE ?",
               term, term, term, term)
    end

    scope = scope.order(receipt_date: :desc, created_at: :desc)
    filtered_count = scope.count

    page = (params[:page] || 1).to_i
    per_page = [(params[:per_page] || 50).to_i, 200].min
    scope = scope.offset((page - 1) * per_page).limit(per_page)

    render json: {
      items: scope.map { |cr| cash_receipt_json(cr) },
      meta: {
        total: filtered_count,
        page: page,
        per_page: per_page,
        total_pages: (filtered_count.to_f / per_page).ceil,
        stats: all_stats
      }
    }
  end

  def show
    return unless authorize_action!('accounting', 'read')

    cr = @company.cash_receipts.not_deleted.includes(
      :account, :contact, :bank_account,
      cash_receipt_applications: :invoice
    ).find(params[:id])

    render json: cash_receipt_detail_json(cr)
  end

  # GET /api/v1/cash_receipts/customers?search=X
  # Who Receive Payment can take money from. It used to list CRM accounts at
  # the header location only, so an invoice sent to a contact with no account
  # (every deal invoice), to an account at another location, or to a
  # manufacturer could not be paid here. Everyone who owes on an open invoice
  # comes first (the same invoices open_invoices lists); accounts with nothing
  # owed follow, since a customer can pay ahead.
  def customers
    return unless authorize_action!('accounting', 'read')

    term = params[:search].to_s.strip
    payers = {}
    invoices = open_invoice_scope.includes(contact: :account).limit(1000).to_a
    # Loaded by id, not a polymorphic preload: only these two kinds pay.
    ids_of = ->(type) { invoices.select { |i| i.recipient_type == type }.map(&:recipient_id).compact.uniq }
    recipients = {
      'Account' => @company.accounts.where(id: ids_of.('Account')).index_by(&:id),
      'Manufacturer' => Manufacturer.where(id: ids_of.('Manufacturer')).index_by(&:id)
    }
    invoices.each do |inv|
      payer = invoice_payer(inv, recipients[inv.recipient_type]&.[](inv.recipient_id))
      next unless payer

      entry = (payers[payer[:key]] ||= payer.merge(openBalance: 0.to_d, openInvoices: 0))
      entry[:openBalance] += inv.amount_due.to_d
      entry[:openInvoices] += 1
    end

    list = payers.values
    list = list.select { |p| p[:name].to_s.downcase.include?(term.downcase) } if term.present?
    list = list.sort_by { |p| p[:name].to_s.downcase }

    accounts = @company.accounts.where(is_deleted: [false, nil]).for_current_location
    accounts = accounts.where('accounts.name ILIKE ?', "%#{ActiveRecord::Base.sanitize_sql_like(term)}%") if term.present?
    accounts.order(:name).limit(25).each do |a|
      next if payers.key?("account:#{a.id}")

      list << { key: "account:#{a.id}", type: 'account', id: a.id, name: a.name, openBalance: 0.to_d, openInvoices: 0 }
    end

    render json: list.first(60).map { |p| p.merge(openBalance: p[:openBalance].to_f) }
  end

  # GET /api/v1/cash_receipts/open_invoices?account_id=X (or contact_id, manufacturer_id)
  def open_invoices
    return unless authorize_action!('accounting', 'read')

    invoices = open_invoice_scope

    if params[:manufacturer_id].present?
      invoices = invoices.where(recipient_type: 'Manufacturer', recipient_id: params[:manufacturer_id].to_i)
    elsif params[:account_id].present? || params[:contact_id].present?
      # A manufacturer pays the invoices sent to it (warranty work), not the
      # customer named on them.
      invoices = invoices.where("recipient_type IS NULL OR recipient_type <> 'Manufacturer'")
    end

    if params[:account_id].present?
      account_id = params[:account_id].to_i
      contact_ids = @company.contacts.where(account_id: account_id).pluck(:id)
      invoices = invoices.where(
        '(recipient_type = ? AND recipient_id = ?) OR (contact_id IN (?))',
        'Account', account_id, contact_ids
      )
    end

    invoices = invoices.where(contact_id: params[:contact_id]) if params[:contact_id].present?
    # Apply to invoice leaves out loan installments: loan payments are recorded on the loan.
    invoices = invoices.where(loan_id: nil) if params[:exclude_loans].present?

    if params[:search].present?
      term = "%#{params[:search]}%"
      invoices = invoices.where("invoice_number ILIKE ? OR notes ILIKE ?", term, term)
    end

    invoices = invoices.order(due_date: :asc, created_at: :asc).limit(100)

    render json: invoices.map { |inv|
      account = inv.recipient_type == 'Account' ? inv.recipient : inv.contact&.account
      {
        id: inv.id,
        invoiceNumber: inv.invoice_number,
        invoiceDate: inv.invoice_date,
        dueDate: inv.due_date,
        totalAmount: inv.total,
        amountPaid: inv.amount_paid,
        balanceDue: inv.amount_due,
        status: inv.status,
        accountId: account&.id,
        accountName: account&.name,
        contactName: inv.contact ? "#{inv.contact.first_name} #{inv.contact.last_name}".strip : nil
      }
    }
  end

  def create
    return unless authorize_action!('accounting', 'create')

    # The receipt posts to the bank it names; without one it saved and posted
    # nothing, so the money never showed as received in the books.
    bank = @company.bank_accounts.find_by(id: cash_receipt_params[:bank_account_id]) if cash_receipt_params[:bank_account_id].present?
    return render(json: { error: 'Pick the bank account the money went into', code: 'bank_required' }, status: :unprocessable_entity) unless bank
    if (problem = DealPaymentService.bank_problem(@company, bank))
      return render json: { error: problem, code: 'bank_problem' }, status: :unprocessable_entity
    end

    cr = @company.cash_receipts.build(cash_receipt_params)
    cr.created_by_id = current_user&.id
    cr.location_id ||= Current.location_id if Current.location_id.present?

    if params[:applications].present?
      params[:applications].each do |app_params|
        cr.cash_receipt_applications.build(
          invoice_id: app_params[:invoice_id],
          amount_applied: app_params[:amount_applied]
        )
      end
    end

    applied_total = cr.cash_receipt_applications.sum { |a| a.amount_applied.to_d }
    cr.amount_applied = applied_total
    cr.amount_unapplied = cr.amount.to_d - applied_total

    if cr.save
      render json: cash_receipt_detail_json(cr.reload), status: :created
    else
      render json: { errors: cr.errors.full_messages }, status: :unprocessable_entity
    end
  end

  def void
    return unless authorize_action!('accounting', 'update')

    cr = @company.cash_receipts.not_deleted.find(params[:id])

    if cr.status == CashReceipt::STATUS_VOIDED
      return render json: { error: 'Cash receipt is already voided' }, status: :unprocessable_entity
    end

    cr.void!
    render json: cash_receipt_detail_json(cr.reload)
  end

  # POST /api/v1/cash_receipts/:id/apply_to_invoice { invoice_id, amount }
  # Applies money the receipt holds unapplied (in the deposits account) to
  # one open invoice. Same permission as recording a receipt.
  def apply_to_invoice
    return unless authorize_action!('accounting', 'create')

    cr = @company.cash_receipts.not_deleted.find_by(id: params[:id])
    return render(json: { error: 'Not found' }, status: :not_found) unless cr
    invoice = @company.invoices.where(is_deleted: [false, nil]).find_by(id: params[:invoice_id])
    return render(json: { error: 'That invoice is not one of yours.' }, status: :not_found) unless invoice

    cr.apply_unapplied_to!(invoice, params[:amount], user: current_user)
    render json: cash_receipt_detail_json(cr.reload)
  rescue CashReceipt::ApplyError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST /api/v1/cash_receipts/:id/unapply { application_id }
  def unapply
    return unless authorize_action!('accounting', 'create')

    cr = @company.cash_receipts.not_deleted.find_by(id: params[:id])
    return render(json: { error: 'Not found' }, status: :not_found) unless cr
    application = cr.cash_receipt_applications.find_by(id: params[:application_id])
    return render(json: { error: 'That application is not on this receipt.' }, status: :not_found) unless application

    cr.unapply!(application, user: current_user)
    render json: cash_receipt_detail_json(cr.reload)
  rescue CashReceipt::ApplyError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def destroy
    return unless authorize_action!('accounting', 'delete')

    cr = @company.cash_receipts.not_deleted.find(params[:id])

    # A receipt on the books stays on the list: void it instead. Deleting used
    # to void it and then hide it, which left the reversal in the ledger with
    # no receipt to explain it (voids stay on the books, 2026-12-09).
    if cr.journal_entry_id.present? || cr.status.in?([CashReceipt::STATUS_POSTED, CashReceipt::STATUS_VOIDED])
      return render json: { error: 'This receipt is on the books, so it cannot be deleted. Void it instead; a voided receipt stays on the list as the record of the reversal.' },
                    status: :unprocessable_entity
    end

    cr.update!(is_deleted: true)
    render json: { message: 'Cash receipt deleted' }
  end

  private

  def open_invoice_scope
    @company.invoices
      .where(is_deleted: [false, nil])
      .where(status: %w[sent viewed partial overdue])
      .where('amount_due > 0')
  end

  # Who pays an invoice, as open_invoices finds it: the account it was sent
  # to, the manufacturer it was sent to, the contact's account, or the
  # contact when they have no account.
  def invoice_payer(inv, recipient)
    if inv.recipient_type == 'Account' && recipient
      { key: "account:#{recipient.id}", type: 'account', id: recipient.id, name: recipient.name }
    elsif inv.recipient_type == 'Manufacturer' && recipient
      { key: "manufacturer:#{recipient.id}", type: 'manufacturer', id: recipient.id, name: recipient.name }
    elsif inv.contact&.account
      { key: "account:#{inv.contact.account.id}", type: 'account', id: inv.contact.account.id, name: inv.contact.account.name }
    elsif inv.contact
      name = inv.contact.full_name.presence || inv.contact.try(:email) || "Contact #{inv.contact.id}"
      { key: "contact:#{inv.contact.id}", type: 'contact', id: inv.contact.id, name: name }
    end
  end

  def cash_receipt_params
    params.require(:cash_receipt).permit(
      :account_id, :contact_id, :bank_account_id,
      :receipt_date, :amount, :payment_method,
      :reference_number, :memo, :customer_name, :location_id
    )
  end

  def cash_receipt_json(cr)
    {
      id: cr.id,
      receiptNumber: cr.receipt_number,
      receiptDate: cr.receipt_date,
      amount: cr.amount,
      amountApplied: cr.amount_applied,
      amountUnapplied: cr.amount_unapplied,
      paymentMethod: cr.payment_method,
      referenceNumber: cr.reference_number,
      memo: cr.memo,
      status: cr.status,
      customerName: cr.display_customer,
      accountId: cr.account_id,
      accountName: cr.account&.name,
      contactId: cr.contact_id,
      bankAccountName: cr.bank_account&.bank_name,
      journalEntryId: cr.journal_entry_id,
      createdAt: cr.created_at
    }
  end

  def cash_receipt_detail_json(cr)
    base = cash_receipt_json(cr)
    base[:applications] = cr.cash_receipt_applications.includes(:invoice).map { |app|
      {
        id: app.id,
        invoiceId: app.invoice_id,
        invoiceNumber: app.invoice&.invoice_number,
        invoiceTotalAmount: app.invoice&.total,
        invoiceBalanceDue: app.invoice&.amount_due,
        amountApplied: app.amount_applied,
        journalEntryId: app.journal_entry_id,
        canUnapply: cr.status == CashReceipt::STATUS_POSTED && cr.unappliable?(app)
      }
    }
    base
  end
end

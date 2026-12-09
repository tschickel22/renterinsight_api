# frozen_string_literal: true

class Api::V1::BillsController < ApplicationController
  include AccountingLocationScoping

  before_action :set_company_scope
  before_action :set_bill, only: [:show, :update, :destroy, :void, :record_payment, :upload_attachment, :delete_attachment]

  def index
    return unless authorize_action!('bills', 'read')

    bills = @company.bills.active
                    .includes(:vendor, :contact, :bill_line_items, :bill_payments, :location, :project)

    bills = bills.where(location_id: accounting_location_id) if accounting_location_filtered?
    # Bills for one job: tagged on the bill or on any of its lines.
    if params[:project_id].present?
      project_id = params[:project_id].to_i
      bills = bills.where(project_id: project_id)
                   .or(bills.where(id: BillLineItem.where(project_id: project_id).select(:bill_id)))
    end

    stats_scope = bills
    stats = {
      total: stats_scope.count,
      draft: stats_scope.where(status: 'draft').count,
      pending: stats_scope.where(status: 'pending').count,
      partially_paid: stats_scope.where(status: 'partially_paid').count,
      paid: stats_scope.where(status: 'paid').count,
      void: stats_scope.where(status: 'void').count,
      total_outstanding: stats_scope.where(status: %w[pending partially_paid]).sum(:balance_due)
    }

    bills = bills.where(status: params[:status]) if params[:status].present?

    # Either end of the bill date range works alone (a From date with no To
    # date used to be ignored).
    bills = bills.where(bill_date: params[:start_date]..) if params[:start_date].present?
    bills = bills.where(bill_date: ..params[:end_date]) if params[:end_date].present?

    # Owed and due by this day, overdue ones included, whenever the bill was
    # entered. The dashboard's Bills Due This Week asks for these; it used to
    # ask by bill date, so a bill entered last month and due this week (or
    # already overdue) never counted (outline issue 5). A bill with no due
    # date is due on its bill date, as AP Aging reads it.
    due_by = params[:due_by].presence && (Date.parse(params[:due_by]) rescue nil)
    if due_by
      bills = bills.unpaid.where('bills.balance_due > 0')
                   .where('COALESCE(bills.due_date, bills.bill_date) <= ?', due_by)
    end

    # Paid in a date range: the bill's last payment still standing fell in it.
    # Bills Paid (MTD) on the Bills and Payments Summary counts these, not
    # every paid bill, and goes by the payment date, not the bill date.
    if params[:paid_from].present? || params[:paid_to].present?
      paid_ids = BillPayment.counted.where(company_id: @company.id).group(:bill_id)
      paid_ids = paid_ids.having('MAX(payment_date) >= ?', params[:paid_from].to_date) if params[:paid_from].present?
      paid_ids = paid_ids.having('MAX(payment_date) <= ?', params[:paid_to].to_date) if params[:paid_to].present?
      bills = bills.where(id: paid_ids.select(:bill_id))
    end

    if params[:vendor_id].present? || params[:supplier_id].present?
      bills = bills.where(vendor_id: params[:vendor_id] || params[:supplier_id])
    end

    if params[:search].present?
      term = "%#{params[:search]}%"
      bills = bills.where(
        "bill_number ILIKE ? OR vendor_name ILIKE ? OR memo ILIKE ? OR reference_number ILIKE ?",
        term, term, term, term
      )
    end

    bills = bills.order(bill_date: :desc, created_at: :desc)

    filtered_count = bills.count
    balance_due_total = bills.sum(:balance_due).round(2) if due_by
    page = (params[:page] || 1).to_i
    per_page = [(params[:per_page] || 50).to_i, 200].min
    bills = bills.offset((page - 1) * per_page).limit(per_page)

    render json: {
      items: bills.as_json(
        include: {
          vendor: { only: [:id, :name, :vendor_type] },
          contact: { only: [:id, :first_name, :last_name] },
          location: { only: [:id, :name] },
          project: { only: [:id, :name, :project_number] },
          bill_line_items: {
            include: { chart_of_account: { only: [:id, :account_number, :name] } }
          },
          bill_payments: { only: [:id, :amount, :payment_date, :payment_method, :check_number, :awaiting_print] }
        },
        methods: [:vendor_display_name, :amount_awaiting_print]
      ),
      meta: {
        total: filtered_count,
        page: page,
        per_page: per_page,
        total_pages: (filtered_count.to_f / per_page).ceil,
        stats: stats
      }.tap { |meta| meta[:balance_due_total] = balance_due_total if due_by }
    }
  end

  def show
    return unless authorize_action!('bills', 'read')

    render json: @bill.as_json(
      include: {
        vendor: { only: [:id, :name, :vendor_type] },
        contact: { only: [:id, :first_name, :last_name] },
        location: { only: [:id, :name] },
        project: { only: [:id, :name, :project_number] },
        bill_line_items: {
          include: {
            chart_of_account: { only: [:id, :account_number, :name] },
            location: { only: [:id, :name] }
          }
        },
        bill_payments: {
          include: {
            bank_account: { only: [:id, :bank_name, :account_purpose] },
            chart_of_account: { only: [:id, :account_number, :name] },
            journal_entry: { only: [:id, :entry_number] }
          }
        },
        journal_entry: { only: [:id, :entry_number] }
      },
      methods: [:vendor_display_name, :amount_awaiting_print]
    )
  end

  def create
    return unless authorize_action!('bills', 'create')

    bill = @company.bills.build(bill_params)
    bill.created_by = current_user
    bill.location_id ||= Current.location_id

    bill.status = 'pending' if params[:submit].to_s == 'true' && bill.status == 'draft'

    if bill.save
      render json: serialize_bill(bill), status: :created
    else
      render json: { errors: bill.errors }, status: :unprocessable_entity
    end
  end

  def update
    return unless authorize_action!('bills', 'update')

    if @bill.status == 'paid'
      return render json: { error: 'Cannot edit a fully paid bill' }, status: :unprocessable_entity
    end
    if @bill.status == 'void'
      return render json: { error: 'Cannot edit a voided bill' }, status: :unprocessable_entity
    end

    was_draft = @bill.status == 'draft'

    if @bill.update(bill_params)
      if was_draft && @bill.status == 'pending' && @bill.journal_entry_id.nil?
        @bill.send(:auto_post_bill_je)
      end

      render json: serialize_bill(@bill)
    else
      render json: { errors: @bill.errors }, status: :unprocessable_entity
    end
  end

  def destroy
    return unless authorize_action!('bills', 'delete')

    if @bill.status == 'paid' || @bill.bill_payments.any?
      return render json: { error: 'Cannot delete a bill with payments. Void it instead.' }, status: :unprocessable_entity
    end

    je = @bill.journal_entry
    @bill.update!(is_deleted: true, journal_entry_id: nil)
    je&.destroy
    head :no_content
  end

  # POST /api/v1/bills/:id/void
  def void
    return unless authorize_action!('bills', 'update')
    @bill.void!
    render json: { message: 'Bill voided', bill: serialize_bill(@bill.reload) }
  rescue => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST /api/v1/bills/:id/record_payment
  def record_payment
    return unless authorize_action!('bills', 'update')

    attrs = payment_params
    method = attrs[:payment_method].to_s

    # Both accounts must be this company's: the payment posts against them.
    if attrs[:bank_account_id].present? && !company_bank_accounts.exists?(id: attrs[:bank_account_id])
      return render json: { error: 'Bank account not found' }, status: :unprocessable_entity
    end
    if attrs[:chart_of_account_id].present? && !@company.chart_of_accounts.exists?(id: attrs[:chart_of_account_id])
      return render json: { error: 'Account not found' }, status: :unprocessable_entity
    end

    # A cash payment with no account posted nothing: the bill read Paid while
    # Accounts Payable stayed owed in the books.
    if method == 'cash' && attrs[:bank_account_id].blank? && attrs[:chart_of_account_id].blank?
      return render json: { error: 'Choose the account the cash was paid from' },
                    status: :unprocessable_entity
    end

    # A check queued for this bill that has not printed has not paid it yet,
    # but it will: paying past it would pay the vendor twice.
    awaiting = @bill.amount_awaiting_print
    if awaiting.positive? && attrs[:amount].to_d > @bill.balance_due.to_d - awaiting + BigDecimal('0.005')
      left = [@bill.balance_due.to_d - awaiting, 0].max
      return render json: { error: "A check for #{format('$%.2f', awaiting)} is already queued for this bill and has not printed. " \
                                   "Print or void that check first, or pay no more than #{format('$%.2f', left)}." },
                    status: :unprocessable_entity
    end

    # A bill paid by credit card is owed to the card now: the payment credits
    # the card's liability account, never a bank account.
    if method == 'credit_card'
      card = attrs[:bank_account_id].present? && company_bank_accounts.find_by(id: attrs[:bank_account_id])
      unless card && card.account_type == 'credit_card'
        return render json: { error: 'Choose the credit card the bill was paid with' }, status: :unprocessable_entity
      end
      unless card.chart_of_account_id
        return render json: { error: "#{card.bank_name} is not linked to a ledger account yet. Link it under Accounting, Banking, then pay the bill." },
                      status: :unprocessable_entity
      end
      attrs = attrs.except(:chart_of_account_id)
    end

    if method == BillPayment::PAYMENT_METHOD_PRINT_CHECK
      if attrs[:bank_account_id].blank?
        return render json: { error: 'bank_account_id is required for print_check payments' },
                      status: :unprocessable_entity
      end
      bank_account = company_bank_accounts.find_by(id: attrs[:bank_account_id])
      unless bank_account&.check_printing_enabled
        return render json: { error: 'Bank account does not have check printing enabled' },
                      status: :unprocessable_entity
      end
      # check_number is assigned at print time — strip any value the client sent.
      attrs = attrs.except(:check_number)
    elsif method == BillPayment::PAYMENT_METHOD_CHECK
      if attrs[:check_number].blank?
        return render json: { error: 'check_number is required for check payments' },
                      status: :unprocessable_entity
      end
      if attrs[:bank_account_id].blank?
        return render json: { error: 'bank_account_id is required for check payments' },
                      status: :unprocessable_entity
      end
    end

    payment = @bill.record_payment!(attrs.merge(created_by: current_user))
    queued_check = payment.printed_checks.first if method == BillPayment::PAYMENT_METHOD_PRINT_CHECK

    render json: {
      message: queued_check ? 'Check queued for printing. The bill is paid when the check prints.' : 'Payment recorded',
      payment: payment.as_json(include: { journal_entry: { only: [:id, :entry_number] } }),
      printed_check_id: queued_check&.id,
      bill: serialize_bill(@bill.reload)
    }
  rescue => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST /api/v1/bills/:id/upload_attachment
  def upload_attachment
    return unless authorize_action!('bills', 'update')

    file = params[:file]
    return render json: { error: 'No file provided' }, status: :bad_request unless file

    result = PrivateFiles.upload(file, folder: "bills/#{@company.id}/#{@bill.id}")

    attachment = {
      'url' => result[:ref],
      's3_key' => result[:key],
      'filename' => file.original_filename,
      'size' => result[:size],
      'content_type' => result[:content_type],
      'uploaded_at' => Time.current.iso8601,
      'uploaded_by_id' => current_user&.id
    }

    @bill.update!(attachments: (@bill.attachments || []) + [attachment])

    render json: PrivateFiles.presign_attachments([attachment], 'url').first
  rescue => e
    Rails.logger.error("[Bills] Attachment upload failed for bill #{@bill.id}: #{e.message}")
    render json: { error: "Upload failed: #{e.message}" }, status: :unprocessable_entity
  end

  # POST /api/v1/bills/bulk_action
  def bulk_action
    return unless authorize_action!('bills', 'update')

    bill_ids = params[:bill_ids] || []
    action = params[:action_type]

    return render json: { error: 'No bills selected' }, status: :bad_request if bill_ids.empty?
    return render json: { error: 'Invalid action' }, status: :bad_request unless %w[delete void post queue_for_printing].include?(action)

    bills = @company.bills.active.where(id: bill_ids)
    results = { success: 0, failed: 0, errors: [] }

    # Queue for printing requires a bank account
    bank_account = nil
    if action == 'queue_for_printing'
      bank_account = @company.bank_accounts.find_by(id: params[:bank_account_id])
      unless bank_account&.check_printing_enabled
        return render json: { error: 'Select a bank account with check printing enabled' }, status: :unprocessable_entity
      end
    end

    bills.each do |bill|
      begin
        case action
        when 'delete'
          if bill.status == 'paid' || bill.bill_payments.any?
            results[:errors] << "#{bill.bill_number}: Cannot delete a bill with payments"
            results[:failed] += 1
          else
            je = bill.journal_entry
            bill.update!(is_deleted: true, journal_entry_id: nil)
            je&.destroy
            results[:success] += 1
          end
        when 'void'
          bill.void!
          results[:success] += 1
        when 'post'
          if bill.status == 'draft'
            bill.update!(status: 'pending')
            bill.send(:auto_post_bill_je) if bill.journal_entry_id.nil?
            results[:success] += 1
          else
            results[:errors] << "#{bill.bill_number}: Only draft bills can be posted"
            results[:failed] += 1
          end
        when 'queue_for_printing'
          # Post draft bills first
          if bill.status == 'draft'
            bill.update!(status: 'pending')
            bill.send(:auto_post_bill_je) if bill.journal_entry_id.nil?
          end
          # Checks already queued for it count against what is left to pay,
          # or queuing twice would print two checks for one bill.
          to_queue = bill.balance_due.to_d - bill.amount_awaiting_print
          if bill.balance_due.to_d <= 0
            results[:errors] << "#{bill.bill_number}: No balance due"
            results[:failed] += 1
          elsif to_queue <= 0
            results[:errors] << "#{bill.bill_number}: A check is already queued for this bill"
            results[:failed] += 1
          else
            bill.record_payment!(
              amount: to_queue,
              payment_date: @company.today,
              payment_method: 'print_check',
              bank_account_id: bank_account.id,
              created_by: current_user
            )
            results[:success] += 1
          end
        end
      rescue => e
        results[:errors] << "#{bill.bill_number}: #{e.message}"
        results[:failed] += 1
      end
    end

    render json: results
  end

  # POST /api/v1/bills/scan_receipt
  def scan_receipt
    return unless authorize_action!('bills', 'create')

    file = params[:file]
    unless file.present?
      return render json: { error: 'No file provided. Upload a receipt or bill image.' }, status: :bad_request
    end

    begin
      service = Accounting::BillScanService.new(@company, current_user)
      result = service.scan(file)

      if result[:vendor_name].present?
        vendor = @company.vendors.where('name ILIKE ?', "%#{result[:vendor_name]}%").first
        result[:matched_vendor_id] = vendor&.id
        result[:matched_vendor_name] = vendor&.name
      end

      if result[:line_items].present?
        result[:line_items].each do |item|
          hint = item[:category_hint]
          next if hint.blank?
          account = find_expense_account_for_hint(hint)
          item[:suggested_account_id] = account&.id
          item[:suggested_account_name] = account ? "#{account.account_number} — #{account.name}" : nil
        end
      end

      render json: { scan: result }
    rescue Accounting::BillScanService::ScanError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end
  end

  # DELETE /api/v1/bills/:id/attachments/:s3_key
  def delete_attachment
    return unless authorize_action!('bills', 'update')

    key = params[:s3_key]
    # Only a file attached to this bill; the key comes from the URL.
    att = (@bill.attachments || []).find { |a| a['s3_key'] == key }
    return render json: { error: 'Attachment not found' }, status: :not_found unless att

    PrivateFiles.delete(att['url'].presence || key)
    @bill.update!(attachments: (@bill.attachments || []) - [att])
    head :no_content
  end

  private

  def set_bill
    @bill = @company.bills.find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: 'Bill not found' }, status: :not_found
  end

  def bill_params
    permitted = params.require(:bill).permit(
      :vendor_id, :supplier_id, :contact_id, :location_id, :vendor_name,
      :bill_date, :due_date, :status, :payment_terms,
      :tax_amount, :memo, :notes, :reference_number, :ap_account_id, :project_id, :project_phase_id,
      bill_line_items_attributes: [
        :id, :chart_of_account_id, :amount, :description,
        :location_id, :department, :project_id, :no_project, :position, :_destroy
      ]
    )

    # Back-compat: callers may still send supplier_id; map to vendor_id.
    if permitted[:supplier_id].present? && permitted[:vendor_id].blank?
      permitted[:vendor_id] = permitted.delete(:supplier_id)
    else
      permitted.delete(:supplier_id)
    end

    permitted
  end

  # Bank accounts may carry company_id or belong only through their location.
  # Mirrors PrintedChecksController#company_scoped_bank_accounts.
  def company_bank_accounts
    BankAccount
      .joins('LEFT JOIN locations ON locations.id = bank_accounts.location_id')
      .where('bank_accounts.company_id = ? OR locations.company_id = ?', @company.id, @company.id)
      .where(is_deleted: [false, nil])
  end

  def payment_params
    params.require(:payment).permit(
      :amount, :payment_date, :payment_method,
      :check_number, :bank_account_id, :chart_of_account_id, :memo
    )
  end

  # Match a category hint string from bill scanning to a COA expense account
  def find_expense_account_for_hint(hint)
    return nil if hint.blank?

    mappings = {
      'office_supplies' => %w[office supplies],
      'utilities' => %w[utilities electric gas water],
      'repairs' => %w[repairs maintenance],
      'travel' => %w[travel mileage],
      'meals' => %w[meals entertainment dining],
      'insurance' => %w[insurance],
      'rent' => %w[rent lease occupancy],
      'professional_services' => %w[professional legal accounting consulting],
      'advertising' => %w[advertising marketing promotion],
      'vehicle_expense' => %w[vehicle auto fuel gas],
      'equipment' => %w[equipment tools]
    }

    keywords = mappings[hint] || [hint.to_s.gsub('_', ' ')]

    keywords.each do |keyword|
      account = @company.chart_of_accounts
        .where(account_type: 'expense', is_active: true, is_header: false)
        .where('name ILIKE ?', "%#{keyword}%")
        .first
      return account if account
    end

    nil
  end

  def serialize_bill(bill)
    bill.as_json(
      include: {
        vendor: { only: [:id, :name, :vendor_type] },
        contact: { only: [:id, :first_name, :last_name] },
        location: { only: [:id, :name] },
        project: { only: [:id, :name, :project_number] },
        bill_line_items: {
          include: { chart_of_account: { only: [:id, :account_number, :name] } }
        },
        bill_payments: { only: [:id, :amount, :payment_date, :payment_method, :check_number, :awaiting_print] },
        journal_entry: { only: [:id, :entry_number] }
      },
      methods: [:vendor_display_name, :amount_awaiting_print]
    ).merge(
      # E109: cost lines typed on a job before this bill, now paid through it
      # instead of counted a second time.
      'adopted_cost_lines' => bill.project_cost_items.not_deleted.includes(:project)
                                  .select { |i| i.metadata.to_h['adopted_by_bill'] == bill.id }
                                  .map { |i| { 'id' => i.id, 'description' => i.description, 'project_name' => i.project&.name } }
    )
  end
end

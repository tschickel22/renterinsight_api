class Api::V1::InvoicesController < ApplicationController
  before_action :set_company_scope
  before_action :set_invoice, only: [:show, :update, :destroy, :send_invoice, :send_sms, :mark_paid, :cancel, :pdf, :draw_schedule_pdf, :finalize]
  
  def index
    return unless authorize_action!('finance', 'read')
    
    invoices = @company.invoices.not_deleted
    
    # Apply location selector filter (if user selected a specific location)
    # Note: For invoices, we don't enforce strict RBAC location filtering
    # because invoices may not always have a location_id assigned
    # A deal's own invoices (its Invoices tab) show whatever location is picked
    # in the header: the deal opens either way, and hiding its invoice made the
    # tab read "0" for a deal at another location.
    invoices = invoices.for_current_location unless params[:deal_id].present?
    
    # IMPORTANT: Exclude future loan invoices by default (unless explicitly requested)
    # This prevents loan payment schedules from cluttering the invoice list
    unless params[:include_future_loan_invoices] == 'true'
      invoices = invoices.where(
        "(invoices.loan_id IS NULL) OR "\
        "(invoices.loan_id IS NOT NULL AND (invoices.status != 'draft' OR invoices.due_date <= ?))",
        Date.current
      )
    end
    
    # Filters
    if params[:status].present?
      if params[:status] == 'open'
        # Open invoices = all except paid and cancelled
        invoices = invoices.where.not(status: ['paid', 'cancelled'])
      else
        # Specific status filter
        invoices = invoices.where(status: params[:status])
      end
    end
    invoices = invoices.where(contact_id: params[:contact_id]) if params[:contact_id].present?
    invoices = invoices.where(deal_id: params[:deal_id]) if params[:deal_id].present?
    
    # Date range filter
    if params[:start_date].present?
      start_date = Date.parse(params[:start_date])
      invoices = invoices.where('invoice_date >= ?', start_date)
    end
    if params[:end_date].present?
      end_date = Date.parse(params[:end_date])
      invoices = invoices.where('invoice_date <= ?', end_date)
    end
    
    # Filter by account through contacts
    if params[:account_id].present?
      account_contact_ids = @company.contacts.where(account_id: params[:account_id]).pluck(:id)
      invoices = invoices.where(contact_id: account_contact_ids)
    end
    invoices = invoices.overdue if params[:overdue] == 'true'
    
    # Search
    if params[:search].present?
      search_term = "%#{params[:search]}%"
      invoices = invoices.joins(:contact).where(
        'invoices.invoice_number ILIKE ? OR contacts.first_name ILIKE ? OR contacts.last_name ILIKE ?',
        search_term, search_term, search_term
      )
    end
    
    invoices = invoices.includes(:contact, :location, :invoice_items, :deal)
                       .order(invoice_date: :desc)
    
    # Serialize with recipient information
    render json: invoices.map { |invoice| serialize_invoice_list_item(invoice) }
  end
  
  def show
    return unless authorize_action!('finance', 'read')
    
    render json: serialize_invoice(@invoice)
  end
  
  def create
    return unless authorize_action!('finance', 'create')
    
    Rails.logger.info "📝 [Invoices#create] Received params: #{params.inspect}"
    Rails.logger.info "📝 [Invoices#create] Invoice items count: #{invoice_params[:invoice_items_attributes]&.length || 0}"
    
    invoice = @company.invoices.build(invoice_params)
    invoice.location_id ||= Current.location_id if Current.location_id.present?
    
    # RBAC fallback
    if invoice.location_id.nil? && current_user.uses_rbac? && !current_user.effective_admin?
      location_ids = permission_service.accessible_location_ids
      invoice.location_id = location_ids.first if location_ids.any?
    end

    # Final backstop — every invoice must have a location. If nothing resolved from
    # params, Current context, or RBAC, fall back to the company's first active location.
    # This enforces the 'every invoice has a location' business rule for platform admins
    # and any caller that forgets to pass location_id.
    if invoice.location_id.nil?
      fallback_location = @company.locations.where(active: true, is_deleted: [false, nil]).order(:id).first
      if fallback_location
        invoice.location_id = fallback_location.id
        Rails.logger.warn "⚠️  [Invoices#create] No location provided for new invoice; falling back to #{fallback_location.name} (id=#{fallback_location.id})"
      else
        Rails.logger.error "🚫 [Invoices#create] Cannot create invoice — company #{@company.id} has no active locations"
        return render json: { errors: { location_id: ['No active location available for this company'] } }, status: :unprocessable_entity
      end
    end

    if invoice.save
      Rails.logger.info "✅ [Invoices#create] Invoice saved with #{invoice.invoice_items.count} items"
      invoice.invoice_items.each_with_index do |item, idx|
        Rails.logger.info "   Item #{idx + 1}: #{item.description} - Qty: #{item.quantity} - Rate: #{item.rate}"
      end
      render json: invoice, include: [:contact, :invoice_items], status: :created
    else
      render json: { errors: invoice.errors }, status: :unprocessable_entity
    end
  end
  
  # What can change on a deal's invoice awaiting approval: the words to the
  # customer. Everything it bills comes from the deal.
  # POST /api/v1/invoices/tax_preview
  # A stand-alone home sale's tax by the state's rules (E119) for the invoice
  # form before it is saved: the state and county lines, its Deliver to, and
  # the counties to choose from. { home_sale: false } for anything else.
  def tax_preview
    return unless authorize_action!('invoices', 'read')

    raw = params.fetch(:invoice, {}).to_unsafe_h
    pick = ->(key) { raw[key] || raw[key.camelize(:lower)] }
    invoice = @company.invoices.new(
      deal_id: pick.('deal_id').presence, tax_county: pick.('tax_county'), site_county: pick.('site_county'),
      delivery_point: pick.('delivery_point'), delivery_street: pick.('delivery_street'), delivery_city: pick.('delivery_city'),
      delivery_state: pick.('delivery_state'), delivery_zip: pick.('delivery_zip'), billing_state: pick.('billing_state')
    )
    invoice.deal_id = nil if invoice.deal_id && !@company.deals.exists?(id: invoice.deal_id)
    invoice.contact = @company.contacts.find_by(id: pick.('contact_id')) if pick.('contact_id').present?
    loc = pick.('location_id').presence || Current.location_id
    invoice.location = @company.locations.find_by(id: loc) if loc.present?
    Array(raw['items'] || raw['invoice_items_attributes']).each do |i|
      next unless i.is_a?(Hash)

      i = i.with_indifferent_access
      next if ActiveModel::Type::Boolean.new.cast(i[:_destroy])

      qty = (i[:quantity].presence || 1).to_d
      amount = i[:amount].presence&.to_d || (qty * i[:rate].to_d)
      vehicle = i[:itemable_type] == 'Vehicle' && i[:itemable_id].present? ? @company.vehicles.find_by(id: i[:itemable_id]) : nil
      invoice.invoice_items.build(description: i[:description].presence || 'Line', quantity: qty, rate: i[:rate].to_d, amount: amount,
                                  category: i[:category].presence, taxable: ActiveModel::Type::Boolean.new.cast(i[:taxable]) || false,
                                  itemable: vehicle)
    end

    deliver_to = Tax::DeliverTo.for(invoice.deal || invoice)
    state, from = invoice.tax_state_with_source
    rate_state = { state: state, from: from }
    result = invoice.home_sale_tax
    return render json: { home_sale: false, deliver_to: deliver_to, rate_state: rate_state } unless result

    lookup = Tax::CountyLookup.new(invoice)
    render json: { home_sale: true, state: result[:state], county_choices: result.dig(:county, :choices) || [],
                   county_source: invoice.tax_county.present? ? 'rep' : 'lookup',
                   county_lookup: lookup.needed? ? invoice.county_lookup : nil, county_from: lookup.preferred,
                   deliver_to: deliver_to, rate_state: rate_state, tax: result.slice(*Quote::TAX_DETAIL_KEYS) }
  end

  AWAITING_APPROVAL_EDITABLE = %w[notes terms footer_text].freeze

  def update
    return unless authorize_action!('finance', 'update')

    attrs = invoice_params
    if @invoice.awaiting_deal_approval?
      blocked = attrs.keys - AWAITING_APPROVAL_EDITABLE
      if blocked.any?
        return render json: { error: awaiting_approval_message(@invoice), code: 'awaiting_deal_approval' }, status: :unprocessable_entity
      end
    end

    if @invoice.update(attrs)
      render json: @invoice, include: [:contact, :invoice_items]
    else
      render json: { errors: @invoice.errors }, status: :unprocessable_entity
    end
  end
  
  def destroy
    return unless authorize_action!('finance', 'delete')
    
    @invoice.update(is_deleted: true)
    head :no_content
  end

  def pdf
    return unless authorize_action!('finance', 'read')
    
    pdf_content = generate_invoice_pdf(@invoice)
    
    send_data pdf_content,
      filename: "Invoice-#{@invoice.invoice_number}.pdf",
      type: 'application/pdf',
      disposition: 'attachment'
  end

  def draw_schedule_pdf
    return unless authorize_action!('finance', 'read')

    unless @invoice.draw_schedule.present? && @invoice.draw_schedule['draws'].present?
      return render json: { error: 'No draw schedule on this invoice' }, status: :unprocessable_entity
    end

    pdf_content = generate_draw_schedule_pdf(@invoice)

    send_data pdf_content,
      filename: "DrawSchedule-#{@invoice.invoice_number}.pdf",
      type: 'application/pdf',
      disposition: 'attachment'
  end
  
  def send_invoice
    return unless authorize_action!('finance', 'update')
    
    # Get send preferences from params (default to email only for backwards compatibility)
    send_email = params[:send_email].nil? ? true : ActiveModel::Type::Boolean.new.cast(params[:send_email])
    send_sms = params[:send_sms].nil? ? false : ActiveModel::Type::Boolean.new.cast(params[:send_sms])
    
    sent_methods = []
    errors = []
    
    # Send email if requested
    if send_email
      begin
        InvoiceMailer.invoice_email(@invoice).deliver_later
        sent_methods << 'email'
        Rails.logger.info "[InvoicesController#send_invoice] Email queued for invoice #{@invoice.id}"
      rescue => e
        errors << "email: #{e.message}"
        Rails.logger.error "[InvoicesController#send_invoice] Email failed: #{e.message}"
      end
    end
    
    # Send SMS if requested
    if send_sms
      begin
        # Initialize SMS service with location/company for three-tier inheritance
        sms_service = SmsService.new(
          location: @invoice.location,
          company: @invoice.company
        )
        
        # Send SMS notification
        result = sms_service.send_invoice_notification(@invoice)
        
        if result[:success]
          sent_methods << 'SMS'
          Rails.logger.info "[InvoicesController#send_invoice] SMS sent - SID: #{result[:message_sid]}"
        else
          errors << "SMS: #{result[:error]}"
          Rails.logger.error "[InvoicesController#send_invoice] SMS failed: #{result[:error]}"
        end
      rescue => e
        errors << "SMS: #{e.message}"
        Rails.logger.error "[InvoicesController#send_invoice] SMS exception: #{e.message}"
      end
    end
    
    # Only mark as sent if currently draft and at least one method succeeded
    if sent_methods.any? && (@invoice.draft? || @invoice.finalized?)
      @invoice.mark_as_sent!
    end
    
    # Build response message
    if sent_methods.any?
      message = "Invoice sent successfully via #{sent_methods.join(' and ')}"
      message += ". Errors: #{errors.join(', ')}" if errors.any?
      render json: { message: message, invoice: serialize_invoice(@invoice.reload) }
    elsif errors.any?
      render json: { error: "Failed to send invoice: #{errors.join(', ')}" }, status: :unprocessable_entity
    else
      render json: { error: 'No delivery method selected' }, status: :unprocessable_entity
    end
  end
  
  def send_sms
    return unless authorize_action!('finance', 'update')
    
    # Initialize SMS service with location/company for three-tier inheritance
    sms_service = SmsService.new(
      location: @invoice.location,
      company: @invoice.company
    )
    
    # Send SMS notification
    result = sms_service.send_invoice_notification(@invoice)
    
    if result[:success]
      Rails.logger.info "[InvoicesController#send_sms] SMS sent - SID: #{result[:message_sid]}"
      render json: { 
        message: 'SMS notification sent successfully', 
        invoice: @invoice,
        message_sid: result[:message_sid]
      }
    else
      Rails.logger.error "[InvoicesController#send_sms] SMS failed: #{result[:error]}"
      render json: { 
        error: result[:error] || 'Failed to send SMS notification' 
      }, status: :unprocessable_entity
    end
  end
  
  def mark_paid
    return unless authorize_action!('finance', 'update')

    if @invoice.awaiting_deal_approval?
      return render json: { error: 'This deal is not approved yet. Take the money as a deposit with Record Payment on the deal.', code: 'awaiting_deal_approval' }, status: :unprocessable_entity
    end

    # A deal's invoice: approval booked what it bills as owed, so a payment on
    # it must reach the books. It used to save only a payment record, which
    # posts nothing unless "auto-post payments" is on (off for most dealers),
    # leaving the invoice paid and the ledger still owed.
    if (deal = deal_for_invoice(@invoice))
      return record_deal_invoice_payment(deal)
    end

    # Every payment says which bank the money went into, as a deal payment
    # does. Without one it reached the books only when a default bank was
    # linked, so a wire could be marked paid and never be in the ledger.
    bank = @company.bank_accounts.find_by(id: params[:bank_account_id]) if params[:bank_account_id].present?
    unless bank
      return render json: { error: 'Pick the bank account the money went into', code: 'bank_required' }, status: :unprocessable_entity
    end
    if (problem = DealPaymentService.bank_problem(@company, bank))
      return render json: { error: problem, code: 'bank_problem' }, status: :unprocessable_entity
    end

    amount = params[:amount]&.to_f || @invoice.amount_due
    payment_date = begin
      params[:payment_date].present? ? Date.iso8601(params[:payment_date].to_s) : nil
    rescue Date::Error
      nil
    end
    metadata = { notes: params[:notes], payment_method: params[:payment_method].presence,
                 reference_number: params[:reference_number].presence }.compact

    if @invoice.record_payment!(amount, 'manual', metadata, bank_account_id: bank.id, payment_date: payment_date)
      render json: { message: 'Payment recorded', invoice: @invoice.reload }
    else
      render json: { error: 'Failed to record payment' }, status: :unprocessable_entity
    end
  end
  
  def cancel
    return unless authorize_action!('finance', 'delete')
    
    if @invoice.update(status: 'cancelled')
      render json: @invoice
    else
      render json: { errors: @invoice.errors }, status: :unprocessable_entity
    end
  end

  def finalize
    return unless authorize_action!('finance', 'update')

    if @invoice.awaiting_deal_approval?
      return render json: { error: awaiting_approval_message(@invoice), code: 'awaiting_deal_approval' }, status: :unprocessable_entity
    end

    unless @invoice.draft?
      return render json: { error: 'Only draft invoices can be finalized' }, status: :unprocessable_entity
    end
    
    if @invoice.finalize!
      render json: { message: 'Invoice finalized', invoice: serialize_invoice(@invoice.reload) }
    else
      render json: { errors: @invoice.errors }, status: :unprocessable_entity
    end
  end
  
  def stats
    return unless authorize_action!('finance', 'read')
    
    base_invoices = @company.invoices.not_deleted
    
    # Apply account filter if provided - filter through contacts
    if params[:account_id].present?
      account_contact_ids = @company.contacts.where(account_id: params[:account_id]).pluck(:id)
      base_invoices = base_invoices.where(contact_id: account_contact_ids)
    end
    
    # Apply location selector filter
    base_invoices = base_invoices.where(location_id: Current.location_id) if Current.location_filtered?
    
    # CRITICAL: Exclude future loan invoices from stats (don't count draft loan payments not yet due)
    # This prevents inflated outstanding amounts from future loan payment schedules
    base_invoices = base_invoices.where(
      "(invoices.loan_id IS NULL) OR "\
      "(invoices.loan_id IS NOT NULL AND (invoices.status != 'draft' OR invoices.due_date <= ?))",
      Date.current
    )
    
    # Total count
    total_count = base_invoices.count
    
    # Unpaid count (draft, sent, viewed, partial, overdue - NOT paid or cancelled)
    unpaid_count = base_invoices.where.not(status: ['paid', 'cancelled']).count
    
    # Overdue count (status='overdue' OR past due date and not paid/cancelled/draft)
    overdue_count = base_invoices.where(
      "status = 'overdue' OR (due_date < ? AND status NOT IN (?))",
      Date.current,
      %w[paid cancelled draft]
    ).count
    
    # Total outstanding (sum of amount_due for all unpaid invoices)
    total_outstanding = base_invoices
      .where.not(status: ['paid', 'cancelled'])
      .sum(:amount_due)
    
    # Paid this month (invoices with status='paid' and paid_at in current month)
    start_of_month = Date.current.beginning_of_month.beginning_of_day
    end_of_month = Date.current.end_of_month.end_of_day
    paid_this_month = base_invoices
      .where(status: 'paid')
      .where(paid_at: start_of_month..end_of_month)
      .sum(:total)
    
    # Payment success rate (completed payments / total payments this month).
    # A "payment on an invoice" is one that has at least one PaymentApplication
    # against an Invoice; DISTINCT since a split payment joins multiple rows.
    month_payments = @company.payments
      .joins(:payment_applications)
      .where(payment_applications: { applicable_type: 'Invoice' })
      .where(created_at: start_of_month..end_of_month)
      .distinct
    
    if Current.location_filtered?
      month_payments = month_payments.where(location_id: Current.location_id)
    end
    
    total_payments = month_payments.count
    successful_payments = month_payments.where(status: 'completed').count
    success_rate = total_payments > 0 ? (successful_payments.to_f / total_payments * 100).round(1) : 0
    
    render json: {
      total_count: total_count,
      unpaid_count: unpaid_count,
      overdue_count: overdue_count,
      total_outstanding: total_outstanding.to_f,
      paid_this_month: paid_this_month.to_f,
      payment_success_rate: success_rate,
      successful_payments_count: successful_payments
    }
  end
  
  # Convert a quote to an invoice
  def convert_from_quote
    return unless authorize_action!('finance', 'create')
    
    quote = @company.quotes.find(params[:quote_id])
    
    # Check if quote already converted
    if quote.invoices.any?
      return render json: { 
        error: 'Quote already converted to invoice',
        existing_invoice_id: quote.invoices.first.id
      }, status: :unprocessable_entity
    end
    
    quote_settings = Setting.get('Company', @company.id, 'quotes') || {}

    # Create invoice from quote
    invoice = @company.invoices.build(
      quote_id: quote.id,
      contact_id: quote.contact_id,
      location_id: quote.location_id || Current.location_id || @company.locations.where(active: true, is_deleted: [false, nil]).order(:id).first&.id,
      sales_rep_id: params[:sales_rep_id] || current_user.id, # Default to current user
      invoice_date: Date.current,
      due_date: Date.current + 30.days, # Default 30 days
      deal_id: quote.deal_id,
      tax_rate: quote.tax_rate || quote_settings['defaultTaxRate'] || 0,
      notes: quote.notes,
      terms: params[:terms] || quote.terms.presence || quote_settings['defaultTermsConditions'],
      # Where the buyer takes the home, so a home sale is taxed as the quote was (E119).
      delivery_point: quote.delivery_point, delivery_street: quote.delivery_street, delivery_city: quote.delivery_city,
      delivery_state: quote.delivery_state, delivery_zip: quote.delivery_zip, site_county: quote.site_county,
      tax_county: quote.tax_county, billing_state: quote.billing_state
    )
    
    # Copy line items from quote
    # Stored line keys vary by where the quote was built, so read them either way.
    Array(quote.items).map(&:with_indifferent_access).each do |quote_item|
      invoice.invoice_items.build(
        description: quote_item[:description].presence || quote_item[:name],
        quantity: quote_item[:quantity] || 1,
        rate: quote_item[:unitPrice] || quote_item[:unit_price] || quote_item[:price] || 0,
        item_type: quote_item[:itemType] || 'custom',
        itemable_type: quote_item[:itemable_type],
        itemable_id: quote_item[:itemable_id],
        category: quote_item[:category].presence,
        taxable: ActiveModel::Type::Boolean.new.cast(quote_item[:taxable]) || false,
        commission_type: 'full_commission' # Default
      )
    end
    
    if invoice.save
      render json: serialize_invoice(invoice), status: :created
    else
      render json: { errors: invoice.errors }, status: :unprocessable_entity
    end
  end
  
  # Manual override to mark inventory as used
  def mark_inventory_used
    return unless authorize_action!('finance', 'update')
    
    invoice = @company.invoices.find(params[:id])
    
    begin
      invoice.force_mark_inventory_as_used!(current_user)
      render json: { 
        message: 'Inventory marked as used', 
        invoice: serialize_invoice(invoice.reload) 
      }
    rescue => e
      render json: { 
        error: "Failed to mark inventory as used: #{e.message}" 
      }, status: :unprocessable_entity
    end
  end
  
  private
  
  def set_invoice
    @invoice = @company.invoices.includes(:invoice_items, :payments).find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: 'Invoice not found' }, status: :not_found
  end
  
  def invoice_params
    params.require(:invoice).permit(
      :contact_id, :location_id, :listing_id, :deal_id, :quote_id, :sales_rep_id,
      :invoice_date, :due_date, :tax_rate,
      :notes, :terms, :footer_text,
      # Addresses (billing + delivery)
      :billing_street, :billing_city, :billing_state, :billing_zip, :billing_country,
      :delivery_street, :delivery_city, :delivery_state, :delivery_zip, :delivery_country,
      # A stand-alone home sale's Deliver to: pickup or homesite, the site's county, the county for tax (E119)
      :delivery_point, :site_county, :tax_county,
      # Custom fields
      custom_field_values: {},
      draw_schedule: {},
      invoice_items_attributes: [
        :id, :item_type, :description, :quantity, :rate, :amount, :listing_id, :position,
        :itemable_type, :itemable_id, :commission_type,
        :category, :cost, :taxable, :tax_rate, :notes,
        :_destroy
      ]
    )
  end
  
  def deal_for_invoice(invoice)
    @deal_for_invoice ||= {}
    return @deal_for_invoice[invoice.id] if @deal_for_invoice.key?(invoice.id)

    @deal_for_invoice[invoice.id] = @company.deals.where(deleted_at: nil).find_by(deal_invoice_id: invoice.id)
  end

  def record_deal_invoice_payment(deal)
    service = DealPaymentService.new(deal, user: current_user)
    bank_id = params[:bank_account_id].presence ||
              AccountingSettings.for_company(@company).default_bank_account_id
    method = { 'money_order' => 'other' }.fetch(params[:payment_method].to_s, params[:payment_method].presence)
    entry = service.build_entry(
      amount: params[:amount].presence || @invoice.amount_due, payment_date: params[:payment_date],
      payment_method: method, bank_account_id: bank_id, reference_number: params[:reference_number], memo: params[:notes]
    )
    if entry.amount > @invoice.amount_due.to_d + 0.001
      return render(json: { error: 'Amount exceeds invoice balance due' }, status: :unprocessable_entity)
    end

    receipt = service.record!(entry, invoice: @invoice)
    render json: { message: 'Payment recorded', receipt_number: receipt.receipt_number, invoice: @invoice.reload }
  rescue DealPaymentService::Error, ArgumentError => e
    render json: { error: e.message }, status: :unprocessable_entity
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def serialize_invoice(invoice)
    Rails.logger.info "🔍 [serialize_invoice] Starting serialization for invoice #{invoice.id}"
    
    # Include recipient details based on type
    recipient_data = begin
      if invoice.recipient_type == 'Manufacturer' && invoice.recipient_id.present?
        Rails.logger.info "🔍 [serialize_invoice] Loading manufacturer #{invoice.recipient_id}"
        manufacturer = Manufacturer.find_by(id: invoice.recipient_id)
        manufacturer ? {
          id: manufacturer.id,
          name: manufacturer.name,
          type: 'Manufacturer'
        } : nil
      elsif invoice.recipient_type == 'Contact' && invoice.contact_id.present?
        Rails.logger.info "🔍 [serialize_invoice] Loading contact via recipient_type #{invoice.contact_id}"
        contact = Contact.find_by(id: invoice.contact_id)
        contact ? {
          id: contact.id,
          first_name: contact.first_name,
          last_name: contact.last_name,
          email: contact.email,
          phone: contact.phone,
          type: 'Contact'
        } : nil
      elsif invoice.contact_id.present?
        Rails.logger.info "🔍 [serialize_invoice] Loading contact (standard invoice) #{invoice.contact_id}"
        contact = Contact.find_by(id: invoice.contact_id)
        contact ? {
          id: contact.id,
          first_name: contact.first_name,
          last_name: contact.last_name,
          email: contact.email,
          phone: contact.phone,
          type: 'Contact'
        } : nil
      else
        Rails.logger.info "🔍 [serialize_invoice] No recipient or contact found"
        nil
      end
    rescue => e
      Rails.logger.error "❌ [serialize_invoice] Error loading recipient: #{e.message}"
      nil
    end
    
    Rails.logger.info "🔍 [serialize_invoice] Recipient data: #{recipient_data.inspect}"
    
    result = {
      id: invoice.id,
      invoice_number: invoice.invoice_number,
      invoice_date: invoice.invoice_date,
      due_date: invoice.due_date,
      paid_at: invoice.paid_at,
      sent_at: invoice.sent_at,
      viewed_at: invoice.viewed_at,
      status: invoice.status,
      billing_category: invoice.billing_category,
      payment_token: invoice.payment_token,
      subtotal: invoice.subtotal,
      tax_rate: invoice.tax_rate,
      tax_amount: invoice.tax_amount,
      # A stand-alone home sale's tax by the state's rules (state and county lines), and its Deliver to (E119).
      tax_detail: invoice.tax_detail,
      tax_county: invoice.tax_county,
      deliver_to: invoice.deal_id.nil? ? Tax::DeliverTo.for(invoice) : nil,
      total: invoice.total,
      amount_due: invoice.amount_due,
      amount_paid: invoice.amount_paid,
      # Why the invoice isn't in the ledger, when auto-posting failed.
      gl_post_error: invoice.gl_post_error,
      gl_post_failed_at: invoice.gl_post_failed_at,
      notes: invoice.notes,
      terms: invoice.terms,
      footer_text: invoice.footer_text,
      source_type: invoice.source_type,
      source_id: invoice.source_id,
      recipient_type: invoice.recipient_type,
      recipient_id: invoice.recipient_id,
      recipient: recipient_data,
      contact: recipient_data&.dig(:type) == 'Contact' ? recipient_data : nil,
      contact_id: invoice.contact_id,
      location_id: invoice.location_id,
      sales_rep_id: invoice.sales_rep_id,  # CRITICAL: Include sales_rep_id so it persists on edit
      deal_id: invoice.deal_id,
      deal: invoice.deal_id.present? ? serialize_deal_reference(invoice) : nil,
      # The invoice approval made for its deal: payments on it post to the
      # books and fill its draws (Record Payment asks for the bank account).
      is_deal_invoice: deal_for_invoice(invoice).present?,
      # Made when the deal closed: edit the deal, not this; no payments until approval.
      awaiting_deal_approval: invoice.awaiting_deal_approval?,
      quote_id: invoice.quote_id,
      draw_schedule: invoice.draw_schedule,
      invoice_items: begin
        (invoice.invoice_items || []).map { |item| serialize_invoice_item(item) }
      rescue => e
        Rails.logger.error "❌ [serialize_invoice] Error serializing items: #{e.message}"
        []
      end,
      payments: begin
        invoice.payments.to_a.map { |payment| serialize_payment(payment) }
      rescue => e
        Rails.logger.error "❌ [serialize_invoice] Error serializing payments: #{e.message}"
        []
      end,
      payments_enabled: invoice.company.external_payments_id.present?,
      created_at: invoice.created_at,
      updated_at: invoice.updated_at
    }
    
    Rails.logger.info "✅ [serialize_invoice] Completed serialization for invoice #{invoice.id}"
    result
  rescue => e
    Rails.logger.error "❌ [serialize_invoice] Fatal error: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")
    raise
  end
  
  def awaiting_approval_message(invoice)
    deal = invoice.deal
    label = deal ? (deal.deal_number.presence || deal.name.presence || "##{deal.id}") : 'its deal'
    "This invoice is made from deal #{label} and follows it until accounting approves the deal. Make the change on the deal."
  end

  def serialize_deal_reference(invoice)
    deal = invoice.deal
    return nil unless deal
    {
      id: deal.id,
      deal_number: deal.deal_number,
      name: deal.name,
      stage: deal.stage,
      value: deal.value,
      customer_name: deal.customer_name,
      contact_id: deal.contact_id,
      vehicle_id: deal.vehicle_id
    }
  rescue => e
    Rails.logger.error "[serialize_deal_reference] Error: #{e.message}"
    nil
  end

  def serialize_invoice_item(item)
    {
      id: item.id,
      item_type: item.item_type,
      description: item.description,
      quantity: item.quantity,
      rate: item.rate,
      amount: item.amount,
      position: item.position,
      itemable_type: item.itemable_type,
      itemable_id: item.itemable_id,
      commission_type: item.commission_type,
      category: item.category,
      cost: item.cost,
      taxable: item.taxable,
      tax_rate: item.tax_rate,
      tax_amount: item.tax_amount,
      notes: item.notes&.gsub(/\s*\[category:\w+\]/, '')&.strip
    }
  end
  
  def serialize_payment(payment)
    {
      id: payment.id,
      amount: payment.amount,
      payment_method: payment.payment_method,
      status: payment.status,
      payment_date: payment.payment_date,
      created_at: payment.created_at
    }
  end
  
  def serialize_invoice_list_item(invoice)
    # Lightweight serialization for list view
    recipient_data = if invoice.recipient_type == 'Manufacturer' && invoice.recipient_id.present?
      manufacturer = Manufacturer.find_by(id: invoice.recipient_id)
      manufacturer ? {
        id: manufacturer.id,
        name: manufacturer.name,
        type: 'Manufacturer'
      } : nil
    elsif invoice.contact.present?
      {
        id: invoice.contact.id,
        first_name: invoice.contact.first_name,
        last_name: invoice.contact.last_name,
        full_name: "#{invoice.contact.first_name} #{invoice.contact.last_name}",
        email: invoice.contact.email,
        type: 'Contact'
      }
    else
      nil
    end
    
    {
      id: invoice.id,
      invoice_number: invoice.invoice_number,
      invoice_date: invoice.invoice_date,
      due_date: invoice.due_date,
      paid_at: invoice.paid_at,
      status: invoice.status,
      billing_category: invoice.billing_category,
      total: invoice.total,
      amount_due: invoice.amount_due,
      amount_paid: invoice.amount_paid,
      recipient_type: invoice.recipient_type,
      recipient: recipient_data,
      contact: recipient_data&.dig(:type) == 'Contact' ? recipient_data : nil,
      draw_schedule: invoice.draw_schedule,
      deal_id: invoice.deal_id,
      deal: invoice.deal_id.present? ? serialize_deal_reference(invoice) : nil,
      awaiting_deal_approval: invoice.awaiting_deal_approval?,
      created_at: invoice.created_at,
      updated_at: invoice.updated_at
    }
  end

  # Resolve branding for invoice: logo, address, colors based on company setting
  def resolve_invoice_branding(invoice)
    company = invoice.company
    location = invoice.location
    loan_settings = company.loan_settings || {}
    source_pref = loan_settings['invoice_branding_source'] || 'location'
    
    # Resolve branding settings (location → company fallback)
    branding = {}
    if source_pref == 'location' && location.present?
      loc_branding = begin
        Setting.get('Location', location.id, 'branding')
      rescue
        nil
      end
      branding = loc_branding if loc_branding.is_a?(Hash) && loc_branding.any?
    end
    
    # Fallback to company branding
    if branding.blank?
      branding = begin
        Setting.get('Company', company.id, 'branding')
      rescue
        nil
      end
      branding = {} unless branding.is_a?(Hash)
    end
    
    # Resolve logo URL - convert relative paths to absolute
    raw_logo = branding['logo'].presence
    if raw_logo.present? && !raw_logo.start_with?('http://', 'https://')
      api_base = ENV['RAILS_API_URL'] || ENV['API_URL'] || 'https://localhost:3001'
      logo_url = "#{api_base}#{raw_logo}"
    else
      logo_url = raw_logo
    end
    
    # Resolve address based on preference
    if source_pref == 'company'
      # Use company's own contact info (new fields), fallback to location
      address = {
        name: company.name,
        phone: company.phone.presence || location&.phone,
        email: company.email.presence || location&.email,
        line1: company.address_line1.presence || location&.address_line1,
        city: company.city.presence || location&.city,
        state: company.state.presence || location&.state,
        zip: company.zip_code.presence || location&.zip_code
      }
    else
      # Use location info, fallback to company
      address = {
        name: location&.name || company.name,
        phone: location&.phone.presence || company.phone,
        email: location&.email.presence || company.email,
        line1: location&.address_line1.presence || company.address_line1,
        city: location&.city.presence || company.city,
        state: location&.state.presence || company.state,
        zip: location&.zip_code.presence || company.zip_code
      }
    end
    
    # Resolve accent color (strip # for Prawn)
    primary_color = (branding['primaryColor'] || branding['primary_color'] || '#2563EB').to_s.delete('#')
    
    { logo_url: logo_url, address: address, accent: primary_color, company_name: company.name }
  end

  # Load image data - tries local disk first (for /uploads/ paths), then HTTP
  def load_image_data(url)
    # Check if it's a local upload path - read from disk directly
    # This avoids HTTP self-request which can deadlock in dev
    if url.present? && url.include?('/uploads/')
      relative_path = url.sub(%r{^https?://[^/]+}, '') # Strip host if present
      upload_base = ENV['UPLOAD_PATH'] || Rails.root.join('public', 'uploads')
      # relative_path is like /uploads/19/logos/company/uuid.png
      local_path = File.join(upload_base.to_s.sub(/\/uploads$/, ''), relative_path.sub(/^\//, ''))
      
      # Also try just the uploads subdirectory
      alt_path = File.join(upload_base.to_s, relative_path.sub(%r{^/uploads/}, ''))
      
      if File.exist?(local_path)
        Rails.logger.info "[Invoice PDF] Loading logo from disk: #{local_path}"
        return File.binread(local_path)
      elsif File.exist?(alt_path)
        Rails.logger.info "[Invoice PDF] Loading logo from disk (alt): #{alt_path}"
        return File.binread(alt_path)
      else
        Rails.logger.warn "[Invoice PDF] Local file not found: #{local_path} or #{alt_path}"
      end
    end
    
    # Fall back to HTTP download (for S3 URLs, external URLs)
    return nil unless url.present? && url.start_with?('http://', 'https://')
    download_image_http(url)
  end

  # Download image via HTTP with redirect following (for S3 signed URLs)
  def download_image_http(url, max_redirects: 3)
    uri = URI.parse(url)
    redirects = 0
    
    loop do
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == 'https')
      http.verify_mode = OpenSSL::SSL::VERIFY_NONE if !Rails.env.production?
      http.open_timeout = 5
      http.read_timeout = 10
      
      request = Net::HTTP::Get.new(uri.request_uri)
      response = http.request(request)
      
      case response
      when Net::HTTPSuccess
        return response.body
      when Net::HTTPRedirection
        redirects += 1
        raise "Too many redirects" if redirects > max_redirects
        uri = URI.parse(response['location'])
      else
        raise "HTTP #{response.code}: #{response.message}"
      end
    end
  end

  def generate_invoice_pdf(invoice)
    require 'prawn'
    require 'prawn/table'
    
    h = ActionController::Base.helpers
    company = invoice.company
    contact = invoice.contact
    brand = resolve_invoice_branding(invoice)
    accent = brand[:accent]
    addr = brand[:address]
    
    Prawn::Document.new(page_size: 'LETTER', margin: [50, 50, 60, 50]) do |pdf|
      
      # ── HEADER: Logo (left) + Address (right) ──
      header_top = pdf.cursor
      
      # Try to load logo
      logo_loaded = false
      if brand[:logo_url].present?
        begin
          logo_data = load_image_data(brand[:logo_url])
          if logo_data.present?
            pdf.image StringIO.new(logo_data), fit: [150, 60], position: :left
            logo_loaded = true
          end
        rescue => e
          Rails.logger.warn "[Invoice PDF] Failed to load logo from #{brand[:logo_url]}: #{e.message}"
        end
      end
      
      unless logo_loaded
        pdf.text brand[:company_name], size: 18, style: :bold
      end
      
      logo_bottom = pdf.cursor
      
      # Address block (right-aligned)
      pdf.bounding_box([pdf.bounds.right - 200, header_top], width: 200) do
        pdf.text addr[:name], size: 11, style: :bold, align: :right
        pdf.text addr[:phone], size: 9, align: :right if addr[:phone].present?
        pdf.text addr[:line1], size: 9, align: :right if addr[:line1].present?
        city_state = [addr[:city], addr[:state], addr[:zip]].compact.join(', ')
        pdf.text city_state, size: 9, align: :right if city_state.present?
        pdf.text addr[:email], size: 9, align: :right if addr[:email].present?
      end
      
      pdf.move_cursor_to [logo_bottom, pdf.cursor].min - 5
      
      # Accent line
      pdf.stroke_color accent
      pdf.line_width = 1.5
      pdf.stroke_horizontal_rule
      pdf.stroke_color '000000'
      pdf.move_down 20
      
      # ── METADATA GRID: Billed To | Date | Invoice # | Amount Due ──
      meta_top = pdf.cursor
      col_w = (pdf.bounds.width / 4.0).floor
      
      # Billed To
      pdf.bounding_box([0, meta_top], width: col_w * 1.3) do
        pdf.text 'Billed To', size: 8, color: accent
        if contact
          pdf.text "#{contact.first_name} #{contact.last_name}", size: 10, style: :bold
          pdf.text contact.street, size: 9 if contact.street.present?
          city_line = [contact.city, contact.state, contact.zip].compact.join(', ')
          pdf.text city_line, size: 9 if city_line.present?
        elsif invoice.recipient_type == 'Manufacturer'
          manufacturer = Manufacturer.find_by(id: invoice.recipient_id)
          pdf.text manufacturer&.name || 'Manufacturer', size: 10, style: :bold
        end
      end
      
      # Date of Issue
      pdf.bounding_box([col_w * 1.3, meta_top], width: col_w * 0.7) do
        pdf.text 'Date of Issue', size: 8, color: accent
        pdf.text invoice.invoice_date.strftime('%m/%d/%Y'), size: 10
        pdf.move_down 6
        pdf.text 'Due Date', size: 8, color: accent
        pdf.text(invoice.due_date&.strftime('%m/%d/%Y') || 'N/A', size: 10)
      end
      
      # Invoice Number
      pdf.bounding_box([col_w * 2, meta_top], width: col_w * 0.8) do
        pdf.text 'Invoice Number', size: 8, color: accent
        pdf.text invoice.invoice_number, size: 10
      end
      
      # Amount Due
      pdf.bounding_box([col_w * 2.8, meta_top], width: col_w * 1.2) do
        pdf.text 'Amount Due (USD)', size: 8, color: accent
        pdf.text h.number_to_currency(invoice.amount_due), size: 20, style: :bold
      end
      
      pdf.move_cursor_to meta_top - 60
      pdf.move_down 15
      
      # ── LINE ITEMS TABLE ──
      has_per_item_tax = invoice.invoice_items.any?(&:taxable?)
      
      items_data = []
      items_data << ['Description', 'Rate', 'Qty', 'Line Total']
      
      invoice.invoice_items.order(:position, :id).each do |item|
        # Build description with optional notes and tax indicator
        desc_parts = []
        desc_parts << item.description
        # Strip internal metadata tags like [category:product] from notes before PDF display
        cleaned_notes = item.notes.present? ? item.notes.gsub(/\s*\[category:\w+\]/, '').strip : nil
        desc_parts << cleaned_notes if cleaned_notes.present?
        desc_text = desc_parts.join("\n")
        
        rate_text = h.number_to_currency(item.rate)
        rate_text += "\n+Sales Tax" if item.taxable?
        
        items_data << [
          desc_text,
          rate_text,
          item.quantity.to_i == item.quantity ? item.quantity.to_i.to_s : item.quantity.to_s,
          h.number_to_currency(item.amount)
        ]
      end
      
      desc_col_w = pdf.bounds.width - 250
      
      pdf.table(items_data, header: true, width: pdf.bounds.width,
                column_widths: { 0 => desc_col_w, 1 => 90, 2 => 50, 3 => 110 },
                cell_style: { padding: [8, 6], size: 9, border_width: 0, border_color: 'DDDDDD' }) do |t|
        # Header row
        t.row(0).font_style = :bold
        t.row(0).size = 9
        t.row(0).text_color = accent
        t.row(0).border_bottom_width = 1
        t.row(0).border_bottom_color = accent
        
        # Data rows - bottom border only
        (1..t.row_length - 1).each do |i|
          t.row(i).border_bottom_width = 0.5
          t.row(i).border_bottom_color = 'EEEEEE'
        end
        
        # Right-align numeric columns
        t.columns(1..3).align = :right
      end
      
      pdf.move_down 15
      
      # ── TOTALS ──
      totals_x = pdf.bounds.right - 240
      
      pdf.bounding_box([totals_x, pdf.cursor], width: 240) do
        totals = []
        totals << ['Subtotal', h.number_to_currency(invoice.subtotal)]
        
        detail = invoice.tax_detail.is_a?(Hash) ? invoice.tax_detail : nil
        if detail && detail['slots'].is_a?(Hash)
          # A home sale by the state's rules (E119): the state and county lines.
          slots = detail['slots']
          rates = detail['rates'].is_a?(Hash) ? detail['rates'] : {}
          state_pct = rates['state'].to_f + rates['city'].to_f
          totals << ["#{detail['state']} sales tax (#{state_pct.round(3)}%)", h.number_to_currency(slots['state'].to_f + slots['city'].to_f)]
          county = detail['county'].is_a?(Hash) ? detail['county'] : nil
          if county && county['name'].present? && slots['county'].to_f.positive?
            cap = county['cap'] ? " of the first #{h.number_to_currency(county['cap'])}" : ''
            totals << ["#{county['name']} county tax (#{county['rate']}%#{cap})", h.number_to_currency(slots['county'])]
          end
        elsif has_per_item_tax
          taxable_sub = invoice.invoice_items.select(&:taxable?).sum(&:amount)
          totals << ["Sales Tax (#{invoice.tax_rate}%)", h.number_to_currency(invoice.tax_amount)]
          totals << ['#Sales Tax', h.number_to_currency(taxable_sub)] if taxable_sub != invoice.subtotal
        else
          totals << ["Tax (#{invoice.tax_rate}%)", h.number_to_currency(invoice.tax_amount)]
        end
        
        pdf.table(totals, cell_style: { borders: [], padding: [4, 6], size: 9 },
                  column_widths: [140, 100]) do |t|
          t.columns(0).align = :right
          t.columns(1).align = :right
        end
        
        # Total line (with top border)
        pdf.table(
          [['Total', h.number_to_currency(invoice.total)]],
          cell_style: { borders: [:top], border_color: accent, padding: [6, 6], size: 11 },
          column_widths: [140, 100]
        ) do |t|
          t.columns(0).align = :right
          t.columns(0).font_style = :bold
          t.columns(1).align = :right
          t.columns(1).font_style = :bold
        end
        
        # Amount Paid + Amount Due (if applicable)
        if invoice.amount_paid.to_f > 0
          paid_due = [
            ['Amount Paid', h.number_to_currency(invoice.amount_paid)],
          ]
          pdf.table(paid_due, cell_style: { borders: [], padding: [4, 6], size: 9 },
                    column_widths: [140, 100]) do |t|
            t.columns(0..1).align = :right
          end
          
          # Amount Due with accent
          pdf.table(
            [['Amount Due (USD)', h.number_to_currency(invoice.amount_due)]],
            cell_style: { borders: [:top], border_color: accent, padding: [6, 6], size: 12 },
            column_widths: [140, 100]
          ) do |t|
            t.columns(0).align = :right
            t.columns(0).text_color = accent
            t.columns(0).font_style = :bold
            t.columns(1).align = :right
            t.columns(1).font_style = :bold
          end
        end
      end
      
      # ── DRAW SCHEDULE (if included on invoice) ──
      if invoice.draw_schedule.present? && invoice.draw_schedule['draws'].present? && invoice.draw_schedule['include_on_invoice'] != false
        pdf.move_down 25
        pdf.text 'Payment Draw Schedule', size: 11, style: :bold
        pdf.move_down 5
        
        schedule = invoice.draw_schedule
        sorted_draws = schedule['draws'].sort_by { |d| d['position'] || 0 }
        inline_addon_mode = schedule['addon_mode'] || 'included'
        inline_tax_timing = schedule['tax_timing'] || 'per_draw'
        inline_tax_rate = invoice.tax_rate.to_f

        if inline_addon_mode == 'additional'
          # ── ADDITIONAL MODE: Rich layout matching standalone draw schedule PDF ──
          inv_items = invoice.invoice_items.order(:position, :id)
          home_items_check = inv_items.select { |it| it.category == 'home' }
          home_is_taxable = home_items_check.any? { |it| it.taxable? }

          inline_draw_calcs = sorted_draws.each_with_index.map do |draw, i|
            subs = (draw['sub_items'] || []).select { |si| si['from_line_item'] }
            items_total = subs.sum { |si| si['amount'].to_f }
            taxable_total = subs.sum do |si|
              matching = inv_items.find { |it| it.description == si['description'] && it.category != 'home' }
              (matching&.taxable? ? si['amount'].to_f : 0)
            end
            home_tax_portion = home_is_taxable ? draw['amount'].to_f : 0
            draw_tax = inline_tax_rate > 0 ? ((taxable_total + home_tax_portion) * inline_tax_rate / 100.0) : 0
            subtotal = draw['amount'].to_f + items_total
            { draw: draw, subs: subs, items_total: items_total, draw_tax: draw_tax, subtotal: subtotal }
          end

          inline_total_tax_all = inline_draw_calcs.sum { |dc| dc[:draw_tax] }
          inline_is_final_tax = inline_tax_timing == 'final_draw'

          all_sub_descs = sorted_draws.flat_map { |d| (d['sub_items'] || []).map { |si| si['description'] } }
          inline_unassigned = inv_items.select { |it| it.category != 'home' && !all_sub_descs.include?(it.description) }

          inline_grand_draw = 0
          inline_grand_tax = 0

          inline_draw_calcs.each_with_index do |dc, idx|
            is_last = idx == inline_draw_calcs.length - 1
            this_tax = inline_is_final_tax ? (is_last ? inline_total_tax_all : 0) : dc[:draw_tax]
            draw_grand = dc[:subtotal] + this_tax
            inline_grand_draw += dc[:subtotal]
            inline_grand_tax += this_tax

            pdf.text_box dc[:draw]['description'], at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 10, style: :bold
            pdf.text_box h.number_to_currency(draw_grand), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 10, style: :bold, align: :right
            pdf.move_down 14

            pdf.indent(15) do
              pdf.text_box "#{dc[:draw]['percentage']}% of Home Price", at: [0, pdf.cursor], width: pdf.bounds.width - 135, size: 8, color: '666666'
              pdf.text_box h.number_to_currency(dc[:draw]['amount']), at: [pdf.bounds.width - 135, pdf.cursor], width: 120, size: 8, align: :right
              pdf.move_down 12
            end

            dc[:subs].each do |si|
              matching_item = inv_items.find { |it| it.description == si['description'] && it.category != 'home' }
              label = si['description']
              label += '  +tax' if matching_item&.taxable?
              pdf.indent(25) do
                pdf.text_box "\u2022 #{label}", at: [0, pdf.cursor], width: pdf.bounds.width - 145, size: 8, color: '444444'
                pdf.text_box h.number_to_currency(si['amount']), at: [pdf.bounds.width - 145, pdf.cursor], width: 120, size: 8, align: :right
                pdf.move_down 12
              end
            end

            if this_tax > 0
              tax_label = inline_is_final_tax && is_last ? "Taxes (all draws) (#{inline_tax_rate}%)" : "Taxes (#{inline_tax_rate}%)"
              pdf.indent(25) do
                pdf.text_box tax_label, at: [0, pdf.cursor], width: pdf.bounds.width - 145, size: 8, color: accent
                pdf.text_box h.number_to_currency(this_tax), at: [pdf.bounds.width - 145, pdf.cursor], width: 120, size: 8, align: :right, color: accent
                pdf.move_down 12
              end
            end

            if dc[:subs].any? || this_tax > 0
              pdf.indent(15) do
                pdf.stroke_color 'CCCCCC'
                pdf.dash(2)
                pdf.stroke_horizontal_line 0, pdf.bounds.width - 15
                pdf.undash
                pdf.stroke_color '000000'
                pdf.move_down 3
                pdf.text_box 'Total this draw', at: [0, pdf.cursor], width: pdf.bounds.width - 135, size: 8, style: :bold
                pdf.text_box h.number_to_currency(draw_grand), at: [pdf.bounds.width - 135, pdf.cursor], width: 120, size: 8, style: :bold, align: :right
                pdf.move_down 14
              end
            end
          end

          if inline_unassigned.any?
            pdf.move_down 4
            pdf.stroke_color 'CCCCCC'
            pdf.dash(2)
            pdf.stroke_horizontal_rule
            pdf.undash
            pdf.stroke_color '000000'
            pdf.move_down 4
            pdf.text 'UNASSIGNED LINE ITEMS', size: 7, color: '999999', style: :bold
            pdf.move_down 3
            inline_unassigned.each do |item|
              pdf.indent(10) do
                pdf.text_box "\u2022 #{item.description}", at: [0, pdf.cursor], width: pdf.bounds.width - 130, size: 8, color: '999999'
                pdf.text_box h.number_to_currency(item.amount), at: [pdf.bounds.width - 130, pdf.cursor], width: 120, size: 8, align: :right, color: '999999'
                pdf.move_down 11
              end
            end
          end

          home_total = sorted_draws.sum { |d| d['amount'].to_f }
          line_items_in_draws = inline_draw_calcs.sum { |dc| dc[:items_total] }

          pdf.move_down 4
          pdf.stroke_color '333333'
          pdf.line_width = 1
          pdf.stroke_horizontal_rule
          pdf.line_width = 0.5
          pdf.stroke_color '000000'
          pdf.move_down 6

          pdf.text_box 'Home Price Draws', at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 8, color: '666666'
          pdf.text_box h.number_to_currency(home_total), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 8, align: :right
          pdf.move_down 12

          if line_items_in_draws > 0
            pdf.text_box 'Line Items in Draws', at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 8, color: '666666'
            pdf.text_box h.number_to_currency(line_items_in_draws), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 8, align: :right
            pdf.move_down 12
          end

          if inline_grand_tax > 0
            pdf.text_box 'Total Taxes', at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 8, color: accent
            pdf.text_box h.number_to_currency(inline_grand_tax), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 8, align: :right, color: accent
            pdf.move_down 12
          end

          pdf.stroke_color 'CCCCCC'
          pdf.stroke_horizontal_rule
          pdf.stroke_color '000000'
          pdf.move_down 4
          pdf.text_box 'Grand Total', at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 10, style: :bold
          pdf.text_box h.number_to_currency(inline_grand_draw + inline_grand_tax), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 10, style: :bold, align: :right
          pdf.move_down 14

        else
          # ── INCLUDED MODE: Original compact table ──
          draw_data = []
          sorted_draws.each do |draw|
            draw_data << ["#{draw['percentage']}%", draw['description'], h.number_to_currency(draw['amount'])]
            (draw['sub_items'] || []).sort_by { |si| si['position'] || 0 }.each do |si|
              amt = (si['amount'] || 0).to_f
              next if amt <= 0
              draw_data << ['', "      \u2022 #{si['description']} \u2014 #{h.number_to_currency(amt)}", '']
            end
          end

          pdf.table(draw_data, cell_style: { borders: [], padding: [4, 6], size: 9 },
                    column_widths: [50, pdf.bounds.width - 160, 110]) do |t|
            t.columns(0).font_style = :bold
            t.columns(2).align = :right
            draw_data.each_with_index do |row, i|
              if row[0].to_s.empty? && row[1].to_s.include?('•')
                t.row(i).text_color = '666666'
                t.row(i).size = 8
              end
            end
          end
        end
      end
      
      # ── NOTES ──
      if invoice.notes.present?
        pdf.move_down 25
        pdf.text 'Notes', size: 10, style: :bold, color: accent
        pdf.move_down 3
        pdf.text invoice.notes, size: 9
      end
      
      # ── TERMS ──
      if invoice.terms.present?
        pdf.move_down 15
        pdf.text 'Terms', size: 10, style: :bold, color: accent
        pdf.move_down 3
        pdf.text invoice.terms, size: 9
      end
      
      # ── FOOTER ──
      if invoice.footer_text.present?
        pdf.move_down 20
        pdf.text invoice.footer_text, size: 8, align: :center, color: '999999'
      end
      
      # Page numbers
      pdf.number_pages 'Page <page> of <total>', at: [pdf.bounds.right - 150, 0], align: :right, size: 8, color: '999999'
    end.render
  end

  def generate_draw_schedule_pdf(invoice)
    require 'prawn'
    require 'prawn/table'

    h = ActionController::Base.helpers
    brand = resolve_invoice_branding(invoice)
    accent = brand[:accent]
    addr = brand[:address]
    contact = invoice.contact
    schedule = invoice.draw_schedule
    draws = (schedule['draws'] || []).sort_by { |d| d['position'] || 0 }

    Prawn::Document.new(page_size: 'LETTER', margin: [50, 50, 60, 50]) do |pdf|

      # ── HEADER ──
      header_top = pdf.cursor
      logo_loaded = false
      if brand[:logo_url].present?
        begin
          logo_data = load_image_data(brand[:logo_url])
          pdf.image StringIO.new(logo_data), fit: [150, 60], position: :left
          logo_loaded = true
        rescue => e
          Rails.logger.warn "[Draw Schedule PDF] Failed to load logo: #{e.message}"
        end
      end
      pdf.text brand[:company_name], size: 18, style: :bold unless logo_loaded
      logo_bottom = pdf.cursor

      pdf.bounding_box([pdf.bounds.right - 200, header_top], width: 200) do
        pdf.text addr[:name], size: 11, style: :bold, align: :right
        pdf.text addr[:phone], size: 9, align: :right if addr[:phone].present?
        pdf.text addr[:line1], size: 9, align: :right if addr[:line1].present?
        city_state = [addr[:city], addr[:state], addr[:zip]].compact.join(', ')
        pdf.text city_state, size: 9, align: :right if city_state.present?
      end

      pdf.move_cursor_to [logo_bottom, pdf.cursor].min - 5
      pdf.stroke_color accent
      pdf.line_width = 1.5
      pdf.stroke_horizontal_rule
      pdf.stroke_color '000000'
      pdf.move_down 25

      # ── TITLE ──
      pdf.text 'Loan Disbursement Schedule', size: 20, style: :bold, color: accent
      pdf.move_down 5
      pdf.text schedule['template_name'] || 'Payment Draw Schedule', size: 11, color: '666666'
      pdf.move_down 20

      # ── REFERENCE INFO ──
      col_w = (pdf.bounds.width / 3.0).floor
      meta_top = pdf.cursor

      pdf.bounding_box([0, meta_top], width: col_w) do
        pdf.text 'Invoice', size: 8, color: accent
        pdf.text invoice.invoice_number, size: 11, style: :bold
        pdf.move_down 8
        pdf.text 'Date', size: 8, color: accent
        pdf.text invoice.invoice_date.strftime('%m/%d/%Y'), size: 10
      end

      pdf.bounding_box([col_w, meta_top], width: col_w) do
        pdf.text 'Buyer', size: 8, color: accent
        if contact
          pdf.text "#{contact.first_name} #{contact.last_name}", size: 11, style: :bold
          pdf.text contact.street, size: 9 if contact.respond_to?(:street) && contact.street.present?
          city_line = [contact.city, contact.state, contact.zip].compact.join(', ')
          pdf.text city_line, size: 9 if city_line.present?
        end
      end

      pdf.bounding_box([col_w * 2, meta_top], width: col_w) do
        pdf.text 'Total Amount', size: 8, color: accent
        pdf.text h.number_to_currency(invoice.total), size: 18, style: :bold
      end

      pdf.move_cursor_to meta_top - 70
      pdf.move_down 20

      # ── DRAW TABLE ──
      addon_mode = schedule['addon_mode'] || 'included'
      tax_timing = schedule['tax_timing'] || 'per_draw'
      invoice_tax_rate = invoice.tax_rate.to_f
      invoice_items = invoice.invoice_items.order(:position, :id)

      if addon_mode == 'additional'
        # ── ADDITIONAL MODE: Rich layout matching frontend preview ──
        home_items = invoice_items.select { |it| it.category == 'home' }
        home_taxable = home_items.any? { |it| it.taxable? }

        # Pre-calculate tax per draw
        draw_calcs = draws.each_with_index.map do |draw, i|
          assigned = invoice_items.select { |it| (it.respond_to?(:draw_index) ? it.draw_index : nil) == i && it.category != 'home' }
          # Also match via sub_items stored in the draw schedule JSON
          if assigned.empty? && draw['sub_items'].present?
            assigned_from_subs = draw['sub_items'].select { |si| si['from_line_item'] }
            items_total = assigned_from_subs.sum { |si| si['amount'].to_f }
            taxable_items_total = 0 # sub_items don't carry taxable flag; use invoice items if available
            sub_item_names = assigned_from_subs.map { |si| { 'description' => si['description'], 'amount' => si['amount'].to_f, 'taxable' => false } }
          else
            items_total = assigned.sum { |it| it.amount.to_f }
            taxable_items_total = assigned.select { |it| it.taxable? }.sum { |it| it.amount.to_f }
            sub_item_names = assigned.map { |it| { 'description' => it.description, 'amount' => it.amount.to_f, 'taxable' => it.taxable? } }
          end
          home_tax_portion = home_taxable ? draw['amount'].to_f : 0
          draw_tax = invoice_tax_rate > 0 ? ((taxable_items_total + home_tax_portion) * invoice_tax_rate / 100.0) : 0
          { draw: draw, index: i, items: sub_item_names, items_total: items_total, draw_tax: draw_tax,
            subtotal: draw['amount'].to_f + items_total }
        end

        total_tax_all = draw_calcs.sum { |dc| dc[:draw_tax] }
        is_final_draw_tax = tax_timing == 'final_draw'

        # Unassigned items (not assigned to any draw, not home, not excluded)
        assigned_descs = draw_calcs.flat_map { |dc| dc[:items].map { |it| it['description'] } }
        unassigned = invoice_items.select { |it| it.category != 'home' && !assigned_descs.include?(it.description) }
        # Filter out items that are in sub_items of any draw
        all_sub_descs = draws.flat_map { |d| (d['sub_items'] || []).map { |si| si['description'] } }
        unassigned = unassigned.reject { |it| all_sub_descs.include?(it.description) }

        # Build the PDF table
        draws_table = []
        grand_draw_total = 0
        grand_tax_total = 0

        draw_calcs.each_with_index do |dc, idx|
          is_last = idx == draw_calcs.length - 1
          this_tax = is_final_draw_tax ? (is_last ? total_tax_all : 0) : dc[:draw_tax]
          draw_grand = dc[:subtotal] + this_tax
          grand_draw_total += dc[:subtotal]
          grand_tax_total += this_tax

          # Draw header row
          draws_table << { type: :draw_header, text: dc[:draw][:description] || dc[:draw]['description'], amount: draw_grand }
          # Home price percentage line
          draws_table << { type: :detail, text: "#{dc[:draw]['percentage']}% of Home Price", amount: dc[:draw]['amount'].to_f }
          # Assigned line items
          dc[:items].each do |item|
            label = item['description']
            label += '  +tax' if item['taxable']
            draws_table << { type: :sub_item, text: label, amount: item['amount'] }
          end
          # Tax line
          if this_tax > 0
            tax_label = is_final_draw_tax && is_last ? "Taxes (all draws) (#{invoice_tax_rate}%)" : "Taxes (#{invoice_tax_rate}%)"
            draws_table << { type: :tax, text: tax_label, amount: this_tax }
          end
          # Draw total (only if there are items or tax)
          if dc[:items].any? || this_tax > 0
            draws_table << { type: :draw_total, text: 'Total this draw', amount: draw_grand }
          end
        end

        # Unassigned items
        if unassigned.any?
          draws_table << { type: :section_header, text: 'UNASSIGNED LINE ITEMS' }
          unassigned.each do |item|
            draws_table << { type: :unassigned, text: item.description, amount: item.amount.to_f }
          end
        end

        # Grand totals
        home_total = draws.sum { |d| d['amount'].to_f }
        line_items_total = draw_calcs.sum { |dc| dc[:items_total] }

        draws_table << { type: :grand_sep }
        draws_table << { type: :grand_line, text: 'Home Price Draws', amount: home_total }
        draws_table << { type: :grand_line, text: 'Line Items in Draws', amount: line_items_total } if line_items_total > 0
        draws_table << { type: :grand_line_blue, text: 'Total Taxes', amount: grand_tax_total } if grand_tax_total > 0
        draws_table << { type: :grand_total, text: 'Grand Total', amount: grand_draw_total + grand_tax_total }

        # Render
        pdf.move_down 5
        draws_table.each do |row|
          case row[:type]
          when :draw_header
            pdf.move_down 8 unless pdf.cursor == pdf.bounds.top
            pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 11, style: :bold
            pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 11, style: :bold, align: :right
            pdf.move_down 16
          when :detail
            pdf.indent(20) do
              pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 140, size: 9, color: '666666'
              pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 140, pdf.cursor], width: 120, size: 9, align: :right
              pdf.move_down 13
            end
          when :sub_item
            pdf.indent(30) do
              pdf.text_box "\u2022 #{row[:text]}", at: [0, pdf.cursor], width: pdf.bounds.width - 150, size: 9, color: '444444'
              pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 150, pdf.cursor], width: 120, size: 9, align: :right
              pdf.move_down 13
            end
          when :tax
            pdf.indent(30) do
              pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 150, size: 9, color: accent
              pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 150, pdf.cursor], width: 120, size: 9, align: :right, color: accent
              pdf.move_down 13
            end
          when :draw_total
            pdf.indent(20) do
              pdf.stroke_color 'CCCCCC'
              pdf.dash(2)
              pdf.stroke_horizontal_line 0, pdf.bounds.width - 20
              pdf.undash
              pdf.stroke_color '000000'
              pdf.move_down 4
              pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 140, size: 9, style: :bold
              pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 140, pdf.cursor], width: 120, size: 9, style: :bold, align: :right
              pdf.move_down 14
            end
          when :section_header
            pdf.move_down 8
            pdf.stroke_color 'CCCCCC'
            pdf.dash(2)
            pdf.stroke_horizontal_rule
            pdf.undash
            pdf.stroke_color '000000'
            pdf.move_down 6
            pdf.text row[:text], size: 8, color: '999999', style: :bold
            pdf.move_down 4
          when :unassigned
            pdf.indent(10) do
              pdf.text_box "\u2022 #{row[:text]}", at: [0, pdf.cursor], width: pdf.bounds.width - 130, size: 9, color: '999999'
              pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 130, pdf.cursor], width: 120, size: 9, align: :right, color: '999999'
              pdf.move_down 13
            end
          when :grand_sep
            pdf.move_down 6
            pdf.stroke_color '333333'
            pdf.line_width = 1.5
            pdf.stroke_horizontal_rule
            pdf.line_width = 0.5
            pdf.stroke_color '000000'
            pdf.move_down 8
          when :grand_line
            pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 9, color: '666666'
            pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 9, align: :right
            pdf.move_down 14
          when :grand_line_blue
            pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 9, color: accent
            pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 9, align: :right, color: accent
            pdf.move_down 14
          when :grand_total
            pdf.stroke_color 'CCCCCC'
            pdf.stroke_horizontal_rule
            pdf.stroke_color '000000'
            pdf.move_down 6
            pdf.text_box row[:text], at: [0, pdf.cursor], width: pdf.bounds.width - 120, size: 12, style: :bold
            pdf.text_box h.number_to_currency(row[:amount]), at: [pdf.bounds.width - 120, pdf.cursor], width: 120, size: 12, style: :bold, align: :right
            pdf.move_down 16
          end
        end

      else
        # ── INCLUDED MODE: Original table layout ──
        table_data = [['Draw #', 'Description', '%', 'Amount']]
        sub_item_row_indices = []

        draws.each_with_index do |draw, i|
          table_data << [
            "Draw #{i + 1}",
            draw['description'] || '',
            "#{draw['percentage']}%",
            h.number_to_currency(draw['amount'])
          ]

          (draw['sub_items'] || []).sort_by { |si| si['position'] || 0 }.each do |si|
            amt = (si['amount'] || 0).to_f
            next if amt <= 0
            table_data << [
              '',
              "      \u2022 #{si['description']} \u2014 #{h.number_to_currency(amt)}",
              '',
              ''
            ]
            sub_item_row_indices << (table_data.length - 1)
          end
        end

        total_pct = draws.sum { |d| d['percentage'].to_f }
        total_amt = draws.sum { |d| d['amount'].to_f }
        table_data << ['', 'Total', "#{total_pct.round(1)}%", h.number_to_currency(total_amt)]

        pdf.table(table_data, header: true, width: pdf.bounds.width,
                  column_widths: { 0 => 70, 2 => 55, 3 => 110 },
                  cell_style: { padding: [10, 8], size: 10, border_width: 0.5, border_color: 'DDDDDD' }) do |t|
          t.row(0).font_style = :bold
          t.row(0).text_color = 'FFFFFF'
          t.row(0).background_color = accent
          t.row(0).border_color = accent
          t.row(-1).font_style = :bold
          t.row(-1).border_top_width = 2
          t.row(-1).border_top_color = accent
          t.columns(2..3).align = :right
          sub_item_row_indices.each do |idx|
            t.row(idx).text_color = '666666'
            t.row(idx).size = 9
            t.row(idx).background_color = 'FAFAFA'
          end
        end
      end

      pdf.number_pages 'Page <page> of <total>', at: [pdf.bounds.right - 150, 0], align: :right, size: 8, color: '999999'
    end.render
  end
end

class Invoice < ApplicationRecord
  include ActivityTrackable
  include GlPostTracking
  include Addressable
  include Buyable
  include WebhookNotifiable
  include DeliverToFields
  include Reportable

  def self.reportable_config
    {
      label: "Invoices",
      category: "finance",
      fields: [
        { key: "id",              label: "ID",              type: "number",  filterable: true,  sortable: true  },
        { key: "invoice_number",  label: "Invoice Number",  type: "string",  filterable: true,  sortable: true  },
        { key: "status",          label: "Status",          type: "enum",    filterable: true,  sortable: true  },
        { key: "billing_category",label: "Billing Category",type: "enum",    filterable: true,  sortable: true  },
        { key: "subtotal",        label: "Subtotal",        type: "number",  filterable: true,  sortable: true  },
        { key: "tax_amount",      label: "Tax",             type: "number",  filterable: true,  sortable: true  },
        { key: "total",           label: "Total",           type: "number",  filterable: true,  sortable: true  },
        { key: "amount_paid",     label: "Amount Paid",     type: "number",  filterable: true,  sortable: true  },
        { key: "amount_due",      label: "Amount Due",      type: "number",  filterable: true,  sortable: true  },
        { key: "contact_id",      label: "Contact",         type: "number",  filterable: true,  sortable: true,  resolve_as: :contact },
        { key: "deal_id",         label: "Deal",            type: "number",  filterable: true,  sortable: true,  resolve_as: :deal    },
        { key: "invoice_date",    label: "Invoice Date",    type: "date",    filterable: true,  sortable: true  },
        { key: "due_date",        label: "Due Date",        type: "date",    filterable: true,  sortable: true  },
        { key: "sent_at",         label: "Sent At",         type: "date",    filterable: true,  sortable: true  },
        { key: "paid_at",         label: "Paid At",         type: "date",    filterable: true,  sortable: true  },
        { key: "notes",           label: "Notes",           type: "string",  filterable: false, sortable: false },
        { key: "created_at",      label: "Created At",      type: "date",    filterable: true,  sortable: true  }
      ]
    }
  end

  belongs_to :company
  belongs_to :location, optional: true
  belongs_to :contact, optional: true
  belongs_to :listing, optional: true
  belongs_to :deal, optional: true
  belongs_to :loan, optional: true
  belongs_to :quote, optional: true
  belongs_to :source, polymorphic: true, optional: true
  belongs_to :recipient, polymorphic: true, optional: true
  belongs_to :sales_rep, class_name: 'User', optional: true
  # Set on open invoices carried over by a QuickBooks switch. The switch's
  # opening entry already holds their receivable, so they never post.
  belongs_to :accounting_import, optional: true
  
  has_many :invoice_items, dependent: :destroy
  has_many :payment_applications, as: :applicable, dependent: :destroy
  has_many :payments, through: :payment_applications
  has_many :credit_memo_applications, as: :applicable, dependent: :destroy
  has_many :credit_memos, through: :credit_memo_applications
  has_many :invoice_inventory_usages, dependent: :destroy
  
  accepts_nested_attributes_for :invoice_items, allow_destroy: true
  
  before_validation :generate_invoice_number, on: :create
  before_validation :generate_payment_token, on: :create
  before_validation :generate_public_token, on: :create
  before_validation :set_default_status, on: :create
  before_save :stringify_jsonb_keys
  before_save :calculate_totals
  before_save :note_status_change_for_posting
  after_save  :finalize_line_taxes_if_needed
  after_save  :update_status_based_on_payments
  after_update :mark_inventory_as_used_on_payment, if: -> { saved_change_to_status? && status == 'paid' }
  after_commit :fire_lifecycle_webhooks, if: :saved_change_to_status?
  after_commit :auto_post_to_accounting, on: [:create, :update], if: :should_auto_post_to_accounting?

  def should_auto_post_to_accounting?
    return false if accounting_import_id.present?
    return false unless @status_changed_since_commit || previous_changes.key?('status') || saved_change_to_status?
    %w[finalized sent viewed partial paid overdue].include?(status)
  end

  def auto_post_to_accounting
    @status_changed_since_commit = false
    Accounting::InvoicePostingService.new(self).post!
  rescue => e
    record_gl_post_failure!("#{e.class}: #{e.message}")
  end

  # Remembers that the status changed in this transaction. The after_commit
  # check above used to read previous_changes alone, but
  # update_status_based_on_payments locks the row (with_lock reloads it)
  # after every save, which empties previous_changes before the commit. So
  # since 2026-07-14 marking an invoice sent never posted it; it reached the
  # books only when a payment posted against it.
  def note_status_change_for_posting
    @status_changed_since_commit = true if new_record? || will_save_change_to_status?
  end
  
  validates :invoice_number, presence: true, uniqueness: { scope: :company_id }
  validates :invoice_date, presence: true
  validates :status, inclusion: { in: %w[draft finalized sent viewed partial paid overdue cancelled] }
  # Checked when an invoice is made or its location changes, so a payment or
  # status update never fails on an old invoice saved before locations were
  # required (staging INV-001003 could not take a receipt, 2026-12-09).
  validates :location_id, presence: { message: 'must be assigned. Every invoice needs a location' },
                          if: -> { new_record? || will_save_change_to_location_id? }
  validate :draw_schedule_sub_items_within_parent
  validate :awaiting_deal_approval_stays_draft

  # Sub-items on a draw are dollar amounts that draw down from the parent draw's calculated amount.
  # Sum of sub_items for any single draw must NOT exceed that draw's amount.
  # Section totals (parent draw amounts) remain fixed.
  #
  # EXCEPTION: When addon_mode == 'additional', sub-items are ADDED ON TOP of the
  # home-price draw amount (e.g., Heartland Homes model). No overage check needed.
  def draw_schedule_sub_items_within_parent
    return if draw_schedule.blank?

    # In 'additional' mode, sub-items are extra charges on top of draws — skip validation
    mode = draw_schedule['addon_mode'] || draw_schedule[:addon_mode]
    return if mode == 'additional'

    draws = draw_schedule.is_a?(Hash) ? (draw_schedule['draws'] || draw_schedule[:draws]) : nil
    return if draws.blank?

    draws.each_with_index do |draw, idx|
      sub_items = draw['sub_items'] || draw[:sub_items]
      next if sub_items.blank?

      parent_amount = draw['amount'].to_f
      sub_total = sub_items.sum { |si| (si['amount'] || si[:amount]).to_f }

      if sub_total > parent_amount + 0.001 # tiny float tolerance
        label = draw['description'].presence || "Draw #{idx + 1}"
        errors.add(:draw_schedule, "sub-items for '#{label}' total $#{format('%.2f', sub_total)} which exceeds the draw amount of $#{format('%.2f', parent_amount)}")
      end
    end
  end
  
  scope :for_current_location, -> { 
    Current.location_filtered? ? where(location_id: Current.location_id) : all 
  }
  scope :not_deleted, -> { where(is_deleted: [false, nil]) }
  # A closed deal's sale invoice before accounting approves the deal
  # (DealInvoiceService#create_pending_invoice!). Approval is the only thing
  # that moves it out of draft.
  scope :awaiting_deal_approval, -> { where(status: 'draft', source_type: 'Deal') }
  scope :drafts, -> { where(status: 'draft') }
  scope :sent, -> { where.not(sent_at: nil) }
  scope :unpaid, -> { where.not(status: ['paid', 'cancelled']) }
  # A draft is not owed yet, so it is never overdue.
  scope :overdue, -> { where('due_date < ? AND status NOT IN (?)', Date.today, %w[paid cancelled draft]) }
  scope :customer_invoices, -> { where(billing_category: 'customer') }
  scope :warranty_invoices, -> { where(billing_category: 'warranty') }
  scope :for_service_tickets, -> { where(source_type: 'ServiceTicket') }
  scope :for_warranty_claims, -> { where(source_type: 'WarrantyClaim') }
  
  # Record a manual payment for this invoice. Creates a Payment plus a
  # PaymentApplication tying it back — the application is what
  # update_status_based_on_payments reads to compute amount_paid.
  #
  # bank_account_id is where the money went; without one the payment posts to
  # the location's or company's default bank, and with neither linked to the
  # books it posts nothing. Easy Homesource's 74,548.20 wire (2026-11-18)
  # was entered that way and never reached the ledger.
  def record_payment!(amount, payment_type = 'manual', metadata = {}, bank_account_id: nil, payment_date: nil)
    Payment.transaction do
      payment = company.payments.create!(
        payer_type: 'Contact',
        payer_id: contact_id,
        amount: amount,
        payment_type: 'one_time',
        payment_date: payment_date || Date.current,
        bank_account_id: bank_account_id,
        status: 'completed',
        gateway_name: payment_type,
        location_id: location_id,
        metadata: metadata.merge(recorded_by: Current.user&.id)
      )

      payment.apply_to!(self, amount: amount, created_by: Current.user)
    end

    true
  rescue => e
    Rails.logger.error "[Invoice] Failed to record payment: #{e.message}"
    false
  end
  
  # Status methods
  def draft?
    status == 'draft'
  end
  
  def sent?
    !sent_at.nil?
  end
  
  def paid?
    status == 'paid'
  end
  
  def overdue?
    # A draft is not owed yet. Counting it overdue turned a past-due draft
    # into 'overdue' on its first save, and 'overdue' auto-posts, so a draft
    # nobody had issued was booked to receivables and revenue.
    due_date && due_date < Date.today && !paid? && !%w[cancelled draft].include?(status)
  end
  
  # Alias for API serialization
  def is_overdue
    overdue?
  end
  
  def is_warranty_invoice?
    billing_category == 'warranty'
  end
  
  def is_customer_invoice?
    billing_category == 'customer'
  end
  
  # Payment link
  # Made from a deal and following it until approval: edited on the deal, never
  # here; sendable to the customer, but it takes no payments and posts nothing.
  def awaiting_deal_approval?
    status == 'draft' && source_type == 'Deal'
  end

  def awaiting_deal_approval_stays_draft
    return unless status_changed? && status_was == 'draft' && source_type == 'Deal'
    return if status == 'cancelled'
    return if Deal.where(id: source_id).where.not(gl_posted_at: nil).exists?

    errors.add(:base, "This is the deal's invoice. It stays a draft until accounting approves the deal.")
  end

  def payment_url(base_url = nil)
    # The app's address for this environment (app.dealertide.com, staging.dealertide.com),
    # from the brand kernel. It used to be hardcoded to the old landlordinsight.com hosts.
    base_url ||= Brand.app_url(company: company).to_s.chomp('/')
    
    "#{base_url}/pay/invoice/#{payment_token}"
  end
  
  # Public view link for portal
  def public_url(base_url = nil)
    return nil unless public_token.present?
    
    # The app's address for this environment (app.dealertide.com, staging.dealertide.com),
    # from the brand kernel. It used to be hardcoded to the old landlordinsight.com hosts.
    base_url ||= Brand.app_url(company: company).to_s.chomp('/')
    
    "#{base_url}/invoice/#{public_token}"
  end
  
  # Mark as finalized (real invoice, not yet sent)
  def finalize!
    update(status: 'finalized') if draft? && !awaiting_deal_approval?
  end

  def finalized?
    status == 'finalized'
  end

  # Mark as sent
  def mark_as_sent!
    # A deal's invoice awaiting approval is sent as it is and stays a draft.
    return update(sent_at: Time.current) if awaiting_deal_approval?

    update(status: 'sent', sent_at: Time.current) if draft? || finalized?
  end
  
  # Mark as viewed
  def mark_as_viewed!
    update(viewed_at: Time.current, status: 'viewed') if status == 'sent'
  end
  
  # REMOVED: Old broken record_payment! method - replaced with new version at line 44 that properly sets payable_type/payable_id
  
  # Auto-deduct inventory when invoice is marked as paid
  def mark_inventory_as_used!(user)
    return unless status == 'paid' # Only process paid invoices
    
    Rails.logger.info "🏭 [Invoice] Starting inventory deduction for Invoice ##{id} (#{invoice_number})"
    inventory_items_count = 0
    deducted_items_count = 0
    
    invoice_items.where(itemable_type: ['Part', 'Vehicle', 'LandParcel']).find_each do |item|
      inventory_items_count += 1
      
      if item.itemable.nil?
        Rails.logger.warn "⚠️ [Invoice] Invoice item ##{item.id} has no itemable (deleted?) - skipping"
        next
      end
      
      # Check if already marked as used
      usage = invoice_inventory_usages.find_or_initialize_by(
        company: company,
        invoice_item: item,
        itemable: item.itemable
      )
      
      if usage.marked?
        Rails.logger.info "ℹ️ [Invoice] Invoice item ##{item.id} already marked as used - skipping"
        next
      end
      
      usage.quantity_used = item.quantity || 1
      usage.save!
      
      begin
        usage.mark_as_used!(user)
        deducted_items_count += 1
        Rails.logger.info "✅ [Invoice] Successfully deducted #{item.quantity} of #{item.itemable_type} ##{item.itemable_id}"
      rescue => e
        Rails.logger.error "❌ [Invoice] Failed to deduct item ##{item.id}: #{e.message}"
        # Continue even if one item fails
      end
    end
    
    Rails.logger.info "🏭 [Invoice] Inventory deduction complete: #{deducted_items_count}/#{inventory_items_count} items processed"
  end
  
  # Manual override to mark inventory as used
  def force_mark_inventory_as_used!(user)
    mark_inventory_as_used!(user)
  end

  # Rebuild every line item's tax snapshots against the company's active
  # TaxCodes, then rewrite this invoice's tax_amount / total / amount_due
  # from the fresh snapshots. Public so any caller editing line items
  # outside of an invoice save can force a refresh (the invoice's own
  # after_save calls this too, but only when TaxCodes exist).
  def finalize_line_taxes!
    return if is_deleted? || status == 'cancelled'

    # Reload so items autosaved as part of the parent save are visible.
    invoice_items.reload.each(&:recompute_taxes!)

    new_tax   = invoice_items.reload.sum { |i| i.tax_amount }
    new_tax   = new_tax.round(2)
    new_total = (subtotal || 0) + new_tax
    new_due   = new_total - (amount_paid || 0)
    # update_columns skips callbacks so this doesn't re-enter after_save.
    update_columns(tax_amount: new_tax, total: new_total, amount_due: new_due)
  end

  # Recomputes amount_paid / amount_credited / amount_due / status from the
  # current set of payment applications AND credit memo applications. Called
  # from Invoice's own after_save and from PaymentApplication / Payment /
  # CreditMemoApplication callbacks — public so those callers can invoke it
  # directly (touch does not fire after_save).
  def update_status_based_on_payments
    return if is_deleted? || status == 'cancelled'
    return if new_record?

    # Serialize concurrent payment / credit applications with a row-level
    # lock so two writes can't both compute stale totals and race.
    with_lock do
      total_paid = payment_applications
                   .joins(:payment)
                   .where(payments: { status: 'completed' })
                   .sum('payment_applications.amount')

      total_credited = credit_memo_applications
                       .joins(:credit_memo)
                       .where(credit_memos: { status: %w[issued partial applied], is_deleted: [false, nil] })
                       .sum('credit_memo_applications.amount')

      # Cash receipts applied to this invoice count as paid too. They used to
      # be tracked only by CashReceipt's own balance writer, which ignored
      # credit memos while this one ignored receipts, so whichever ran last
      # decided the invoice's balance.
      total_paid += CashReceiptApplication
                    .joins(:cash_receipt)
                    .where(invoice_id: id)
                    .where(cash_receipts: { status: CashReceipt::STATUS_POSTED, is_deleted: [false, nil] })
                    .sum(:amount_applied)

      reduction = total_paid + total_credited
      calculated_amount_due = total - reduction

      new_status = if awaiting_deal_approval?
        # A deal's invoice awaiting approval takes no payments and is not yet
        # owed on the books, so it is never paid or overdue; approval moves it.
        status
      elsif reduction >= total && total > 0
        'paid'
      elsif reduction > 0 && reduction < total
        'partial'
      elsif overdue?
        'overdue'
      elsif %w[paid partial].include?(status)
        # Everything applied was voided or removed: it's owed again.
        'sent'
      else
        status
      end

      if new_status != status
        # update! triggers callbacks (mark_inventory_as_used_on_payment fires
        # when status transitions to 'paid'). Re-entry into this method from
        # the resulting after_save is safe: status will match on re-read and
        # the else-branch below writes the same values.
        update!(
          status: new_status,
          paid_at: (new_status == 'paid' ? (paid_at || Time.current) : paid_at),
          amount_paid: total_paid,
          amount_credited: total_credited,
          amount_due: new_status == 'paid' ? 0 : calculated_amount_due
        )
      else
        update_columns(
          amount_paid: total_paid,
          amount_credited: total_credited,
          amount_due: calculated_amount_due
        )
      end
    end
  end

  private
  
  # Namespace for the advisory lock — arbitrary constant so different features
  # can't collide on the (int, int) two-arg pg_advisory_xact_lock form.
  INVOICE_NUMBER_LOCK_NAMESPACE = 0x1_2E_00_CE.freeze # 'INVC' ~-ish, just needs to be stable

  def generate_invoice_number
    return if invoice_number.present?
    return unless company_id

    # Serialize invoice number generation per company. Advisory lock is
    # scoped to the current transaction (Rails wraps save! in one) and
    # released automatically on commit/rollback.
    self.class.connection.execute(
      self.class.sanitize_sql_array(['SELECT pg_advisory_xact_lock(?, ?)', INVOICE_NUMBER_LOCK_NAMESPACE, company_id])
    )

    prefix = 'INV'
    last_invoice = company.invoices.order(created_at: :desc).first

    if last_invoice&.invoice_number&.start_with?(prefix)
      last_number = last_invoice.invoice_number.gsub(/\D/, '').to_i
      next_number = last_number + 1
    else
      next_number = 1000
    end

    # Loop is defence-in-depth against numbers inserted via a path that
    # bypasses this generator (e.g. raw SQL import). Under the advisory
    # lock this normally exits on the first iteration.
    loop do
      candidate = "#{prefix}-#{next_number.to_s.rjust(6, '0')}"
      break self.invoice_number = candidate unless company.invoices.exists?(invoice_number: candidate)
      next_number += 1
    end
  end
  
  def generate_payment_token
    self.payment_token ||= SecureRandom.urlsafe_base64(32)
  end
  
  def generate_public_token
    self.public_token ||= SecureRandom.urlsafe_base64(32)
  end
  
  def set_default_status
    self.status ||= 'draft'
  end
  
  # JSONB columns must be stored with string keys — otherwise dig/[] lookups
  # against string keys from JSON API payloads silently return nil.
  def stringify_jsonb_keys
    self.draw_schedule = draw_schedule.deep_stringify_keys if draw_schedule.is_a?(Hash)
  end

  # Only run the TaxCode-aware finalize when the company has actually adopted
  # TaxCodes; otherwise leave calculate_totals' legacy tax_rate output alone
  # so existing invoices keep balancing.
  def finalize_line_taxes_if_needed
    # A home sale taxed by the state's rules keeps no per-line tax codes (E119).
    if tax_detail.present?
      InvoiceItemTax.where(invoice_item_id: invoice_items.ids).delete_all unless posted_to_ledger?
      return
    end
    return unless company&.tax_codes&.active&.exists?
    # Once posted, the snapshots are the record of what was charged. Rebuilding
    # them on every later save (a payment flips the status and re-saves) at
    # current rates let total and amount_due drift from the posted entry.
    return if posted_to_ledger?
    finalize_line_taxes!
  end

  def posted_to_ledger?
    persisted? && company.journal_entries.where(source_entity_type: 'Invoice', source_entity_id: id, is_void: false).exists?
  end

  public

  # A stand-alone invoice (no deal) for a manufactured home is taxed by the
  # taxing state's home sale rules (backlog E119), the county surtax and rate
  # by home type included. A deal's invoice bills the tax the deal posted.
  def home_sale?
    deal_id.nil? && company&.industry.to_s == 'manufactured_housing' &&
      live_items.any? { |i| i.category.to_s == 'home' }
  end

  # Where the buyer takes the home: the lot's state on a pickup, else the
  # homesite, the billing address, the contact's addresses, the location.
  def tax_state
    tax_state_with_source.first
  end

  # The taxing state and which address gave it, for the form to say so. A
  # deal's invoice goes where the deal does (its Deliver to).
  def tax_state_with_source
    to = deal || self
    lot = to.try(:delivery_point) == 'lot' ? ((to.try(:location) || location)&.state.presence || company&.state) : nil
    [[lot, 'lot'], [to.delivery_state, deal ? 'deal' : 'delivery'], [billing_state, 'billing'],
     [contact&.try(:delivery_state), 'ship_to'], [contact&.try(:state), 'contact'], [location&.state, 'location']].each do |value, from|
      code = value.presence && Tax::DealTax.state_code(value)
      return [code, from] if code.present?
    end
    [nil, nil]
  end

  # The county it is taxed in: the one the rep picked, else found from the
  # address the state's rule names.
  def effective_tax_county
    tax_county.presence || county_lookup&.dig(:county)
  end

  def county_lookup
    @county_lookup ||= tax_state && Tax::CountyLookup.new(self).call
  end

  def home_sale_tax
    return nil unless home_sale?

    home = live_items.find { |i| i.category.to_s == 'home' && i.itemable_type == 'Vehicle' }&.itemable
    Tax::DealTax.new(deal: self, selling_price: [home_sale_taxed_base, 0].max, home_sale: true, state: tax_state,
                     county: effective_tax_county.to_s, home_type: Tax::DealTax.home_type_of(home).to_s).call
  end

  private

  def live_items = invoice_items.reject(&:marked_for_destruction?)

  # The home line always, and the lines marked taxable.
  def home_sale_taxed_base
    live_items.select { |i| i.category.to_s == 'home' || (i.taxable? && !i.skip_tax?) }.sum { |i| (i.amount || 0).to_d }
  end

  # Worked out while the invoice is a draft and not in the books; after that
  # the tax it went out with stands. nil: not a home sale by the rules.
  def home_sale_tax_detail
    if deal_id.nil? && (new_record? || status.to_s == 'draft') && !posted_to_ledger?
      @county_lookup = nil # the address or county may just have changed
      result = contact&.try(:tax_exempt?) ? nil : home_sale_tax
      usable = result && result[:state] && !(result[:payer] == 'dealer_collects' && result[:rates].values.all?(&:zero?))
      self.tax_detail = usable ? result.slice(*Quote::TAX_DETAIL_KEYS).deep_stringify_keys : nil
    end
    tax_detail.presence
  end

  def calculate_totals
    # Soft-deleted invoices shouldn't drift their totals if items change
    # underneath them (e.g., a cascading destroy fires and re-saves).
    return if is_deleted?

    self.subtotal = invoice_items.sum(&:amount)
    
    # Per-item tax: if any items have taxable flag set, use per-item calculation
    # Otherwise fall back to invoice-level tax_rate on full subtotal (legacy behavior)
    has_per_item_tax = invoice_items.any? { |item| item.taxable? }

    if (detail = home_sale_tax_detail)
      # A stand-alone home sale: the state's home sale rules (E119), state and
      # county lines included, the same tax a deal or quote would have.
      self.tax_amount = detail['collected'].to_d.round(2)
      taxed = home_sale_taxed_base
      self.tax_rate = taxed.positive? ? (tax_amount / taxed * 100).round(5) : 0
    elsif has_per_item_tax
      # Sum tax only on taxable items, each using its own tax_rate (or invoice default)
      self.tax_amount = invoice_items.sum { |item| item.tax_amount }.round(2)
    else
      # Legacy: apply invoice-level tax_rate to entire subtotal
      self.tax_amount = (subtotal * (tax_rate || 0) / 100).round(2)
    end
    
    self.total = subtotal + tax_amount
    self.amount_due = total - (amount_paid || 0)
  end
  
  def mark_inventory_as_used_on_payment
    # Find the user who recorded the payment. Explicit table on the order —
    # `payments` is a through-association, so `created_at` is ambiguous
    # between payments and payment_applications otherwise.
    last_payment = payments.where(status: 'completed').order('payments.created_at DESC').first
    
    # Try to get user from metadata first (manual payments store this)
    user_id = last_payment&.metadata&.dig('recorded_by') if last_payment&.metadata.is_a?(Hash)
    user = User.find_by(id: user_id) if user_id
    
    # Fallback to current user or first user as system user
    user ||= Current.user if defined?(Current.user)
    user ||= User.first # Fallback to any user
    
    Rails.logger.info "[Invoice] Invoice #{id} marked as paid, deducting inventory (user: #{user&.id || 'nil'})"
    mark_inventory_as_used!(user) if user
  end

  # Fire custom lifecycle webhook events on status transitions
  # WebhookNotifiable handles generic invoice.created/updated/deleted
  # This adds invoice.paid and invoice.overdue for specific transitions.
  def fire_lifecycle_webhooks
    event = case status
            when 'paid'    then 'invoice.paid'
            when 'overdue' then 'invoice.overdue'
            end

    return unless event

    WebhookService.fire(
      company_id: company_id,
      event: event,
      payload: webhook_payload,
      location_id: webhook_location_id
    )
  rescue => e
    Rails.logger.error "[Invoice] Failed to fire lifecycle webhook #{event}: #{e.message}"
  end

  # ActivityTrackable overrides
  def activity_display_name
    try(:invoice_number) || "Invoice ##{id}"
  end

  def activity_module_name
    'finance'
  end

  def activity_account_id
    contact&.try(:account_id) || deal&.try(:account_id)
  end
end

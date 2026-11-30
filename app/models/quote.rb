# frozen_string_literal: true

class Quote < ApplicationRecord
  include ActivityTrackable
  include Addressable
  include Buyable
  include Communicable
  include LocationAware
  include WebhookNotifiable
  include DeliverToFields
  # Quote Statuses
  STATUSES = %w[draft sent viewed accepted rejected expired].freeze
  
  # Item categories (mirrors invoice_items)
  ITEM_CATEGORIES = %w[home land accessory product service fee package basement other].freeze

  # Categories that default to taxable
  TAXABLE_CATEGORIES = %w[home land package accessory product].freeze

  # Associations
  belongs_to :company
  belongs_to :location, optional: true
  belongs_to :account, optional: true
  belongs_to :contact, optional: true
  belongs_to :vehicle, optional: true
  belongs_to :deal, optional: true
  # The Deal Sheet version it was built from (the LIVE one or a draft).
  belongs_to :deal_home_build, optional: true
  belongs_to :sales_rep, class_name: 'User', optional: true
  has_many :note_records, as: :entity, class_name: 'Note', dependent: :destroy
  has_many :invoices, dependent: :nullify
  has_many :quote_inventory_usages, dependent: :destroy
  
  # Tags (polymorphic association)
  has_many :tag_assignments, as: :entity, dependent: :destroy
  has_many :tags, through: :tag_assignments
  
  # Validations
  validates :quote_number, presence: true, uniqueness: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :pricing_display, inclusion: { in: %w[detailed bundled] }, allow_nil: true
  validates :subtotal, :tax, :total, numericality: { greater_than_or_equal_to: 0 }
  validate :items_must_be_array
  validate :deal_sheet_is_the_deals
  validate :valid_until_must_be_future, if: -> { valid_until.present? && new_record? }
  
  # Scopes
  scope :active, -> { where(is_deleted: false) }
  scope :by_status, ->(status) { where(status: status) }
  scope :by_account, ->(account_id) { where(account_id: account_id) }
  scope :by_contact, ->(contact_id) { where(contact_id: contact_id) }
  scope :by_customer, ->(customer_id) { where(customer_id: customer_id) }
  scope :by_vehicle, ->(vehicle_id) { where(vehicle_id: vehicle_id) }
  scope :valid, -> { where('valid_until IS NULL OR valid_until >= ?', Date.current) }
  scope :expired, -> { where('valid_until < ?', Date.current) }
  scope :by_deal, ->(deal_id) { where(deal_id: deal_id) }
  scope :search, ->(query) do
    where('quote_number ILIKE ? OR notes ILIKE ? OR terms ILIKE ?', "%#{query}%", "%#{query}%", "%#{query}%")
  end
  scope :recent, -> { order(created_at: :desc) }
  
  # Callbacks
  before_validation :generate_quote_number, on: :create
  before_validation :generate_public_token, on: :create
  before_validation :calculate_totals
  before_validation :apply_home_sale_tax
  before_validation :check_expiration
  after_commit :fire_lifecycle_webhooks, if: :saved_change_to_status?
  # Projects sharing this quote's details with installers get a fresh sheet
  # (ProjectQuoteDetails) when its items change or it becomes the accepted one.
  after_commit :refresh_installer_quote_details, on: :update,
               if: -> { deal_id.present? && (saved_change_to_items? || saved_change_to_status?) }

  def refresh_installer_quote_details
    ProjectQuoteDetailsJob.perform_later(id)
  rescue StandardError => e
    Rails.logger.error("[QuoteDetails] Quote #{id}: #{e.message}")
  end
  
  # Soft Delete
  def soft_delete!
    update!(is_deleted: true, deleted_at: Time.current)
  end
  
  def restore!
    update!(is_deleted: false, deleted_at: nil)
  end
  
  # Public link for email viewing (no login required)
  def public_link
    # Ensure public_token exists (for existing quotes created before token was added)
    generate_public_token if public_token.blank?
    save! if changed?
    
    "#{ENV['FRONTEND_URL'] || Brand.app_url}/q/#{public_token}"
  end
  
  # Status transitions
  def send!
    # Allow sending for draft quotes or resending for sent/viewed quotes
    return false unless may_send?
    
    is_resend = !draft? && sent_at.present?
    
    update!(
      status: 'sent',
      sent_at: is_resend ? sent_at : Time.current,  # Keep original sent_at
      last_sent_at: Time.current,  # Always update last_sent_at
      resend_count: is_resend ? (resend_count + 1) : 0  # Increment on resend
    )
  end
  
  def may_send?
    %w[draft sent viewed].include?(status)
  end
  
  def mark_viewed!
    return false unless sent?
    
    update!(
      status: 'viewed',
      viewed_at: Time.current
    )
  end
  
  # via: public_link and portal are the buyer; dealer is someone at the dealership.
  def accept!(ip: nil, via: 'dealer', by: nil, terms_agreed: false)
    return false unless %w[sent viewed].include?(status)

    now = Time.current
    attrs = {
      status: 'accepted',
      accepted_at: now,
      accepted_ip: ip,
      accepted_via: via,
      accepted_by_name: by
    }
    # The wording is copied, not referenced: the dealer can edit terms later,
    # and what matters is what the buyer saw when they ticked the box.
    attrs.merge!(terms_agreed_at: now, agreed_terms: terms) if terms_agreed && terms_required?
    update!(attrs)
  end

  # A buyer accepting from the portal or the emailed link must tick that they
  # agree before the quote can be accepted, when the quote has any.
  def terms_required?
    terms.to_s.strip.present?
  end
  
  def reject!
    return false unless %w[sent viewed].include?(status)
    
    update!(
      status: 'rejected',
      rejected_at: Time.current
    )
  end
  
  def expire!
    update!(status: 'expired')
  end
  
  # Status checks
  def draft?
    status == 'draft'
  end
  
  def sent?
    status == 'sent'
  end
  
  def viewed?
    status == 'viewed'
  end
  
  def accepted?
    status == 'accepted'
  end
  
  def rejected?
    status == 'rejected'
  end
  
  def expired?
    status == 'expired' || (valid_until.present? && valid_until < Date.current)
  end
  
  def editable?
    draft? || sent?
  end
  
  # Vehicle display helper
  def vehicle_display_name
    vehicle&.display_name
  end
  
  # JSON serialization
  def as_json(options = {})
    # Build JSON manually to avoid JSONB serialization issues
    json = {
      'id' => id.to_s,
      'quote_number' => quote_number,
      'accountId' => account_id&.to_s,
      'contactId' => contact_id&.to_s,
      'customerId' => customer_id,
      'vehicleId' => vehicle_id&.to_s,
      'dealId' => deal_id&.to_s,
      'salesRepId' => sales_rep_id&.to_s,
      'status' => status,
      'subtotal' => subtotal,
      'tax' => tax,
      'taxRate' => tax_rate,
      'taxCounty' => tax_county,
      # Where the buyer takes the home and the site's county (E119).
      'deliverTo' => Tax::DeliverTo.for(self),
      # A home sale's tax by the state's rules (state and county lines), nil otherwise.
      'taxDetail' => tax_detail,
      'total' => total,
      'notes' => notes,
      'terms' => terms,
      'pricingDisplay' => pricing_display || 'detailed',
      'dealHomeBuildId' => deal_home_build_id,
      'dealSheetVersion' => deal_sheet_version,
      'showHome' => show_home,
      'drawSchedule' => draw_schedule,
      'sent_at' => sent_at,
      'last_sent_at' => last_sent_at,
      'resend_count' => resend_count || 0,
      'viewed_at' => viewed_at,
      'accepted_at' => accepted_at,
      'accepted_ip' => accepted_ip,
      'accepted_via' => accepted_via,
      'accepted_by_name' => accepted_by_name,
      'terms_agreed_at' => terms_agreed_at,
      'rejected_at' => rejected_at,
      
      # Handle items - convert keys from snake_case to camelCase for frontend
      'items' => serialize_items(items),
      'lineItems' => serialize_items(items),
      
      # Add account, contact, vehicle, and deal names
      'accountName' => account&.name,
      'contactName' => contact ? "#{contact.first_name} #{contact.last_name}".strip : nil,
      'vehicleName' => vehicle&.display_name,
      'dealName' => deal&.name,
      'salesRepName' => sales_rep ? "#{sales_rep.first_name} #{sales_rep.last_name}".strip : nil,
      
      # Format dates
      'validUntil' => valid_until,
      'createdAt' => created_at,
      'updatedAt' => updated_at
    }
    
    # Add custom_fields to top level for easier frontend access
    if custom_fields.is_a?(Hash)
      custom_fields.each do |key, value|
        # Convert snake_case keys to camelCase for frontend
        camel_key = key.to_s.camelize(:lower)
        json[camel_key] = value
      end
    end
    
    # Include related data if requested
    if options[:include_account] && account
      json['account'] = {
        id: account.id.to_s,
        name: account.name,
        email: account.email,
        phone: account.phone
      }
    end
    
    if options[:include_contact] && contact
      json['contact'] = {
        id: contact.id.to_s,
        firstName: contact.first_name,
        lastName: contact.last_name,
        email: contact.email,
        phone: contact.phone
      }
    end
    
    if options[:include_vehicle] && vehicle
      json['vehicle'] = {
        id: vehicle.id.to_s,
        inventoryId: vehicle.inventory_id,
        displayName: vehicle.display_name,
        type: vehicle.listing_type,
        year: vehicle.year,
        make: vehicle.make,
        model: vehicle.model
      }
    end

    if options[:include_deal] && deal
      json['deal'] = {
        id: deal.id.to_s,
        name: deal.name,
        value: deal.value,
        stage: deal.stage
      }
    end
    
    # Include inventory usage if requested
    if options[:include_inventory]
      json['inventoryUsages'] = quote_inventory_usages.map do |usage|
        {
          id: usage.id,
          partId: usage.part_id,
          partNumber: usage.part&.part_number,
          partName: usage.part&.name,
          quantity: usage.quantity,
          unitCost: usage.unit_cost,
          unitPrice: usage.unit_price,
          itemIndex: usage.item_index,
          used: usage.used,
          usedAt: usage.used_at,
          usedByName: usage.used_by&.name,
          stockLevel: usage.stock_level,
          stockAvailable: usage.stock_available?,
          locationName: usage.location&.name
        }
      end
    end
    
    json
  end
  
  # Required by Communicable concern
  def primary_email
    contact&.email || account&.email
  end
  
  def primary_phone
    contact&.phone || account&.phone
  end
  
  # Inventory management methods
  def has_inventory_items?
    quote_inventory_usages.any?
  end
  
  def inventory_items_used?
    quote_inventory_usages.any? && quote_inventory_usages.all?(&:used?)
  end
  
  def inventory_items_partially_used?
    quote_inventory_usages.used.any? && quote_inventory_usages.not_used.any?
  end
  
  def mark_all_inventory_used!(user)
    results = { success: [], failed: [] }
    
    quote_inventory_usages.not_used.each do |usage|
      if usage.mark_as_used!(user)
        results[:success] << usage.id
      else
        results[:failed] << { id: usage.id, part_id: usage.part_id, error: 'Failed to mark as used' }
      end
    end
    
    results
  end
  
  # Item keys that are the dealer's business, never the customer's: cost,
  # unit_cost, margin, profit, markup, gross, internal notes. Items built from
  # templates and products carry cost, and the public page shows items as stored.
  INTERNAL_ITEM_KEY = /cost|margin|profit|markup|gross|internal/i

  # What the public quote page (/q/:token) may show.
  # Totals only ('bundled'): each line without its price, credits summed as savings.
  PRICE_ITEM_KEY = /\A(unit_?price|total|line_?total|discount|discount_?type|tax|rate)\z/i

  # One line for the printed quote: "Accepted by Jo Lee on Nov 5, 2026 at 3:12 PM MST from IP 1.2.3.4",
  # plus ", agreeing to the terms and conditions" when they ticked the box.
  def acceptance_summary(zone = nil)
    who = accepted_via == 'dealer' ? "Marked accepted by #{accepted_by_name.presence || 'the dealership'}" : "Accepted by #{accepted_by_name.presence || 'the buyer'}"
    text = who
    text += " on #{accepted_at.in_time_zone(zone || 'UTC').strftime('%b %-d, %Y at %-I:%M %p %Z')}" if accepted_at
    text += " from IP #{accepted_ip}" if accepted_ip.present?
    text += ', agreeing to the terms and conditions' if terms_agreed_at
    text
  end

  def public_as_json
    json = as_json
    # The rep's prompts (choose a county) are not the buyer's to read.
    json['taxDetail'] = json['taxDetail'].except('note') if json['taxDetail'].is_a?(Hash)
    json.delete('deliverTo') # the dealer's working copy, not the buyer's
    # The home, when the rep chose to show it (QuoteHomeShowcase): photos and facts, no prices.
    json['home'] = QuoteHomeShowcase.for(self) if show_home
    %w[items lineItems].each do |k|
      next unless json[k].is_a?(Array)

      json[k] = json[k].map { |item| item.is_a?(Hash) ? item.reject { |key, _| key.to_s.match?(INTERNAL_ITEM_KEY) } : item }
      next unless pricing_display == 'bundled'

      totals = json[k].map { |item| item.is_a?(Hash) ? (item['total'] || item['lineTotal']).to_f : 0 }
      json['savings'] = totals.select(&:negative?).sum.abs.round(2)
      json['itemsPrice'] = totals.select(&:positive?).sum.round(2)
      json[k] = json[k].each_with_index.reject { |_, i| totals[i].negative? }.map do |item, _|
        item.is_a?(Hash) ? item.reject { |key, _| key.to_s.match?(PRICE_ITEM_KEY) } : item
      end
    end
    json
  end

  # A manufactured home sale (a quote with a home line at a manufactured
  # housing dealer) is taxed the way its deal is: by the taxing state's rules
  # (Tax::DealTax, backlog E119), the county surtax and rate by home type
  # included. The tax and its lines are worked out here, not trusted from the
  # page, so the quote, the deal and the books agree.
  def home_sale?
    company&.industry.to_s == 'manufactured_housing' && Array(items).any? { |i| i.is_a?(Hash) && item_value(i, 'category').to_s == 'home' }
  end

  # The buyer's state as the quote form resolved it (contact, then account),
  # for a quote with no deal and no delivery address. Not stored.
  attr_accessor :buyer_state

  # The state that taxes it: where the home goes, the deal's taxing state,
  # the buyer's state, then the billing address and the location.
  def tax_state
    lot = delivery_point == 'lot' ? (location&.state.presence || company&.state) : nil
    [lot, delivery_state, deal && Tax::DealTax.taxing_state(deal), buyer_state, billing_state, location&.state]
      .map { |v| v.presence && Tax::DealTax.state_code(v) }.find(&:present?)
  end

  def home_sale_tax
    return nil unless home_sale?

    taxed = Array(items).select { |i| i.is_a?(Hash) && ActiveModel::Type::Boolean.new.cast(item_value(i, 'taxable')) }
                        .sum { |i| item_net(i) }
    home = vehicle || (deal && Tax::DealTax.home_of(deal))
    Tax::DealTax.new(deal: self, selling_price: [taxed, 0].max, trade: deal&.trade_allowance.to_d, home_sale: true,
                     state: tax_state, county: effective_tax_county.to_s,
                     home_type: Tax::DealTax.home_type_of(home).to_s).call
  end

  # The county this quote is taxed in: the one the rep picked, else its
  # deal's (while the quote goes to the deal's address), else found from the
  # address the state's rule names (E119).
  def effective_tax_county
    tax_county.presence || (deal&.tax_county.presence if deals_address?) || county_lookup&.dig(:county)
  end

  # No homesite of its own, or the same one as its deal.
  def deals_address?
    return false unless deal
    return true if delivery_zip.blank? && delivery_state.blank?

    deal.delivery_zip.to_s[/\d{5}/] == delivery_zip.to_s[/\d{5}/] && deal.delivery_state.to_s.casecmp?(delivery_state.to_s) &&
      (delivery_point.presence || 'deliver') == (deal.try(:delivery_point).presence || 'deliver')
  end

  def county_lookup
    @county_lookup ||= tax_state && Tax::CountyLookup.new(self).call
  end

  TAX_DETAIL_KEYS = %i[state payer rate rates base collected slots county home_type home_type_rate at_titling disclosure note].freeze

  private

  # A Deal Sheet of another deal or company cannot be named on this quote.
  def deal_sheet_is_the_deals
    return if deal_home_build_id.blank?

    build = DealHomeBuild.find_by(id: deal_home_build_id)
    return if build && build.company_id == company_id && (deal_id.blank? || build.deal_id == deal_id.to_i)

    errors.add(:deal_home_build_id, 'is not a Deal Sheet of this deal')
  end
  
  def serialize_items(items_array)
    return [] if items_array.nil?
    
    items_array.map do |item|
      next item unless item.is_a?(Hash)
      
      serialized_item = {}
      item.each do |key, value|
        # Convert snake_case to camelCase
        camel_key = key.to_s.camelize(:lower)
        serialized_item[camel_key] = value
      end
      serialized_item
    end
  end
  
  def generate_quote_number
    self.quote_number ||= loop do
      number = "QUO-#{Time.current.year}-#{SecureRandom.hex(4).upcase}"
      break number unless self.class.exists?(quote_number: number)
    end
  end
  
  def generate_public_token
    self.public_token ||= loop do
      token = SecureRandom.urlsafe_base64(32)
      break token unless self.class.exists?(public_token: token)
    end
  end
  
  def calculate_totals
    return unless items.is_a?(Array) && items.any?
    
    # Calculate subtotal from items (sum of all item totals)
    calculated_subtotal = 0.0
    calculated_tax = 0.0
    effective_tax_rate = (self.tax_rate || 0).to_f
    
    items.each do |item|
      next unless item.is_a?(Hash)
      
      quantity = (item['quantity'] || item[:quantity]).to_f
      unit_price = (item['unitPrice'] || item['unit_price'] || item[:unitPrice] || item[:unit_price]).to_f
      discount = (item['discount'] || item[:discount]).to_f
      discount_type = (item['discountType'] || item['discount_type'] || item[:discountType] || item[:discount_type]).to_s
      
      item_subtotal = quantity * unit_price
      item_discount = discount_type == 'percentage' ? item_subtotal * (discount / 100.0) : discount
      item_total = item_subtotal - item_discount
      calculated_subtotal += item_total
      
      # Per-item taxable check — if the item has a 'taxable' flag, use it
      item_taxable = item['taxable'] || item[:taxable]
      if item_taxable == true || item_taxable == 'true'
        # Use item-level tax_rate if present, otherwise fall back to quote-level
        item_tax_rate = (item['taxRate'] || item['tax_rate'] || item[:taxRate] || item[:tax_rate])&.to_f
        rate = (item_tax_rate.present? && item_tax_rate > 0) ? item_tax_rate : effective_tax_rate
        calculated_tax += item_total * (rate / 100.0)
      end
    end
    
    # Only recalculate if frontend didn't send explicit values
    # Frontend sends subtotal/tax/total — use them if present and reasonable
    self.subtotal = self.subtotal.present? && self.subtotal > 0 ? self.subtotal : calculated_subtotal
    self.tax = self.tax.present? && self.tax >= 0 ? self.tax : calculated_tax
    self.total = self.subtotal + self.tax
  end
  
  def check_expiration
    if valid_until.present? && valid_until < Date.current && %w[draft sent viewed].include?(status)
      self.status = 'expired'
    end
  end
  
  def item_value(item, key)
    item[key] || item[key.to_sym] || item[key.camelize(:lower)] || item[key.camelize(:lower).to_sym]
  end

  def item_net(item)
    quantity = item_value(item, 'quantity').to_d
    subtotal = quantity * item_value(item, 'unit_price').to_d
    discount = item_value(item, 'discount').to_d
    off = item_value(item, 'discount_type').to_s == 'percentage' ? subtotal * discount / 100 : discount
    subtotal - off
  end

  # Only while the quote can still change, and only when something the tax
  # depends on changed, so an accepted quote keeps the tax the buyer saw.
  def apply_home_sale_tax
    return if persisted? && %w[accepted rejected expired].include?(status_was)
    return unless new_record? || buyer_state.present? || will_save_change_to_items? || will_save_change_to_tax_county? || will_save_change_to_deal_id? ||
                  will_save_change_to_delivery_state? || will_save_change_to_billing_state? || will_save_change_to_vehicle_id? ||
                  will_save_change_to_delivery_zip? || will_save_change_to_delivery_point? || will_save_change_to_site_county?

    @county_lookup = nil # the address or county may just have changed
    result = home_sale_tax
    # No home line, no state, or no rate set anywhere: the rate the rep typed stands.
    if result.nil? || result[:state].nil? || (result[:payer] == 'dealer_collects' && result[:rates].values.all?(&:zero?))
      self.tax_detail = nil
      return
    end

    collected = result[:collected].to_d
    taxed = Array(items).select { |i| i.is_a?(Hash) && ActiveModel::Type::Boolean.new.cast(item_value(i, 'taxable')) }.sum { |i| item_net(i) }
    self.tax = collected
    # The rate that gives this tax on the taxable lines, for screens that multiply.
    self.tax_rate = taxed.positive? ? (collected / taxed * 100).round(5) : 0
    self.tax_detail = result.slice(*TAX_DETAIL_KEYS).deep_stringify_keys
    self.total = subtotal.to_d + collected
  end

  def items_must_be_array
    return if items.nil?
    errors.add(:items, 'must be an array') unless items.is_a?(Array)
  end
  
  def valid_until_must_be_future
    if valid_until.present? && valid_until < Date.current
      errors.add(:valid_until, 'must be a future date')
    end
  end

  # Fire custom lifecycle webhook events on status transitions
  # WebhookNotifiable handles generic quote.created/updated/deleted
  # This adds quote.approved and quote.rejected for specific transitions.
  def fire_lifecycle_webhooks
    event = case status
            when 'accepted' then 'quote.approved'
            when 'rejected' then 'quote.rejected'
            end

    return unless event

    WebhookService.fire(
      company_id: company_id,
      event: event,
      payload: webhook_payload,
      location_id: webhook_location_id
    )
  rescue => e
    Rails.logger.error "[Quote] Failed to fire lifecycle webhook #{event}: #{e.message}"
  end

  # ActivityTrackable overrides
  def activity_display_name
    try(:quote_number) || "Quote ##{id}"
  end

  def activity_module_name
    'finance'
  end

  def activity_account_id
    try(:account_id) || deal&.try(:account_id) || contact&.try(:account_id)
  end
end

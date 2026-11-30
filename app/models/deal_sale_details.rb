# frozen_string_literal: true

# The sale details a contract needs beyond the Deal Sheet's price (backlog
# E46), shown as sections 4 (Buyer and site) and 5 (Contract) of the Deal
# Sheet. What the deal already holds is filled in and shown, not retyped:
# the buyers, the delivery address, payment type, lender, the serial number
# of the home received on the factory PO. The rest is stored on the deal in
# sale_details. Every value is also an agreement merge field (sale.<key>).
# The choice lists are Factory Direct's, as the platform's starting lists.
class DealSaleDetails
  CHOICES = {
    'site_ownership' => ['Buyer owns the land', 'Buyer is purchasing the land', 'Leased lot / community', 'Family land, written permission on file'],
    'contingency' => ['No contingency: authorization to build (funds committed)', 'Subject to financing approval',
                      "Subject to sale or closing of Buyer's existing home", "Subject to Buyer's purchase or closing on land",
                      'Subject to zoning, permit or community approval', 'Subject to lender appraisal / valuation',
                      "Subject to Buyer's site being delivery-ready by a date certain", 'Other, described on the agreement'],
    'loan_type' => ['Chattel / home-only', 'Land-home (real property)', 'Construction to permanent', 'FHA Title I', 'FHA Title II', 'VA', 'USDA', 'Other'],
    'land_status' => ['Buyer owns free and clear', 'Buyer owns, mortgaged', 'Buyer purchasing, closing required', 'Leased lot / community',
                      'Family land, written permission required'],
    'payment_method' => ['Wire transfer', "Cashier's check", 'Certified check', 'Personal check, must clear before release', 'ACH transfer',
                         'Currency (cash)', 'Combination, described in notes']
  }.freeze

  # key => type. Dates are YYYY-MM-DD.
  FIELDS = {
    'site_ownership' => :choice, 'county' => :county, 'community_name' => :text, 'lot_number' => :text, 'landlord' => :text,
    'contingency' => :choice, 'contingency_deadline' => :date, 'contingency_description' => :text, 'estimated_completion' => :date,
    'loan_type' => :choice, 'loan_officer' => :text, 'land_status' => :choice, 'approval_date' => :date, 'approval_expires' => :date,
    'payment_method' => :choice, 'deposit_received_on' => :date, 'balance_due_by' => :date,
    'hud_labels' => :text, 'model_year' => :text
  }.freeze

  # Deal columns edited here too: already on the deal, shown in the sections.
  DEAL_FIELDS = %w[payment_type lender_id down_payment_due_date delivery_street delivery_city delivery_state delivery_zip].freeze

  class Invalid < StandardError; end

  def initialize(deal)
    @deal = deal
  end

  def as_json(*)
    { values: values, filled: filled, choices: CHOICES, lenders: lenders, missing: missing, site_county: site_county }
  end

  def values = FIELDS.keys.index_with { |k| @deal.sale_details.to_h[k] }.merge('county' => county)

  # Saves sale details and the deal columns edited here. Blank clears.
  def update!(params)
    params = params.to_h.stringify_keys
    details = @deal.sale_details.to_h.dup
    (params.keys & FIELDS.keys).each do |key|
      details[key] = clean(key, params[key])
    end
    deal_attrs = params.slice(*DEAL_FIELDS)
    if deal_attrs.key?('lender_id') && deal_attrs['lender_id'].present?
      lender = @deal.company.lenders.find_by(id: deal_attrs['lender_id']) or raise Invalid, 'That lender is not one of yours'
      deal_attrs['lender_name'] = lender.name
    end
    @deal.assign_attributes(deal_attrs.merge('sale_details' => details.compact))
    @deal.save!
    self
  end

  # What a contract cannot go out without (the ready-to-send check).
  def missing
    out = []
    out << 'Buyer' unless @deal.contact
    out << 'Delivery address' if @deal.delivery_street.blank? || @deal.delivery_city.blank?
    out << 'Site ownership' if values['site_ownership'].blank?
    out << 'Contingency' if values['contingency'].blank?
    out << 'Cash or finance' unless finance? || cash?
    if finance?
      out << 'Lender' if @deal.lender_id.blank? && @deal.lender_name.blank?
      out << 'Loan type' if values['loan_type'].blank?
    end
    out << 'Payment method' if cash? && values['payment_method'].blank?
    out
  end

  # payment_type: cash, finance (or financed), or cash_and_finance, which takes both addenda.
  def finance? = @deal.payment_type.to_s.downcase.match?(/financ|loan/)
  def cash? = @deal.payment_type.to_s.downcase.include?('cash')

  # What the deal already holds: shown on the sheet, and read by the agreement's sheets.
  def filled
    buyer = ->(c) { c && { name: [c.first_name, c.last_name].compact.join(' ').squish, email: c.email, phone: c.phone,
                           address: [c.street, [c.city, c.state, c.zip].compact.join(' ').squish].reject(&:blank?).join(', ') } }
    received = @deal.purchase_orders.where.not(received_vehicle_id: nil).order(:id).last&.received_vehicle
    buyers = @deal.agreement_buyers
    { buyer_1: buyer.call(buyers[0]), buyer_2: buyer.call(buyers[1]),
      delivery: { street: @deal.delivery_street, city: @deal.delivery_city, state: @deal.delivery_state, zip: @deal.delivery_zip },
      payment_type: @deal.payment_type, lender_id: @deal.lender_id, lender_name: @deal.lender_name,
      down_payment_due_date: @deal.down_payment_due_date&.iso8601, expected_delivery: @deal.delivery_date&.iso8601,
      serial_number: received&.serial_number.presence || @deal.vehicle&.serial_number.presence }
  end

  # The site's county for the picker at the top of the sheet and in step 4:
  # chosen from the state's list, never typed. source: 'picked', 'zip'
  # (from the site ZIP), 'home' (the home's county on record) or nil.
  def site_county
    found = zip_counties
    source = if picked_county then 'picked'
             elsif found.any? then 'zip'
             elsif county then 'home'
             end
    { county: county, source: source, zip_county: found.first, also: found.drop(1),
      zip: @deal.delivery_zip.to_s[/\d{5}/], state: site_state, choices: site_state ? UsCounties.for(site_state) : [] }
  end

  private

  # Picked, else the county the site address's ZIP lies in (the largest share,
  # E119), else the home's county when it has one on record.
  def county = picked_county || zip_counties.first || @deal.vehicle&.try(:county_name).presence

  def picked_county = @deal.sale_details.to_h['county'].presence

  def site_state = @deal.delivery_state.to_s.upcase.presence

  # Every county the site ZIP reaches in the site's state, largest share first.
  def zip_counties
    ZipCounties.for(@deal.delivery_zip).select { |c| site_state.nil? || c[:state] == site_state }.map { |c| c[:county] }
  end

  def lenders = @deal.company.respond_to?(:lenders) ? @deal.company.lenders.order(:name).map { |l| { id: l.id, name: l.name } } : []

  def clean(key, value)
    value = value.to_s.strip
    return nil if value.empty?

    case FIELDS[key]
    when :choice
      raise Invalid, "#{value} is not one of the #{key.humanize.downcase} choices" unless CHOICES[key].include?(value)
    when :county
      # Chosen from the site state's counties, saved as the list spells it.
      list = site_state ? UsCounties.for(site_state) : []
      if list.any?
        key_name = Tax::DealTax.normalize_county(value)
        value = list.find { |c| Tax::DealTax.normalize_county(c) == key_name } or
          raise Invalid, "#{value} is not a county in #{site_state}"
      end
    when :date
      begin
        value = Date.iso8601(value).iso8601
      rescue ArgumentError
        raise Invalid, "#{key.humanize} needs a date"
      end
    end
    value.truncate(500)
  end
end

# frozen_string_literal: true

require 'csv'

# Public inventory feed for Meta Dynamic Ads. Meta polls this URL.
# Auth is via a company-scoped token (Authorization: Bearer <token>, or ?token=).
class Api::V1::MetaCatalogController < ApplicationController
  skip_before_action :authenticate, only: [:feed]
  before_action :set_company_scope, only: [:info, :regenerate_token, :update_settings]

  MAX_EXTRA_IMAGES = 9
  DEFAULT_MEDIUM   = 'catalog_ad'
  DEFAULT_CAMPAIGN = 'rotating_inventory'

  # Meta accepts CSV, TSV, XML (RSS/ATOM) or XLSX for a scheduled feed. It does
  # not accept JSON, and it validates the URL before fetching, so the link we
  # hand the dealer has to end in .csv or Commerce Manager rejects it outright.
  FEED_COLUMNS = %w[
    id title description availability condition price link image_link
    additional_image_link brand inventory
    custom_label_0 custom_label_1 custom_label_2 custom_label_3 custom_label_4
  ].freeze

  # Meta rejects a whole item if any of these is empty, and reports it back in
  # the feed's issue log rather than just ignoring it. Sending a row we already
  # know is incomplete buys nothing but an error report, so hold it back and
  # tell the dealer instead.
  REQUIRED_FEED_FIELDS = %i[id title description availability condition price link image_link].freeze

  SETTING_KEY        = 'meta_catalog_settings'
  ALLOWED_STATUSES   = %w[available repo available_to_order reserved sold pending in_transit delivered].freeze
  DEFAULT_STATUSES   = %w[available].freeze

  # GET /api/v1/meta/catalog/info
  def info
    return unless authorize_action!('integrations', 'read')

    token    = @company.meta_catalog_token
    statuses = catalog_statuses
    form = default_intake_form(@company)

    scan = feed_eligibility(statuses, form)
    excluded           = scan[:excluded]
    excluded_by_status = scan[:excluded_by_status]
    eligible_by_status = scan[:eligible_by_status]
    sample             = scan[:sample]

    selected_eligible = statuses.sum { |st| eligible_by_status[st] }

    render json: {
      catalog: {
        token:         token,
        active_count:  selected_eligible,
        excluded_count: excluded.length,
        # Capped: this is a nudge to go fix the records, not a report.
        excluded:      excluded.first(25),
        excluded_by_status: excluded_by_status,
        eligible_by_status: eligible_by_status,
        sample_listing: sample,
        feed_url:      token.present? ? catalog_feed_url : nil,
        # A home in the feed is only viewable publicly while this is on. With it
        # off there is no home-specific page for an ad click to land on, and the
        # card says so rather than leaving it to be discovered from a 403.
        public_inventory_enabled: @company.public_inventory_enabled,
        last_sync_at:  nil,
        statuses:      statuses,
        allowed_statuses: ALLOWED_STATUSES,
        # The dealer hides prices from buyers, so price list prices stay out
        # of the feed unless they say otherwise (send_hidden_prices).
        prices_hidden:         prices_hidden_reasons(@company).any?,
        prices_hidden_reasons: prices_hidden_reasons(@company),
        hidden_price_count:    scan[:hidden_price_count],
        send_hidden_prices:    send_hidden_prices?(@company),
        lead_form_id:  form&.id,
        # Whether the dealer picked it or the resolver did, so the card can say
        # which and offer to change it.
        lead_form_is_automatic: configured_lead_form(@company).nil?,
        lead_forms: @company.intake_forms.where(is_active: true).order(:name)
                            .map { |f| { id: f.id, name: f.name } }
      }
    }
  end

  # PATCH /api/v1/meta/catalog/settings
  def update_settings
    return unless authorize_action!('integrations', 'update')

    requested = Array(params[:statuses]).map(&:to_s).select { |s| ALLOWED_STATUSES.include?(s) }.uniq
    requested = DEFAULT_STATUSES.dup if requested.empty?

    settings = load_settings
    settings['statuses'] = requested

    if params.key?(:lead_form_id)
      chosen = params[:lead_form_id].presence
      # Blank clears the pick and hands the choice back to the resolver.
      settings['lead_form_id'] =
        chosen && @company.intake_forms.where(is_active: true).exists?(id: chosen) ? chosen.to_s : nil
    end

    if params.key?(:send_hidden_prices)
      settings['send_hidden_prices'] = ActiveModel::Type::Boolean.new.cast(params[:send_hidden_prices]) == true
      @send_hidden_prices = nil
    end

    Setting.set('Company', @company.id, SETTING_KEY, settings.compact)

    # Same definition as info: homes Meta will accept in the chosen statuses.
    # Counting every home in those statuses showed a bigger number, including
    # held-back homes, until the page was loaded again.
    eligible = feed_eligibility(requested, default_intake_form(@company))[:eligible_by_status]

    render json: {
      catalog: {
        statuses:     requested,
        lead_form_id: settings['lead_form_id'],
        send_hidden_prices: settings['send_hidden_prices'] == true,
        active_count: requested.sum { |st| eligible[st] }
      }
    }
  end

  # POST /api/v1/meta/catalog/regenerate_token
  def regenerate_token
    return unless authorize_action!('integrations', 'update')

    new_token = SecureRandom.urlsafe_base64(32)
    @company.update!(meta_catalog_token: new_token)

    render json: {
      catalog: {
        token: new_token,
        feed_url: catalog_feed_url
      }
    }
  end

  # GET /api/v1/meta/catalog/:company_id/feed
  def feed
    company = Company.find_by(id: params[:company_id])
    return head :not_found unless company

    token = bearer_token.presence || params[:token].to_s
    return head :unauthorized if token.blank?
    unless company.meta_catalog_token.present? && secure_equal?(token, company.meta_catalog_token)
      return head :unauthorized
    end

    form     = default_intake_form(company)
    statuses = statuses_for(company)
    # includes(:location): custom_label_3 reads the location name, and without
    # this the feed fires one query per home.
    vehicles = company.vehicles
                      .includes(:location, :catalog_plan_variant)
                      .where(is_deleted: false, status: statuses)
                      .order(id: :asc)

    items = vehicles.map { |v| serialize(v, company: company, form: form) }
                    .select { |item| missing_feed_fields(item).empty? }

    # JSON stays available for our own preview and debugging; CSV is the default
    # because it is what Meta can actually read.
    if params[:format].to_s.casecmp('json').zero?
      render json: items
    else
      send_data feed_csv(items),
                type:        'text/csv; charset=utf-8',
                disposition: 'inline',
                filename:    "inventory-#{company.id}.csv"
    end
  end

  private

  # Runs every home through the feed serializer, so the counts are what Meta
  # will accept rather than how many rows we would send. Shared by info and
  # update_settings so both report the same active_count.
  def feed_eligibility(statuses, form)
    # Counted across every status the dealer could pick, not just the selected
    # ones, so the warning against a status is visible before it is ticked. An
    # Available to Order home usually has no price yet, and would never reach
    # the catalog however the feed is configured.
    vehicles = @company.vehicles.includes(:location, :catalog_plan_variant)
                        .where(is_deleted: false, status: ALLOWED_STATUSES).order(id: :asc)

    excluded          = []
    hidden_price_count = 0
    excluded_by_status = Hash.new(0)
    eligible_by_status = Hash.new(0)
    # The real link off the first home Meta will accept, so previewing it shows
    # exactly what a shopper lands on. Rebuilding the URL in the frontend would
    # preview a guess, and a guess cannot catch a broken link.
    sample = nil

    # Same serialization the feed runs, so these counts are what Meta will
    # accept rather than how many rows we would send.
    vehicles.each do |v|
      item    = serialize(v, company: @company, form: form)
      missing = missing_feed_fields(item)
      status  = v.status.to_s

      if missing.empty?
        eligible_by_status[status] += 1
        sample ||= { title: item[:title], link: item[:link] } if statuses.include?(status)
        next
      end

      excluded_by_status[status] += 1
      next unless statuses.include?(status)

      # Priced by the markup, held back only because the dealer hides prices
      # from buyers: the card says so rather than "needs price".
      price_hidden = missing.include?(:price) && hidden_marked_up_price?(v, @company)
      hidden_price_count += 1 if price_hidden

      excluded << {
        id:           item[:id],
        vehicle_id:   v.id,
        title:        item[:title].presence || item[:id],
        status:       status,
        missing:      missing.map(&:to_s),
        price_hidden: price_hidden
      }
    end

    { excluded: excluded, excluded_by_status: excluded_by_status,
      eligible_by_status: eligible_by_status, sample: sample,
      hidden_price_count: hidden_price_count }
  end

  def catalog_statuses
    statuses_for(@company)
  end

  def statuses_for(company)
    raw = Setting.get('Company', company.id, SETTING_KEY)
    hash = case raw
           when Hash   then raw.deep_stringify_keys
           when String then (JSON.parse(raw).deep_stringify_keys rescue {})
           else              {}
           end
    list = Array(hash['statuses']).map(&:to_s).select { |s| ALLOWED_STATUSES.include?(s) }
    list.presence || DEFAULT_STATUSES
  end

  def load_settings
    settings_for(@company)
  end

  def settings_for(company)
    raw = Setting.get('Company', company.id, SETTING_KEY)
    case raw
    when Hash   then raw.deep_stringify_keys
    when String then (JSON.parse(raw).deep_stringify_keys rescue {})
    else              {}
    end
  end

  def bearer_token
    header = request.headers['Authorization'].to_s
    return nil unless header.start_with?('Bearer ')
    header.sub('Bearer ', '').strip
  end

  def secure_equal?(a, b)
    return false if a.blank? || b.blank?
    ActiveSupport::SecurityUtils.secure_compare(a.to_s, b.to_s)
  end

  def catalog_feed_url
    base = ENV['API_BASE_URL'] || request.base_url
    "#{base}/api/v1/meta/catalog/#{@company.id}/feed.csv?token=#{@company.meta_catalog_token}"
  end

  # One row per home, in Meta's column order. Multiple image URLs go in a single
  # comma-separated field, which CSV quoting keeps intact.
  def feed_csv(items)
    CSV.generate do |csv|
      csv << FEED_COLUMNS
      items.each do |item|
        csv << FEED_COLUMNS.map do |column|
          value = item[column.to_sym]
          value.is_a?(Array) ? value.join(',') : value
        end
      end
    end
  end

  def serialize(v, company:, form:)
    bedrooms  = v.try(:bedrooms)
    bathrooms = v.try(:bathrooms)
    price     = feed_price(v, company)
    images    = all_image_urls(v)

    {
      id:             "unit-#{v.id}",
      title:          build_title(v, bedrooms, bathrooms),
      description:    build_description(v, bedrooms, bathrooms),
      availability:   availability(v),
      # An empty string is truthy, so `||` left a blank condition blank and Meta
      # rejected the item for a missing required value.
      condition:      (v.try(:condition).presence || 'new').to_s,
      price:          format_price(price),
      link:           item_link(company, v, form),
      image_link:     images.first,
      additional_image_link: images.drop(1).first(MAX_EXTRA_IMAGES),
      brand:          v.try(:make).to_s,
      inventory:      1,
      custom_label_0: custom_label_0(v),
      custom_label_1: custom_label_1(bedrooms),
      custom_label_2: custom_label_2(price),
      custom_label_3: custom_label_3(v),
      custom_label_4: (v.try(:condition).presence || 'new').to_s
    }.compact
  end

  def build_title(v, bedrooms, bathrooms)
    parts = [v.try(:year), v.try(:make), v.try(:model)].compact.map(&:to_s).reject(&:blank?).join(' ')
    spec  = [bedrooms.present? ? "#{bedrooms}BR" : nil, bathrooms.present? ? "#{bathrooms}BA" : nil].compact.join('/')
    # No dash: this title is the product name shown in the dealer's ads and on
    # Marketplace, which is customer-facing copy.
    spec.present? ? "#{parts} (#{spec})" : parts
  end

  def build_description(v, bedrooms, bathrooms)
    bits = []
    bits << "#{v.try(:year)} #{v.try(:make)} #{v.try(:model)}".strip
    bits << "#{bedrooms} bedrooms" if bedrooms.present?
    bits << "#{bathrooms} bathrooms" if bathrooms.present?
    bits << "#{v.try(:square_feet)} sq ft" if v.try(:square_feet).present?
    bits << "Stock ##{v.try(:stock_number)}" if v.try(:stock_number).present?
    bits << "VIN #{v.try(:vin)}" if v.try(:vin).present?
    bits.reject(&:blank?).join(' · ')
  end

  # Which of Meta's required fields this item cannot fill.
  def missing_feed_fields(item)
    REQUIRED_FEED_FIELDS.reject { |field| item[field].to_s.strip.present? }
  end

  def availability(v)
    Vehicle::IN_STOCK_STATUSES.include?(v.try(:status).to_s) ? 'in stock' : 'out of stock'
  end

  # The price for the home, the same figure its inventory Pricing tab shows:
  # the asking price typed on it (a live sale first), else the marked-up price
  # (the price list's figure, or cost + pack x the All homes rule). Reading
  # sale_price alone held back every home priced any other way (Easy
  # Homesource, 2026-12-03), and kept sending a sale price after the sale
  # ended. A rent price is not a sale price, so it never goes out as one.
  #
  # A typed price always goes out (Meta needs a price). A marked-up price is
  # worked out rather than chosen, so it follows the dealer's choice to show
  # prices to buyers unless they turned on "send prices to Facebook anyway"
  # (send_hidden_prices).
  def feed_price(v, company)
    pricing = public_price_for(company)
    own = pricing.sale_price(v) || (v.msrp.to_f.round(2) if v.msrp.to_f.positive?)
    return own if own
    return nil unless send_hidden_prices?(company) || pricing.inventory_pricing.public_prices_shown?

    marked_up_price(v, company)
  end

  def public_price_for(company)
    (@public_prices ||= {})[company.id] ||= Websites::PublicPrice.new(company)
  end

  # The marked-up price whatever the dealer shows buyers. Retail only.
  def marked_up_price(v, company)
    @home_pricing ||= {}
    @home_pricing[company.id] ||= Truebuild::HomePricing.new(
      company, inventory_pricing: public_price_for(company).inventory_pricing
    )
    amount = @home_pricing[company.id].marked_up_amount(v)
    amount.to_f.positive? ? amount.to_f.round(2) : nil
  rescue StandardError => e
    Rails.logger.warn("[MetaCatalog] marked-up price for #{v.id}: #{e.class} #{e.message}")
    nil
  end

  # Held back for want of a price that the markup works out, but that the
  # dealer keeps from buyers.
  def hidden_marked_up_price?(v, company)
    return false if send_hidden_prices?(company)

    marked_up_price(v, company).present?
  end

  def send_hidden_prices?(company)
    @send_hidden_prices ||= {}
    return @send_hidden_prices[company.id] if @send_hidden_prices.key?(company.id)

    @send_hidden_prices[company.id] = settings_for(company)['send_hidden_prices'] == true
  end

  # Where the dealer has chosen not to show prices to buyers.
  #   company    company-wide pricing is off
  #   truebuild  TrueBuild "What buyers see" hides prices
  #   website    a website has "Show asking prices" off
  def prices_hidden_reasons(company)
    @prices_hidden_reasons ||= begin
      reasons = []
      reasons << 'company' if company.try(:show_pricing) == false
      reasons << 'truebuild' if DealerCatalogTerm.effective(company, nil).price_display == 'hidden'
      sites = company.websites.where(is_deleted: [false, nil])
      reasons << 'website' if sites.any? { |w| !Websites::InventorySettings.new(w).show_prices? }
      reasons
    end
  end

  def format_price(price)
    return nil if price.blank?
    amount = BigDecimal(price.to_s).to_s('F')
    # Meta expects "AMOUNT CURRENCY" with 2 decimals (".00 USD" per spec).
    rounded = format('%.2f', amount.to_f)
    "#{rounded} USD"
  end

  # Where an ad click lands.
  #
  # Every home used to point at the same bare enquiry form, so someone who
  # clicked a specific home arrived somewhere that never mentioned it. A home
  # has its own public page carrying its photos, specs and a lead form, which
  # is the destination a catalog item is supposed to have.
  #
  # Falls back to the enquiry form when the tenant has public inventory switched
  # off, because the page would answer 403 and the click would be wasted.
  def item_link(company, vehicle, form)
    origin = app_origin

    if origin.present? && company.public_inventory_enabled && company.public_inventory_token.present?
      extra = { 'token' => company.public_inventory_token, 'company_id' => company.id.to_s }
      # The form rides along so the page shows it inline rather than making the
      # buyer hunt for a way to get in touch.
      extra['lead_form_id'] = form.id.to_s if form

      return tagged_link("#{origin}/public/inventory/#{vehicle.id}", vehicle, extra)
    end

    tagged_link(form&.public_url, vehicle)
  end

  # Same chain IntakeForm#public_url uses, so a home page and an enquiry form
  # are always served from the same host.
  def app_origin
    ENV['APP_URL'].presence || ENV['FRONTEND_URL'].presence
  end

  # The form shown under a home on the landing page.
  #
  # A dealer's pick wins. Choosing automatically is a reasonable default and a
  # poor decision to be stuck with: the resolver only reads a form's name, so a
  # form called "Contact Us" that asks for nothing but a first name beats a
  # well-built one named for a campaign, and the dealer gets leads they cannot
  # reply to.
  def default_intake_form(company)
    configured = configured_lead_form(company)
    return configured if configured

    Websites::DefaultLeadForm.for(company)
  rescue StandardError
    nil
  end

  # Falls through to the automatic choice if the chosen form has since been
  # deleted or deactivated, rather than leaving items with no link at all.
  def configured_lead_form(company)
    id = settings_for(company)['lead_form_id']
    return nil if id.blank?

    company.intake_forms.where(is_active: true).find_by(id: id)
  end

  def tagged_link(base_url, v, extra = {})
    return nil if base_url.blank?

    uri = URI.parse(base_url)
    existing = URI.decode_www_form(uri.query.to_s).to_h
    merged = existing.merge(extra).merge(
      'utm_source'   => 'facebook',
      'utm_medium'   => DEFAULT_MEDIUM,
      'utm_campaign' => DEFAULT_CAMPAIGN,
      'utm_term'     => v.try(:vin).presence || v.try(:stock_number).presence || "unit-#{v.id}"
    ).reject { |_, val| val.to_s.blank? }
    uri.query = URI.encode_www_form(merged)
    uri.to_s
  rescue URI::InvalidURIError
    nil
  end

  # The home's own photos, else the builder's photos of the catalog model it
  # is linked to, the same fallback its website card uses. Every URL leaves
  # absolute: Meta fetches the image itself, and an upload saved as a bare
  # "/uploads/..." path is a URL it cannot resolve.
  def all_image_urls(v)
    own = []
    own << v.photo_url if v.respond_to?(:photo_url) && v.photo_url.present?
    Array(v.try(:images)).each do |img|
      url = img.is_a?(Hash) ? (img['url'] || img[:url]) : img
      own << url if url.present?
    end
    urls = own.map { |u| absolute_image_url(u) }.compact.uniq
    return urls if urls.any?

    media = v.catalog_plan_variant_id ? (v.catalog_plan_variant&.shown_media || {}) : {}
    (Array(media['photos']).map { |p| p.is_a?(Hash) ? p['url'] : p } + Array(media['elevations']))
      .map { |u| absolute_image_url(u) }.compact.uniq
  end

  def absolute_image_url(url)
    url = url.to_s.strip
    return nil if url.blank?
    return url if url.match?(%r{\Ahttps?://}i)
    return "https:#{url}" if url.start_with?('//')
    return nil unless url.start_with?('/')

    # Uploads are served (redirected to S3) by this API.
    base = ENV['API_BASE_URL'].presence || request.base_url
    "#{base.to_s.chomp('/')}#{url}"
  end

  def custom_label_0(v)
    date_in_stock = v.try(:date_in_stock) || v.try(:created_at)
    return 'new_arrival' if date_in_stock.present? && date_in_stock >= 30.days.ago
    'established'
  end

  def custom_label_1(bedrooms)
    bedrooms.present? ? "#{bedrooms}br" : nil
  end

  def custom_label_2(price)
    return nil if price.blank?
    cents = BigDecimal(price.to_s)
    return 'under_80k'    if cents < 80_000
    return '80k_to_100k'  if cents < 100_000
    return '100k_to_150k' if cents < 150_000
    '150k_plus'
  end

  # The rooftop, so a dealer can build a product set per location in Commerce
  # Manager and run a campaign against one store. Read the location itself
  # rather than location_city, which is populated on almost no home.
  def custom_label_3(v)
    name = v.location&.name.presence || v.try(:location_city).to_s
    slug = name.to_s.strip.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/^_|_$/, '')
    slug.presence
  end
end

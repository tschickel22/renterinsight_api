# frozen_string_literal: true

# Public::InventoryController - Public vehicle catalog API
# Authentication: Token-based (public_inventory_token) - no user authentication required
# 
# Endpoints:
# - GET /public/inventory - List vehicles with filtering/pagination
# - GET /public/inventory/:id - Single vehicle details
# - GET /public/inventory/filters - Available filter options
#
# Usage:
# - Token passed via params[:token] or X-Inventory-Token header
# - Optional website_id/location_id for context-specific branding
class Public::InventoryController < ApplicationController
  include TruebuildReach
  skip_before_action :authenticate, raise: false  # Public endpoint - no user auth
  skip_before_action :set_company_scope, raise: false  # Company determined by token
  skip_before_action :set_current_attributes, raise: false  # No user context
  
  before_action :authenticate_inventory_token
  before_action :check_public_inventory_enabled
  before_action :set_vehicle, only: [:show]
  
  # GET /public/inventory
  # List all available vehicles with filtering, sorting, and pagination
  #
  # Params:
  # - token (required): Public inventory token
  # - website_id (optional): For website-specific branding
  # - location_id (optional): Filter by location + location branding
  # - statuses (optional): Comma-separated list of statuses to show (e.g., 'available,available_to_order')
  # - min_price, max_price: Price range filtering
  # - bedrooms, bathrooms: Manufactured home filters
  # - make, model, year: Vehicle filters
  # - listing_type: 'rv' or 'manufactured_home'
  # - source_filter: Listing Source scope. One of:
  #     'dealer_preferred' (recommended for public catalog) — manufacturer originals
  #        EXCEPT those the dealer has cloned/edited; plus the dealer's clones.
  #        Prevents showing the same home twice.
  #     'dealer_only'      — clones + manual entries only (hides untouched feed)
  #     'all'              — no scope applied (default if param omitted)
  # - square_feet_min, square_feet_max: Square footage range
  # - search: Search across inventory_id, make, model, description
  # - sort_by: Field to sort by (default: created_at)
  # - sort_order: 'asc' or 'desc' (default: desc)
  # - in_stock_first: 'true' puts In Stock homes (status available) ahead of
  #   every other status, whatever sort_by the visitor picks
  # - page: Page number (default: 1)
  # - per_page: Items per page (default: company.items_per_page or 12, max: 50)
  def index
    # Base query - use statuses from params or fallback to company's public_statuses
    statuses = requested_statuses
    
    @vehicles = @company.vehicles.includes(:catalog_plan_variant)
                       .where(status: statuses)
                       .where(is_deleted: [false, nil])
    # Homes this site hides (Edit Website, Inventory) never leave the API.
    @vehicles = site_inventory.visible(@vehicles) if site_inventory
    
    # Location filtering
    if params[:location_id].present?
      @vehicles = @vehicles.where(location_id: params[:location_id])
    end
    
    # Price filtering (prices stored as decimal dollars, not cents). A site with
    # asking prices off has no price filter: most of its homes carry no price,
    # so a limit found nothing (Easy Homesource, 2026-12-16: 1 of 280 homes
    # priced). Ignored here too, for a visitor's saved search or an old link.
    if prices_filterable? && params[:min_price].present?
      @vehicles = @vehicles.where('vehicles.sale_price >= ?', params[:min_price].to_f)
    end
    
    if prices_filterable? && params[:max_price].present?
      @vehicles = @vehicles.where('vehicles.sale_price <= ?', params[:max_price].to_f)
    end
    
    # Manufactured home filters (supports: "3" exact, "1,2" IN list, "4+" minimum)
    if params[:bedrooms].present?
      bed_val = params[:bedrooms].to_s.strip
      if bed_val.end_with?('+')
        @vehicles = @vehicles.where('vehicles.bedrooms >= ?', bed_val.chomp('+').to_i)
      elsif bed_val.include?(',')
        @vehicles = @vehicles.where(bedrooms: bed_val.split(',').map(&:to_i))
      else
        @vehicles = @vehicles.where(bedrooms: bed_val)
      end
    end
    
    if params[:bathrooms].present?
      @vehicles = @vehicles.where(bathrooms: params[:bathrooms])
    end
    
    if params[:square_feet_min].present?
      @vehicles = @vehicles.where('vehicles.square_feet >= ?', params[:square_feet_min])
    end
    
    if params[:square_feet_max].present?
      @vehicles = @vehicles.where('vehicles.square_feet <= ?', params[:square_feet_max])
    end
    
    # Sections filter. Homes whose record leaves sections blank are placed by
    # their home type, width or model number (HomeSections), or a site's
    # Single-Section link missed every home a feed sent with only a width.
    if params[:sections].present?
      # Interpolated as an integer: the rule's regex holds "?", which a bind would take.
      @vehicles = @vehicles.where(Arel.sql("(#{HomeSections::SQL}) = #{params[:sections].to_i}"))
    end
    
    # Condition filter
    if params[:condition].present?
      @vehicles = @vehicles.where(condition: params[:condition])
    end
    
    # Homes you can walk through.
    #
    # A 3D tour is among the most persuasive things on a listing and there was
    # no way for a shopper to ask for one. Matches any of the three columns,
    # since which is populated depends on how the home was imported: measured on
    # the development database, 207 of 848 homes have a tour and 124 of those
    # carry a Matterport link.
    if ActiveModel::Type::Boolean.new.cast(params[:has_3d_tour])
      @vehicles = @vehicles.where(
        "COALESCE(NULLIF(vehicles.matterport_url, ''), NULLIF(vehicles.virtual_tour_url, ''), " \
        "NULLIF(vehicles.virtual_tour, '')) IS NOT NULL"
      )
    end

    # Photographed homes only.
    #
    # Demo previews ask for this: a prospect judging our work reads a grid of
    # grey placeholder cards as our design failing, not as gaps in that lot's
    # photography. Filtered here rather than in the browser so the total and
    # the page count stay honest , dropping rows client-side would show "12 of
    # 40" and paginate over homes that were never displayed.
    #
    # images is a json column, so json_array_length rather than the jsonb form.
    # COALESCE covers rows written before the default existed, where it is NULL.
    if ActiveModel::Type::Boolean.new.cast(params[:has_images])
      # json_typeof guards the length call: json_array_length raises on a row
      # whose images somehow holds an object or a bare string, which would 500
      # the whole listing rather than skip one bad home.
      @vehicles = @vehicles.where(
        "json_typeof(COALESCE(vehicles.images, '[]'::json)) = 'array' " \
        "AND json_array_length(COALESCE(vehicles.images, '[]'::json)) > 0"
      )
    end

    # Vehicle filters
    @vehicles = where_make(@vehicles, params[:make]) if params[:make].present?
    # The series (Northern, 2026-12-14: Clayton Lewistown's Gem and Independence side by side).
    @vehicles = @vehicles.by_series(params[:series]) if params[:series].present?
    @vehicles = @vehicles.where(model: params[:model]) if params[:model].present?
    @vehicles = @vehicles.where(year: params[:year]) if params[:year].present?
    @vehicles = apply_listing_type(@vehicles, params[:listing_type])

    # HUD, modular, park model. A block can lock a page to some (a dealer's
    # Modular page) and a visitor can narrow within that, so both arrive and
    # both must hold. "MOD" also matches a home built either way.
    @vehicles = apply_building_code_filters(@vehicles)

    # Listing Source scope (Share & Embed / public catalog).
    # Mirrors the same scope names used by api/v1/vehicles_controller#index.
    # 'all' or blank → no-op (return everything that matched the other filters).
    @vehicles = apply_source_filter(@vehicles, params[:source_filter])
    
    # Search across multiple fields
    if params[:search].present?
      search_term = "%#{params[:search]}%"
      @vehicles = @vehicles.where(
        "vehicles.inventory_id ILIKE ? OR vehicles.make ILIKE ? OR vehicles.model ILIKE ? OR vehicles.description ILIKE ?",
        search_term, search_term, search_term, search_term
      )
    end

    # Homes a buyer can design (TrueBuild): not built yet and linked to a model.
    # Counted after every other filter, so the "Design your own" pill says how
    # many of the homes found can be designed. Northern (2026-12-14): Gem
    # Series found 6 homes and the pill still said 32, the whole lot's count.
    designable_count = truebuild_reachable? ? Truebuild::BuyerCatalog.designable_homes(@company, @vehicles).count : 0
    if ActiveModel::Type::Boolean.new.cast(params[:designable])
      @vehicles = truebuild_reachable? ? Truebuild::BuyerCatalog.designable_homes(@company, @vehicles) : @vehicles.none
    end

    # Sorting
    sort_by = params[:sort_by] || 'created_at'
    sort_order = params[:sort_order]&.downcase == 'asc' ? :asc : :desc
    
    # Validate sort_by to prevent SQL injection
    allowed_sort_fields = %w[created_at sale_price year make model mileage square_feet bedrooms bathrooms sections]
    sort_by = 'created_at' unless allowed_sort_fields.include?(sort_by)
    # Ordering by a price the site keeps hidden would give it away.
    sort_by = 'created_at' if sort_by == 'sale_price' && !prices_filterable?
    
    @vehicles = @vehicles.order(*public_sort_order(sort_by, sort_order))
    
    # Pagination
    page = (params[:page] || 1).to_i
    default_per_page = get_items_per_page
    per_page = (params[:per_page] || default_per_page).to_i
    per_page = [per_page, 50].min  # Cap at 50 items
    
    total_count = @vehicles.count
    total_pages = (total_count.to_f / per_page).ceil
    
    @vehicles = @vehicles.offset((page - 1) * per_page).limit(per_page)
    load_design_flags(@vehicles)
    
    # Get branding (Location → Company → Platform hierarchy)
    location = params[:location_id].present? ? @company.locations.find_by(id: params[:location_id]) : nil
    branding = resolve_branding(location)
    
    render json: {
      items: @vehicles.map { |v| vehicle_list_json(v) },
      meta: {
        total: total_count,
        designable_count: designable_count,
        prices_shown: prices_filterable?,
        page: page,
        per_page: per_page,
        total_pages: total_pages,
        company: {
          id: @company.id,
          name: @company.name
        },
        branding: branding,
        champion_disclaimer: ChampionDisclaimer.for_company(@company, vehicle_scope: @vehicles)
      }
    }
  end
  
  # GET /public/inventory/featured
  # A website's hand-picked Featured Homes, in the order the dealer chose,
  # with the site's own title and description (blank falls back to the
  # inventory description). Homes no longer for sale drop off on their own.
  #
  # A site with nothing picked yet (a fresh template, a demo) gets the newest
  # homes instead, so the section is never empty; meta.source says which.
  #
  # Params:
  # - token (required), website_id (required for picks)
  # - statuses (optional): as for index
  # - limit (optional): newest-homes fallback count (default 6, max 24)
  def featured
    statuses = requested_statuses
    website = params[:website_id].present? ? @company.websites.find_by(id: params[:website_id]) : nil

    picks = if website
              website.featured_homes.includes(vehicle: :catalog_plan_variant).select do |f|
                statuses.include?(f.vehicle.status) && !f.vehicle.is_deleted &&
                  !site_inventory&.hidden?(f.vehicle)
              end
            else
              []
            end

    if picks.any?
      picks = WebsiteFeaturedHome.rotate(picks, website.featured_homes_settings)
      vehicles = picks.map(&:vehicle)
      source = 'picked'
    else
      limit = (params[:limit] || 6).to_i.clamp(1, 24)
      newest = @company.vehicles.includes(:catalog_plan_variant)
                        .where(status: statuses, is_deleted: [false, nil])
      newest = site_inventory.visible(newest) if site_inventory
      vehicles = newest.order(created_at: :desc).limit(limit).to_a
      source = 'newest'
    end

    load_design_flags(vehicles)
    by_vehicle = picks.index_by(&:vehicle_id)

    items = vehicles.map do |vehicle|
      pick = by_vehicle[vehicle.id]
      vehicle_list_json(vehicle).merge(
        featured_title: pick&.display_title || [vehicle.year, vehicle.make, vehicle.model].compact.join(' '),
        featured_description: pick ? pick.display_description : vehicle.description,
        # Only when the dealer turned on this home's sale for the site and the
        # sale is running today. Shown even on a site with pricing hidden: the
        # switch on this one home is the dealer saying to show it.
        featured_sale: (pick&.show_sale ? WebsiteFeaturedHome.sale_json(vehicle, pricing: public_price.inventory_pricing) : nil)
      )
    end

    render json: { items: items, meta: { source: source, total: items.size } }
  end

  # GET /public/inventory/:id
  # Get detailed information for a single vehicle
  #
  # Params:
  # - token (required): Public inventory token
  # - website_id (optional): For website-specific branding
  # - location_id (optional): For location-specific branding
  def show
    # Get branding (Location → Company → Platform hierarchy)
    location = @vehicle.location || 
               (params[:location_id].present? ? @company.locations.find_by(id: params[:location_id]) : nil)
    branding = resolve_branding(location)
    
    # Contact location resolution:
    # 1. contact_location_id param (from embed config URL) → use that specific location
    # 2. Saved embed config (fallback when no param) → check company's saved settings
    # 3. vehicle's own location → use that
    # 4. Corporate location fallback
    contact_location = if params[:contact_location_id].present?
      @company.locations.find_by(id: params[:contact_location_id], is_deleted: [false, nil])
    else
      # Check saved embed config for contact location preference
      saved_config = Setting.get('Company', @company.id, 'embed_inventory_config') rescue nil
      if saved_config.is_a?(Hash)
        mode = saved_config['contactLocationMode'] || saved_config['contact_location_mode'] || 'vehicle'
        case mode
        when 'specific'
          loc_id = saved_config['contactLocationId'] || saved_config['contact_location_id']
          @company.locations.find_by(id: loc_id, is_deleted: [false, nil]) if loc_id.present?
        when 'corporate'
          @company.locations.where(is_deleted: [false, nil], active: true, is_corporate: true).first
        else
          nil # 'vehicle' mode — fall through to vehicle's location below
        end
      end
    end
    contact_location ||= @vehicle.location
    contact_location ||= @company.locations.where(is_deleted: [false, nil], active: true, is_corporate: true).first
    contact_location ||= @company.locations.where(is_deleted: [false, nil], active: true).order(:created_at).first
    
    company_data = contact_details(contact_location)

    # On a demo, the dealer whose brand is on the page, not the lot lending the
    # homes. A demo borrows a real lot so a design can be shown with real stock
    # in it; the lot's address came with them, so a prospect in North Carolina
    # read an Indiana address under every home, directly above their own in the
    # footer. Nothing here is new to the caller: it is the same brand and
    # contact the demo already renders.
    company_data = demo_company_data || company_data
    
    render json: {
      vehicle: vehicle_detail_json(@vehicle),
      company: company_data,
      branding: branding,
      champion_disclaimer: @vehicle.source == 'champion_ims' ? ChampionDisclaimer.for_company(@company) : { show: false },
      truebuild: truebuild_for(@vehicle)
    }
  end
  
  # GET /public/inventory/filters
  # Get available filter options (makes, models, years, locations, price ranges)
  #
  # Params:
  # - token (required): Public inventory token
  # - statuses (optional): Comma-separated statuses to scope filter options
  # - listing_type (optional): Comma-separated listing types to scope filter options
  # - source_filter (optional): Same scope as #index — keeps filter options aligned
  #     with what the catalog will actually display.
  def filters
    # Passed statuses (limited to what the dealer has published), otherwise the company defaults
    statuses = requested_statuses
    
    vehicles = @company.vehicles
                      .where(status: statuses)
                      .where(is_deleted: [false, nil])
    vehicles = site_inventory.visible(vehicles) if site_inventory
    
    # Apply listing type filter if provided (so filter options match visible vehicles)
    vehicles = apply_listing_type(vehicles, params[:listing_type])

    # Keep filter options in sync with what the catalog index will return for
    # the same source scope — otherwise users could see a make/year option that
    # produces zero results once selected.
    vehicles = apply_source_filter(vehicles, params[:source_filter])

    # A block locked to some codes offers only those homes' other options.
    vehicles = apply_building_code_filters(vehicles, only: :block)
    
    # Get unique values for filters
    makes = vehicles.where.not(make: [nil, '']).distinct.pluck(:make).compact.sort
    series = Vehicle.series_names(vehicles)
    models = vehicles.where.not(model: [nil, '']).distinct.pluck(:model).compact.sort
    years = vehicles.where.not(year: nil).distinct.pluck(:year).compact.sort.reverse
    types = vehicles.where.not(listing_type: [nil, '']).distinct.pluck(:listing_type).compact
    conditions = vehicles.where.not(condition: [nil, '']).distinct.pluck(:condition).compact.sort
    
    # Manufactured home specific options
    bedrooms = vehicles.where.not(bedrooms: nil).distinct.pluck(:bedrooms).compact.sort
    bathrooms = vehicles.where.not(bathrooms: nil).distinct.pluck(:bathrooms).compact.sort
    sections = vehicles.distinct.pluck(Arel.sql(HomeSections::SQL)).compact.sort
    building_codes = vehicles.where.not(building_code: nil).group(:building_code).count
                             .sort_by { |code, _| BuildingCode::ALL.index(code) || 99 }
                             .map { |code, count| { value: code, label: BuildingCode.label(code), count: count } }
    
    # Square footage range
    sqft_values = vehicles.where.not(square_feet: nil).pluck(:square_feet).compact.map(&:to_i)
    sqft_range = if sqft_values.any?
      { min: sqft_values.min, max: sqft_values.max }
    else
      { min: 0, max: 0 }
    end
    
    # Models grouped by make (for cascading dropdowns)
    models_by_make = {}
    vehicles.where.not(make: [nil, '']).where.not(model: [nil, '']).distinct.pluck(:make, :model).each do |make, model|
      models_by_make[make] ||= []
      models_by_make[make] << model unless models_by_make[make].include?(model)
    end
    models_by_make.each { |k, v| models_by_make[k] = v.sort }
    
    # Location filter options
    location_ids = vehicles.where.not(location_id: nil).distinct.pluck(:location_id)
    locations = @company.locations.where(id: location_ids).map do |loc|
      {
        id: loc.id,
        name: loc.name,
        city: loc.city,
        state: loc.state
      }
    end
    
    # Price range (prices stored as decimal dollars, not cents)
    prices = vehicles.where.not(sale_price: nil).pluck(:sale_price).map(&:to_f)
    price_range = if prices.any?
      {
        min: prices.min.round(2),
        max: prices.max.round(2)
      }
    else
      { min: 0, max: 0 }
    end
    
    render json: {
      # Homes a buyer can design (TrueBuild), so the filter shows only when there are some.
      designable_count: truebuild_reachable? ? Truebuild::BuyerCatalog.designable_homes(@company, vehicles).count : 0,
      makes: makes,
      series: series,
      models: models,
      models_by_make: models_by_make,
      years: years,
      types: types,
      conditions: conditions,
      bedrooms: bedrooms,
      bathrooms: bathrooms,
      sections: sections,
      building_codes: building_codes,
      locations: locations,
      price_range: prices_filterable? ? price_range : { min: 0, max: 0 },
      prices_shown: prices_filterable?,
      sqft_range: sqft_range,
      total_count: vehicles.count
    }
  end
  
  private

  # The ORDER BY for the public listing.
  #
  # in_stock_first: a dealer's lot is a few homes on the ground among many to
  # order (Coastal Breeze, 2026-12-07: 7 In Stock among 199 to order), and the
  # ones a buyer can move into now belong at the top whatever the visitor sorts
  # by. "In stock" is the available status; its label is the dealer's to rename.
  #
  # NULLS LAST: Postgres puts NULL first in a descending sort, so "Largest
  # first" opened with the 11 homes nobody had measured.
  #
  # The id tiebreak keeps pages stable: without it, homes sharing a size can
  # swap between page 1 and page 2 and one is shown twice, another never.
  #
  # sort_by is checked against allowed_sort_fields before it reaches here.
  def public_sort_order(sort_by, sort_order)
    direction = sort_order == :asc ? 'ASC' : 'DESC'
    order = []
    if ActiveModel::Type::Boolean.new.cast(params[:in_stock_first])
      order << Arel.sql("CASE WHEN vehicles.status IN ('available', 'repo') THEN 0 ELSE 1 END")
    end
    order << Arel.sql("vehicles.#{sort_by} #{direction} NULLS LAST")
    order << Arel.sql('vehicles.id ASC')
    order
  end

  CONDITION_VALUES = {
    'new' => %w[new],
    'used' => %w[used pre-owned pre_owned preowned certified],
  }.freeze

  # The block editor's "Listing types" offers New and Pre-Owned, which are a
  # home's condition, while listing_type holds rv / manufactured_home. Ticking
  # New sent listing_type=new and the page found no homes at all. Each value
  # is read for what it is, case-insensitively (inventory holds both "new" and
  # "New"), and several can be sent at once.
  def apply_listing_type(scope, raw)
    values = raw.to_s.split(',').map { |v| v.strip.downcase }.reject(&:blank?)
    return scope if values.empty?

    types = values & Vehicle::TYPES
    conditions = values.flat_map { |v| CONDITION_VALUES[v.tr(' ', '_').sub('pre_owned', 'used')] || [] }.uniq
    scope = scope.where(listing_type: types) if types.any?
    scope = scope.where('LOWER(vehicles.condition) IN (?)', conditions) if conditions.any?
    scope
  end

  # The brand a shared demo is wearing, when the request names one.
  #
  # Proven by the demo's own preview token rather than asserted: only a platform
  # admin can create one and it can be withdrawn, so this cannot be used to put
  # arbitrary contact details on a dealer's real listings.
  def demo_company_data
    token = params[:demo_token].presence
    return nil if token.blank?

    profile = SiteContentProfile.find_by(preview_token: token)
    return nil unless profile&.shareable?

    brand = profile.profile.to_h['brand'].to_h
    contact = profile.profile.to_h['contact'].to_h
    name = brand['name'].presence || profile.display_name
    address = contact['address'].presence
    return nil if name.blank? && address.blank?

    {
      name: name,
      phone: contact['phone'].presence,
      email: contact['email'].presence,
      # Scans produce one address line, not the parts, so it travels whole and
      # the city/state/zip stay empty rather than being guessed at.
      address: address,
      city: nil,
      state: nil,
      zip: nil,
      full_address: address,
      location_name: nil
    }
  end

  # Apply Listing Source scope. Mirrors api/v1/vehicles_controller#index.
  # Unknown / blank / 'all' values are a no-op so the public catalog stays
  # backwards-compatible with existing embeds that don't pass the param.
  # The public catalog only exposes a subset of the model scopes since
  # 'originals_only' and 'synced_only' don't make sense for end customers.
  # building_codes is the block's lock, building_code the visitor's pick.
  # Each is comma-separated; a home must satisfy both.
  def apply_building_code_filters(scope, only: nil)
    keys = only == :block ? %i[building_codes] : %i[building_codes building_code]
    keys.reduce(scope) do |rel, key|
      params[key].present? ? rel.with_building_code(params[key].to_s.split(',')) : rel
    end
  end

  # A make from a link matches the make as stored or its first word: a dealer's
  # logo links to /floor-plans?make=Skyline and the feed stores "Skyline Homes".
  def where_make(scope, make)
    make = make.to_s.strip
    scope.where('LOWER(vehicles.make) = LOWER(?) OR vehicles.make ILIKE ?', make,
                "#{ActiveRecord::Base.sanitize_sql_like(make)} %")
  end

  def apply_source_filter(scope, value)
    case value.to_s
    when 'dealer_preferred' then scope.dealer_preferred
    when 'dealer_only'      then scope.dealer_only
    when 'originals_only'   then scope.originals_only  # supported for symmetry
    when 'synced_only'      then scope.synced_only     # supported for symmetry
    else                          scope                # 'all' or blank → no-op
    end
  end
  
  # Authenticate using public_inventory_token
  # Token can be in params[:token] or X-Inventory-Token header
  # Whether this home can be designed here; on the dealer's own website
  # without the add-on, where to design it instead (its DealerTide page).
  def truebuild_for(vehicle)
    designable = Truebuild::BuyerCatalog.designable_home?(@company, vehicle)
    if designable && truebuild_reachable?
      # On the dealer's own website, the hosted designer to link to as well.
      return dealertide_site_request? ? { available: true } : { available: true, design_url: Truebuild::DesignLink.url(@company, vehicle) }
    end

    { available: false, design_url: (truebuild_site_url(vehicle) if designable) }.compact
  end

  # Which of these homes open the designer, and which show finishes on their
  # photos, for a badge on the card. Off the DealerTide site without the
  # add-on, none (TruebuildReach). vehicle_list_json reads both.
  def load_design_flags(vehicles)
    @designable_ids = if truebuild_reachable?
                        Truebuild::BuyerCatalog.designable_homes(@company, @company.vehicles.where(id: vehicles.map(&:id))).pluck(:id).to_set
                      else
                        Set.new
                      end
    @trueview_variant_ids = Truebuild::ModelList.trueview_ready(vehicles.select { |v| @designable_ids.include?(v.id) }.map(&:catalog_plan_variant_id).uniq)
  end

  def authenticate_inventory_token
    token = params[:token] || request.headers['X-Inventory-Token']
    
    if token.blank?
      render json: { error: 'Missing inventory token' }, status: :unauthorized
      return
    end
    
    @company = Company.find_by(public_inventory_token: token)
    
    unless @company
      render json: { error: 'Invalid inventory token' }, status: :unauthorized
      return
    end
  end
  
  # Check if public inventory is enabled for this company
  def check_public_inventory_enabled
    unless @company.public_inventory_enabled
      render json: { error: 'Public inventory access is disabled' }, status: :forbidden
      return
    end
  end
  
  # Find vehicle by ID and verify it's available for public viewing
  def set_vehicle
    @vehicle = @company.vehicles.find_by(id: params[:id])
    
    unless @vehicle
      render json: { error: 'Vehicle not found' }, status: :not_found
      return
    end
    
    # Check if vehicle was deleted
    if @vehicle.is_deleted
      render json: { error: 'Vehicle no longer available' }, status: :gone
      return
    end
    
    # Check if vehicle status is in allowed statuses
    # Accept statuses from params (block-configured, limited to what the dealer
    # has published) or fall back to company defaults
    statuses = requested_statuses
    
    unless statuses.include?(@vehicle.status)
      render json: { error: 'Vehicle not available for public viewing' }, status: :forbidden
      return
    end

    # Hidden from this site (Edit Website, Inventory): as if it were not there.
    if site_inventory&.hidden?(@vehicle)
      render json: { error: 'Vehicle not found' }, status: :not_found
      return
    end
  end
  
  # Homes for sale. Every template, the public inventory page and the payment
  # calculator ask for these, and the company defaults include both, so they
  # are always allowed.
  ALWAYS_PUBLIC_STATUSES = %w[available repo available_to_order].freeze

  # The statuses a request may see.
  #
  # The token is in every public home link, so anyone holding one could pass
  # statuses=sold,pending,reserved and list homes the dealer never published.
  # A caller may now only ask for a status the dealer has put on show
  # somewhere: the company public statuses, a status ticked on a block of one
  # of their website pages, or a status in their saved inventory embed. Anything
  # else is dropped from the request, not answered with an error, so a stale
  # embed shows fewer homes rather than breaking.
  # In Stock ('available') always brings repos with it (Vehicle.with_in_stock).
  def requested_statuses
    Vehicle.with_in_stock(requested_statuses_as_asked)
  end

  def requested_statuses_as_asked
    return get_public_statuses if params[:statuses].blank?

    requested = params[:statuses].to_s.split(',').map(&:strip).reject(&:blank?).uniq
    allowed = ALWAYS_PUBLIC_STATUSES | get_public_statuses.map(&:to_s)
    # Only walk the dealer's pages when the cheap list does not already cover it.
    allowed |= dealer_published_statuses unless (requested - allowed).empty?

    dropped = requested - allowed
    if dropped.any?
      Rails.logger.info(
        "[Public::Inventory] dropped statuses #{dropped.join(',')} for company #{@company.id} " \
        "(#{action_name}, referer #{request.referer.to_s.truncate(120)})"
      )
    end

    requested & allowed
  end

  # Statuses the dealer chose on their website blocks or saved embed.
  def dealer_published_statuses
    found = []

    pages = WebsitePage.joins(:website)
                       .where(websites: { company_id: @company.id, is_deleted: [false, nil] })
                       .where(is_deleted: [false, nil])
    pages.pluck(:blocks).each { |blocks| collect_statuses(blocks, found) }

    embed = Setting.get('Company', @company.id, 'embed_inventory_config') rescue nil
    collect_statuses(embed, found) if embed.is_a?(Hash)

    found.map(&:to_s).map(&:strip).reject(&:blank?).uniq
  end

  # Block content nests (sections, columns), so look for a statuses key at any
  # depth. Stored as an array or as a comma-separated string.
  def collect_statuses(node, found)
    case node
    when Hash
      node.each do |key, value|
        if key.to_s == 'statuses'
          found.concat(value.is_a?(String) ? value.split(',') : Array(value).select { |v| v.is_a?(String) })
        else
          collect_statuses(value, found)
        end
      end
    when Array
      node.each { |child| collect_statuses(child, found) }
    end
  end

  # Get public statuses as array, handling different storage formats
  def get_public_statuses
    statuses = @company.public_statuses
    
    # Handle nil - default to ['available']
    return ['available'] if statuses.nil?
    
    # Handle string (JSON string)
    if statuses.is_a?(String)
      begin
        parsed = JSON.parse(statuses)
        return parsed.is_a?(Array) ? parsed : [statuses]
      rescue JSON::ParserError
        return [statuses]
      end
    end
    
    # Handle array
    return statuses if statuses.is_a?(Array)
    
    # Fallback
    ['available']
  end
  
  # Get items per page setting, handling different storage formats
  def get_items_per_page
    per_page = @company.items_per_page
    return 12 if per_page.nil?
    
    per_page.is_a?(Integer) ? per_page : per_page.to_i
  rescue
    12
  end
  
  # Get boolean setting from JSONB store
  def get_boolean_setting(setting_name, default = true)
    value = @company.public_send(setting_name)
    return default if value.nil?
    
    # Handle string "true"/"false"
    return true if value.to_s.downcase == 'true'
    return false if value.to_s.downcase == 'false'
    
    # Handle boolean
    !!value
  rescue
    default
  end
  
  # Get string setting from JSONB store
  def get_string_setting(setting_name, default = nil)
    value = @company.public_send(setting_name)
    value.presence || default
  rescue
    default
  end
  
  # Format status label for display (convert underscores to title case)
  def format_status_label(status)
    (@status_names ||= InventoryStatusNames.new(@company)).for(status)
  end
  
  # Resolve branding with Location → Company → Platform hierarchy
  # How to reach the dealer about a home: the resolved location's details,
  # and the company's wherever the location has none. A dealer's homes often
  # sit on a location created with a name and nothing else (Easy Homesource's
  # "Corporate"), which left every printed sheet and enquiry panel with no
  # phone, email or address. The address is taken whole from one record or the
  # other, so a street never lands beside another record's city.
  def contact_details(location)
    address_from = location&.address_line1.present? ? location : @company
    {
      name: @company.name,
      phone: location&.phone.presence || @company.phone.presence,
      email: location&.email.presence || @company.email.presence,
      address: address_from.address_line1.presence,
      city: address_from.city.presence,
      state: address_from.state.presence,
      zip: address_from.zip_code.presence,
      full_address: [address_from.address_line1, address_from.address_line2, address_from.city,
                     address_from.state, address_from.zip_code].map(&:presence).compact.join(', ').presence,
      location_name: location&.name
    }
  end

  def resolve_branding(location = nil)
    # Start with platform defaults
    branding = {
      primary_color: '#3b82f6',    # Default blue
      secondary_color: '#9BA946',  # Default green
      logo_url: nil,
      company_name: @company.name
    }
    
    # Apply company branding if available (stored in branding_settings JSONB)
    if @company.branding_settings.present?
      settings = @company.branding_settings
      
      if settings['primaryColor'].present?
        branding[:primary_color] = settings['primaryColor']
      end
      
      if settings['secondaryColor'].present?
        branding[:secondary_color] = settings['secondaryColor']
      end
      
      if settings['logo'].present?
        branding[:logo_url] = settings['logo']
      end
    end
    
    # Apply location branding if location specified (highest priority)
    # Locations also use branding_settings JSONB column
    if location.present? && location.branding_settings.present?
      settings = location.branding_settings
      
      if settings['primaryColor'].present?
        branding[:primary_color] = settings['primaryColor']
      end
      
      if settings['secondaryColor'].present?
        branding[:secondary_color] = settings['secondaryColor']
      end
      
      if settings['logo'].present?
        branding[:logo_url] = settings['logo']
      end
    end
    
    branding
  end
  
  # The one link worth showing, in the order a dealer would choose it: a
  # Matterport walkthrough beats a generic 360 embed, which beats the legacy
  # column kept from an older import.
  def videos_for(vehicle)
    list = vehicle.try(:videos)
    list = JSON.parse(list) if list.is_a?(String)
    extra = Array(list).filter_map { |v| (v.is_a?(Hash) ? (v['url'] || v[:url]) : v).to_s.strip.presence }
    ([vehicle.video_url.to_s.strip.presence] + extra).compact.uniq
  rescue JSON::ParserError
    [vehicle.video_url.presence].compact
  end

  def tour_url_for(vehicle)
    [vehicle.matterport_url, vehicle.virtual_tour_url, vehicle.try(:virtual_tour),
     catalog_media(vehicle)['matterport_url']].find(&:present?)
  end

  # A home's own photos; a home linked to a catalog model and photographed by
  # nobody yet shows the manufacturer's photos of that model instead of a
  # blank card (Truebuild::ModelMedia).
  def display_image_urls(vehicle)
    own = extract_image_urls(vehicle.images)
    return own if own.any?

    media = catalog_media(vehicle)
    (Array(media['photos']).map { |p| p['url'] } + Array(media['elevations'])).compact.first(24)
  end

  def display_floor_plans(vehicle)
    own = extract_image_urls(vehicle.floor_plan_images)
    own.any? ? own : Array(catalog_media(vehicle)['floor_plans'])
  end

  def catalog_media(vehicle)
    vehicle.catalog_plan_variant_id ? (vehicle.catalog_plan_variant&.shown_media || {}) : {}
  end

  # Extract plain URL strings from images array
  # Images can be stored as [{"url"=>"https://..."}, ...] or ["https://...", ...]
  def extract_image_urls(images)
    return [] if images.blank?
    images.map { |img| img.is_a?(Hash) ? (img['url'] || img[:url]) : img }.compact
          .map { |url| url.to_s.sub(%r{\Ahttps?://api\.claytonhomes\.com/images/(?=https?://)}i, '') }
  end

  # Cached public custom field definitions (avoids N+1 on list endpoints)
  def public_custom_field_definitions
    @_public_cf_defs ||= begin
      return [] unless @company.present?
      @company.custom_fields
              .where(module: ['inventory', 'inventory_rv', 'inventory_mh'])
              .where(is_active: true)
              .where("visibility IN (?) OR visibility IS NULL", ['public', 'both'])
              .order(:section, :display_order, :created_at)
              .to_a
    end
  end

  # Get public custom fields for a specific vehicle
  def public_custom_fields_for(vehicle)
    fields = public_custom_field_definitions
    return [] if fields.empty?

    custom_values = vehicle.custom_field_values || {}

    fields.filter_map do |field|
      value = custom_values[field.field_key]
      next if value.nil? || (value.is_a?(String) && value.blank?)

      {
        key: field.field_key,
        label: field.label || field.name,
        type: field.field_type,
        value: value,
        section: field.section,
        options: field.options
      }
    end
  end

  # The DealerTide site asking (website_id), with its Inventory tab choices:
  # which homes it hides and whether it shows prices. Nil for an embed or the
  # dealer's own website, which keep the company-wide behavior.
  def site_inventory
    return @site_inventory if defined?(@site_inventory)

    @site_inventory = Websites::InventorySettings.for_request(@company, params[:website_id])
  end

  # A dealer can keep serial numbers off the web (Websites::InventorySettings).
  def serials_hidden?
    return @serials_hidden if defined?(@serials_hidden)

    @serials_hidden = Websites::InventorySettings.serials_hidden?(@company)
  end

  # Whether a visitor may filter and sort by price: false on a DealerTide site
  # with "Show asking prices" off. Featured homes held back on a site that
  # shows prices do not count; they are a few homes, and the rest are priced.
  def prices_filterable?
    public_price.prices_shown?
  end

  # What a buyer sees for a price here (Websites::PublicPrice).
  def public_price
    @public_price ||= Websites::PublicPrice.new(@company, site: site_inventory)
  end

  # The sale price to show, or nil: none set, or a special discount past its end date.
  def sale_price_for(vehicle)
    public_price.sale_price(vehicle)
  end

  # JSON for vehicle list view (lighter payload)
  def vehicle_list_json(vehicle)
    # Determine which price to display (prefer sale_price)
    # NOTE: Prices are stored as decimal dollars, not cents
    # A sale past its end date (backlog E72) is over here at once, even before
    # the hourly job turns it off: the home shows its base price.
    # A site with "Show asking prices" off sends no price at all (Featured
    # Homes sends a sale the dealer chose to show on its own: featured_sale).
    shown = public_price.prices_shown?
    sale = shown ? sale_price_for(vehicle) : nil
    display_price = shown ? public_price.price(vehicle) : nil
    
    {
      id: vehicle.id,
      inventory_id: vehicle.inventory_id,
      listing_type: vehicle.listing_type,
      location_id: vehicle.location_id,  # CRITICAL: For lead assignment
      status: vehicle.status,
      status_label: format_status_label(vehicle.status),
      
      # Basic info
      year: vehicle.year,
      make: vehicle.make,
      model: vehicle.model,
      trim: vehicle.trim,
      
      # Pricing - default to sale_price, fallback to rent_price
      price: display_price&.dig(:amount),
      price_type: display_price&.dig(:type),
      price_source: display_price&.dig(:source),
      sale_price: sale,
      # The base price, and the sale's last day so a site that copies the feed
      # can take the sale down on that date between pulls.
      base_price: (vehicle.msrp.to_f.round(2) if shown && vehicle.msrp.to_f.positive?),
      on_sale: sale.present? && vehicle.special_discount_enabled == true,
      # The price to cross out beside the sale price, while a sale runs.
      price_before_sale: (public_price.price_before_sale(vehicle) if sale),
      sale_ends_on: (vehicle.special_discount_ends_on&.iso8601 if sale && vehicle.special_discount_enabled),
      rent_price: (vehicle.rent_price&.to_f&.round(2) if shown),
      
      # Specifications
      mileage: vehicle.mileage,
      condition: vehicle.condition,
      
      # Manufactured home fields
      bedrooms: vehicle.bedrooms,
      bathrooms: vehicle.bathrooms,
      square_feet: vehicle.square_feet,
      sections: HomeSections.for(vehicle),
      # A home's size is quoted as width by length (28' x 60'); only the
      # second and third sections' widths were sent, so a sheet said "60' long".
      width: vehicle.width,
      building_code: vehicle.building_code,
      building_code_label: BuildingCode.label(vehicle.building_code),
      
      # RV fields
      rv_class: vehicle.rv_class,
      length: vehicle.length,
      weight: vehicle.weight,
      slideouts: vehicle.slideouts,
      
      # Location
      location_city: vehicle.location&.city,
      location_state: vehicle.location&.state,
      
      # Images (extract URL strings from hash objects if needed)
      primary_image_url: display_image_urls(vehicle).first,
      image_urls: display_image_urls(vehicle),
      floor_plan_images: display_floor_plans(vehicle),
      
      # Media flags for list view icons
      has_virtual_tour: vehicle.virtual_tour_url.present?,
      has_video: vehicle.video_url.present?,
      # A walkthrough, from whichever column holds it. Three exist on vehicles —
      # matterport_url, virtual_tour_url and the legacy virtual_tour — and the
      # Matterport one was never published, so a listing linked to a generic 360
      # embed when a full walkthrough was sitting on the record.
      has_3d_tour: tour_url_for(vehicle).present?,
      tour_url: tour_url_for(vehicle),
      
      # Timestamps
      created_at: vehicle.created_at,
      updated_at: vehicle.updated_at,
      
      # Custom fields (public visibility only)
      custom_fields: public_custom_fields_for(vehicle),

      # Total price (includes add-ons and discounts)
      total_home_price: (vehicle.total_home_price if shown),

      # Estimated monthly payment, from this company's own configured rate,
      # term and minimum down payment. The frontend Vehicle type has declared
      # monthly_payment for a while but nothing ever populated it, so no card
      # could show a payment.
      #
      # Principal and interest only — see Websites::CalculatorSettings.
      monthly_payment: estimated_monthly_payment(vehicle),

      # TrueBuild: the buyer can design this home (choose its options and
      # finishes), and see them on its photos when trueview is true.
      designable: @designable_ids.to_a.include?(vehicle.id),
      trueview: @designable_ids.to_a.include?(vehicle.id) && @trueview_variant_ids.to_a.include?(vehicle.catalog_plan_variant_id),
      # The dealer's own website (not a DealerTide site, which opens the
      # designer in the page): the hosted designer to link the button to.
      design_url: (Truebuild::DesignLink.url(@company, vehicle) if @designable_ids.to_a.include?(vehicle.id) && !dealertide_site_request?),

      # Sold with its lot (Land Management, Land + Home). The card shows it as
      # a land home, with the lot and the price of the two together.
      land_home: land_home_json(vehicle, shown),

      # Computed fields
      display_name: "#{vehicle.year} #{vehicle.make} #{vehicle.model}".strip,
      full_location: [vehicle.location_city, vehicle.location_state].compact.join(', '),
      identifier: vehicle.inventory_id || "ID-#{vehicle.id}"
    }
  end

  # The home's land + home package, when it has one on the website.
  #
  # A home sold with its lot was listed like any other home: no word of the
  # land, and no price, since the price sits on the package and not on the
  # home (Best Buy Homes, 2026-12-15: four Paulden land homes listed at
  # $379,900 with two acres each showed as plain homes with no price). Nil for
  # a home with no package, so every other listing is unchanged.
  def land_home_json(vehicle, prices_shown)
    package = land_home_packages_by_vehicle[vehicle.id]
    return nil unless package

    parcel = package.land_parcel
    {
      package_id: package.id,
      price: (package.price&.to_f if prices_shown),
      lot_size: parcel.size_label,
      acreage: parcel.acreage&.to_f,
      address: parcel.public_location[:address],
      city: parcel.city,
      state: parcel.state,
    }
  end

  # One query for the request. Only packages a visitor can be offered: shown
  # on the website, lot still available. The first by the dealer's order wins
  # when a home is offered on more than one lot.
  def land_home_packages_by_vehicle
    @land_home_packages_by_vehicle ||= @company.land_home_packages
                                               .joins(:land_parcel)
                                               .includes(:land_parcel)
                                               .where(show_on_website: true)
                                               .where(land_parcels: { is_deleted: false, status: 'available' })
                                               .ordered
                                               .each_with_object({}) { |p, by| by[p.vehicle_id] ||= p }
  end
  
  # Estimated monthly payment for a listing.
  #
  # Returns nil rather than 0 when it cannot be computed, so the card can hide
  # the line entirely instead of advertising "$0/mo". Suppressed when the dealer
  # has hidden pricing (a payment is a price) or turned the calculator off,
  # since a payment shown next to no price is the same disclosure by another
  # route.
  def estimated_monthly_payment(vehicle)
    return nil if @company.nil?
    return nil unless public_price.payments_shown?

    @calculator_settings ||= Websites::CalculatorSettings.new(@company)
    return nil unless @calculator_settings.to_h[:enabled]

    # The SAME figure the card displays, not total_home_price.
    #
    # Using the total meant a listing with add-ons but no sale price rendered
    # "Est. $1,992/mo" above no price at all — measured on a real listing,
    # 2026 Liberty Shore Park D802, sale_price nil and total 101000. A payment
    # that does not correspond to a visible number is worse than no payment: a
    # shopper cannot tell what it was calculated from.
    #
    # Rent is already a monthly figure, so a rental gets no second one.
    return nil unless vehicle.sale_price.to_f.positive?

    @calculator_settings.monthly_payment_for(vehicle.sale_price)
  rescue StandardError => e
    Rails.logger.warn("[Public::Inventory] monthly payment failed for vehicle #{vehicle.id}: #{e.message}")
    nil
  end

  # JSON for vehicle detail view (full payload)
  def vehicle_detail_json(vehicle)
    # Include all list fields plus additional details
    # Include inventory packages (add-ons)
    packages_data = (vehicle.inventory_packages&.ordered || []).map { |pkg|
      {
        id: pkg.id,
        name: pkg.name,
        description: pkg.description,
        price: pkg.price&.to_f,
        include_in_total: pkg.include_in_total,
        show_price_in_marketing: pkg.show_price_in_marketing,
        taxable: pkg.respond_to?(:taxable) ? (pkg.taxable || false) : false
      }
    }

    shown = public_price.prices_shown?
    unless shown
      packages_data = packages_data.map { |pkg| pkg.merge(price: nil) }
    end

    vehicle_list_json(vehicle).merge(
      # Total price with add-ons and discounts
      total_home_price: (vehicle.total_home_price if shown),
      # Pre-discount total (base + packages before any discount)
      total_price_before_discount: (if shown
                                      (vehicle.msrp || vehicle.sale_price || 0).to_f + (vehicle.inventory_packages&.where(include_in_total: true)&.sum(:price) || 0).to_f
                                    end),
      msrp: (vehicle.msrp&.to_f if shown),
      special_discount_enabled: shown && (vehicle.respond_to?(:special_discount_enabled) ? (vehicle.special_discount_enabled && !vehicle.sale_expired?) : false),
      discount_type: (vehicle.respond_to?(:discount_type) ? vehicle.discount_type : nil if shown),
      discount_value: (vehicle.respond_to?(:discount_value) ? vehicle.discount_value : nil if shown),
      discounted_price: (vehicle.respond_to?(:discounted_price) && !vehicle.sale_expired? && !vehicle.sale_not_started? ? vehicle.discounted_price&.to_f : nil if shown),
      inventory_packages: packages_data,

      # Full description
      description: vehicle.description,
      features: vehicle.features || [],
      
      # Media links
      virtual_tour_url: vehicle.virtual_tour_url,
      matterport_url: vehicle.matterport_url,
      # What a visitor should actually be sent to, already resolved.
      tour_url: tour_url_for(vehicle),
      video_url: vehicle.video_url,
      # Every video on the home: the main one and any added to its list (the
      # RV form keeps several). The website plays uploaded files in its
      # gallery and links the rest.
      videos: videos_for(vehicle),
      floor_plan_images: display_floor_plans(vehicle),
      
      # Identifiers
      vin: (vehicle.vin unless serials_hidden?),
      serial_number: (vehicle.serial_number unless serials_hidden?),
      stock_number: vehicle.stock_number,
      color: vehicle.color,
      
      # Manufactured Home Type
      home_type: vehicle.home_type,
      
      # Location details
      location_type: vehicle.location_type,
      community_name: vehicle.community_name,
      community_key: vehicle.community_key,
      address1: vehicle.address1,
      county_name: vehicle.county_name,
      
      # Dimensions
      width2: vehicle.width2,
      length2: vehicle.length2,
      width3: vehicle.width3,
      length3: vehicle.length3,
      
      # Construction Materials
      exterior_material: vehicle.exterior_material,
      roof_material: vehicle.roof_material,
      flooring_type: vehicle.flooring_type,
      insulation_type: vehicle.insulation_type,
      ceiling_type: vehicle.ceiling_type,
      wall_type: vehicle.wall_type,
      
      # Amenities & Features (boolean flags)
      fireplace: vehicle.fireplace,
      garage: vehicle.garage,
      carport: vehicle.carport,
      deck: vehicle.deck,
      patio: vehicle.patio,
      central_air: vehicle.central_air,
      cathedral_ceiling: vehicle.cathedral_ceiling,
      ceiling_fan: vehicle.ceiling_fan,
      skylight: vehicle.skylight,
      walkin_closet: vehicle.walkin_closet,
      laundry_room: vehicle.laundry_room,
      pantry: vehicle.pantry,
      sun_room: vehicle.sun_room,
      basement: vehicle.basement,
      has_storage: vehicle.has_storage,
      garden_tub: vehicle.garden_tub,
      garbage_disposal: vehicle.garbage_disposal,
      refrigerator: vehicle.refrigerator,
      microwave: vehicle.microwave,
      oven: vehicle.oven,
      dishwasher: vehicle.dishwasher,
      clothes_washer: vehicle.clothes_washer,
      clothes_dryer: vehicle.clothes_dryer,
      gutters: vehicle.gutters,
      shutters: vehicle.shutters,
      thermopane: vehicle.thermopane,
      
      # Detailed specs
      fuel_type: vehicle.fuel_type,
      engine_type: vehicle.engine_type,
      transmission: vehicle.transmission,
      
      # RV amenities (only include if columns exist)
      fresh_water_capacity: vehicle.fresh_water_capacity,
      gray_water_capacity: vehicle.gray_water_capacity,
      black_water_capacity: vehicle.black_water_capacity,
      awning: vehicle.awning,
      
      # Manufactured home details
      roof_type: vehicle.roof_type,
      siding_type: vehicle.siding_type,
      
      # Full address (if location available)
      location_street: vehicle.location&.address_line1,
      location_city: vehicle.location&.city,
      location_state: vehicle.location&.state,
      location_zip: vehicle.location&.zip_code,
      location_phone: vehicle.location&.phone,
      location_email: vehicle.location&.email
    )
  end
end

# frozen_string_literal: true

class Vehicle < ApplicationRecord
  include ActivityTrackable
  include LocationAware
  include WebhookNotifiable
  include Reportable

  # The image URLs a public page can render.
  #
  # The images column stores [{"url" => "..."}] rather than bare strings, so
  # reading it directly yields hashes. Public::InventoryController has carried a
  # private extractor for this for a while; anything else that reached for the
  # column silently got nothing, which is how a home's own photograph ended up
  # missing from its share preview and its Product markup.
  def public_image_urls
    Array(images).map { |img| img.is_a?(Hash) ? (img['url'] || img[:url]) : img }.compact
  end

  def self.reportable_config
    {
      label: "Homes",
      category: "inventory",
      fields: [
        { key: "id",           label: "ID",           type: "number", filterable: true,  sortable: true  },
        { key: "inventory_id", label: "Inventory ID", type: "string", filterable: true,  sortable: true  },
        { key: "listing_type", label: "Type",         type: "enum",   filterable: true,  sortable: true  },
        { key: "status",       label: "Status",       type: "enum",   filterable: true,  sortable: true  },
        { key: "condition",    label: "Condition",    type: "enum",   filterable: true,  sortable: true  },
        { key: "year",         label: "Year",         type: "number", filterable: true,  sortable: true  },
        { key: "make",         label: "Make",         type: "string", filterable: true,  sortable: true  },
        { key: "model",        label: "Model",        type: "string", filterable: true,  sortable: true  },
        { key: "trim",         label: "Trim",         type: "string", filterable: true,  sortable: false },
        { key: "serial_number",label: "Serial Number",type: "string", filterable: true,  sortable: true  },
        { key: "vin",          label: "VIN",          type: "string", filterable: true,  sortable: true  },
        { key: "stock_number", label: "Stock Number", type: "string", filterable: true,  sortable: true  },
        { key: "bedrooms",     label: "Bedrooms",     type: "number", filterable: true,  sortable: true  },
        { key: "bathrooms",    label: "Bathrooms",    type: "number", filterable: true,  sortable: true  },
        { key: "msrp",         label: "Asking Price", type: "number", filterable: true,  sortable: true  },
        { key: "sale_price",   label: "Special Sale Price", type: "number", filterable: true,  sortable: true  },
        { key: "cost",         label: "Cost",         type: "number", filterable: true,  sortable: true  },
        { key: "color",        label: "Color",        type: "string", filterable: true,  sortable: false },
        { key: "created_at",   label: "Created At",   type: "date",   filterable: true,  sortable: true  },
        { key: "updated_at",   label: "Updated At",   type: "date",   filterable: true,  sortable: true  }
      ]
    }
  end
  
  # Virtual attribute for import: accepts URL string, converts to floor_plan_images array
  attr_accessor :floor_plan_url

  # Associations
  belongs_to :company, optional: true
  belongs_to :location, optional: true
  # floor_plan_id pointed at the retired configurator's floor_plans table
  # (dropped; the column was empty everywhere). Ignored until it is dropped
  # too, which is safe only once no running server still writes it.
  self.ignored_columns += %w[floor_plan_id]
  # TrueBuild: the factory model this home is, when the catalog knows it.
  belongs_to :catalog_plan_variant, optional: true
  has_many :deals, dependent: :nullify
  has_many :quotes, dependent: :nullify
  has_many :deal_home_builds, dependent: :nullify
  # Service tickets attached to this home. Includes dealer-only (pre-sale)
  # tickets so the full service history stays with the home even before a sale.
  # Nullify on delete so removing a home doesn't cascade-delete its history.
  has_many :service_tickets, dependent: :nullify
  has_many :deal_desk_scenarios, dependent: :nullify
  has_many :listings, dependent: :destroy
  has_many :note_records, as: :entity, class_name: 'Note', dependent: :destroy
  has_many :inventory_packages, dependent: :destroy
  # Websites that feature this home. Removing the home takes it off them.
  has_many :website_featured_homes, dependent: :delete_all
  # Lots this home is offered on, as land + home packages.
  has_many :land_home_packages, dependent: :destroy
  has_many :tracked_links, dependent: :nullify
  has_many :documents, class_name: 'VehicleDocument', dependent: :destroy
  # Internal-only manufacturer-invoice capture (Max Advance Phase 1). One per vehicle.
  has_one :invoice, class_name: 'VehicleInvoice', dependent: :destroy

  # Tags (polymorphic association)
  has_many :tag_assignments, as: :entity, dependent: :destroy
  has_many :tags, through: :tag_assignments

  # Inventory features (Option B - individual searchable/filterable records)
  has_many :inventory_features, dependent: :destroy

  # Champion IMS catalog/clone lineage:
  #   - `catalog_source` is the catalog Vehicle this row was cloned from
  #     (only set on `source: 'champion_ims_clone'` rows)
  #   - `clones` are working copies the dealer created when changing the
  #     status of this catalog row (only populated on `source: 'champion_ims'` rows)
  belongs_to :catalog_source, class_name: 'Vehicle', foreign_key: 'cloned_from_id', optional: true
  has_many   :clones,         class_name: 'Vehicle', foreign_key: 'cloned_from_id', dependent: :nullify

  # Vehicle types
  TYPES = %w[rv manufactured_home].freeze
  STATUSES = %w[available repo reserved sold pending service available_to_order ordered rso on_order trade_in].freeze
  # In stock: on the lot and for sale. A repo (a repossessed home the dealer
  # is reselling) is in stock like any other, so it counts in stock totals and
  # shows whenever a website or filter asks for In Stock (Tom, 2026-12-08).
  IN_STOCK_STATUSES = %w[available repo].freeze

  # A status list as asked for, with every in-stock status added when it asks
  # for In Stock ('available'). Lets a website block, embed or filter saved as
  # "available" pick up repos without being edited.
  def self.with_in_stock(statuses)
    list = Array(statuses).map(&:to_s)
    list.include?('available') ? (list | IN_STOCK_STATUSES) : list
  end
  CONDITIONS = %w[new used].freeze

  # Champion IMS source values:
  #   - 'manual'              — default, dealer-created
  #   - 'champion_ims'        — catalog row from IMS feed (immutable to dealers; sync writes only)
  #   - 'champion_ims_clone'  — dealer-owned working copy of a catalog row, created via
  #                              status-change interception. Sync NEVER touches these.
  CHAMPION_SOURCES = %w[manual champion_ims champion_ims_clone].freeze

  # Legacy whitelist — retained for backwards-compat in case anything else references it,
  # but the cloning architecture means dealers never edit catalog rows directly.
  # Sync now does a full upsert on catalog rows.
  CHAMPION_MANAGED_FIELDS = %w[
    make model year bedrooms bathrooms square_feet home_type features
    champion_images champion_raw_payload champion_last_seen_at
  ].freeze
  
  # RV Classes for RVT.com syndication
  RV_CLASSES = [
    'Class A',
    'Class B',
    'Class C',
    'Travel Trailer',
    'Fifth Wheel',
    'Toy Hauler',
    'Pop-Up Camper',
    'Truck Camper',
    'Park Model',
    'Motorhome',
    'Camper Van',
    'Teardrop Trailer',
    'Hybrid Trailer'
  ].freeze
  
  # Fuel types
  FUEL_TYPES = %w[Gas Diesel Electric Hybrid Propane].freeze
  
  # Engine types
  ENGINE_TYPES = ['V6', 'V8', 'V10', 'I4', 'I6', 'Diesel', 'Other'].freeze

  # Validations
  validates :inventory_id, presence: true, uniqueness: { scope: :company_id, conditions: -> { where(is_deleted: [false, nil]) } }
  validates :listing_type, presence: true, inclusion: { in: TYPES }
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :year, :make, :model, presence: true
  validates :year, numericality: { only_integer: true, greater_than: 1900, less_than_or_equal_to: -> { Date.current.year + 1 } }

  # Wind zone (coastal exposure) 1-3, optional. Captured on the home and flowed
  # down to the VehicleInvoice when one is created (allowance zone 2/3 adders).
  validates :wind_zone, inclusion: { in: 1..3 }, allow_nil: true

  # The code the home was built to (HUD, modular, park model). See BuildingCode.
  validates :building_code, inclusion: { in: BuildingCode::ALL }, allow_nil: true
  validate :sale_ends_after_it_starts

  def sale_ends_after_it_starts
    return unless special_discount_starts_on && special_discount_ends_on
    return unless special_discount_ends_on < special_discount_starts_on

    errors.add(:special_discount_ends_on, 'must be on or after the day the sale starts')
  end

  # RV-specific validations
  with_options if: -> { listing_type == 'rv' } do
    validates :vin, presence: true, uniqueness: { scope: :company_id }
  end

  # MH-specific validations
  # FIX: Removed strict numericality validation to allow "4+" values
  with_options if: -> { listing_type == 'manufactured_home' } do
    validates :serial_number, presence: true, uniqueness: { scope: :company_id, conditions: -> { where(is_deleted: [false, nil]) } }
    validates :bedrooms, presence: true
    validates :bathrooms, presence: true, unless: :catalog_source_omits_bathrooms?
    # Bedrooms and bathrooms are validated in normalize_bedroom_bathroom_values callback
  end

  # Scopes
  scope :active, -> { where(is_deleted: false) }
  scope :available, -> { active.where(status: IN_STOCK_STATUSES) }
  scope :reserved, -> { active.where(status: 'reserved') }
  scope :sold, -> { active.where(status: 'sold') }
  scope :pending, -> { active.where(status: 'pending') }
  scope :available_to_order, -> { active.where(status: 'available_to_order') }
  scope :in_inventory, -> { active.where.not(status: 'available_to_order') }  # Exclude catalog items from inventory counts
  # Units that actually have a picture — either a primary photo_url or at least
  # one entry in the images array. `images` is a json (not jsonb) column, so it
  # is cast before use, and jsonb_typeof guards rows holding a non-array value.
  scope :with_images, -> {
    where(<<~SQL.squish)
      (vehicles.photo_url IS NOT NULL AND vehicles.photo_url <> '')
      OR (vehicles.images IS NOT NULL
          AND jsonb_typeof(vehicles.images::jsonb) = 'array'
          AND jsonb_array_length(vehicles.images::jsonb) > 0)
    SQL
  }
  scope :by_type, ->(type) { where(listing_type: type) }
  scope :by_status, ->(status) {
    # Support comma-separated status values (e.g., 'available,available_to_order')
    statuses = status.is_a?(Array) ? status : status.to_s.split(',').map(&:strip)
    where(status: Vehicle.with_in_stock(statuses))
  }
  scope :by_year, ->(year) { where(year: year) }
  scope :by_make, ->(make) { where('LOWER(make) = ?', make.to_s.downcase) }
  scope :by_model, ->(model) { where('LOWER(model) = ?', model.to_s.downcase) }
  # The feed's series name, else the linked catalog model's (Websites::InventorySettings).
  scope :by_series, ->(series) { where("#{Websites::InventorySettings.field_sql('series')} = LOWER(TRIM(?))", series.to_s) }

  # Each series in a scope once, in the spelling most of its homes use
  # (capitalized on a tie), A to Z: the Series filter's choices.
  def self.series_names(scope = all)
    scope.group(Arel.sql("TRIM(#{Websites::InventorySettings::SERIES_SQL})")).count
         .reject { |name, _| name.blank? }
         .group_by { |name, _| name.downcase }
         .map { |_, spellings| spellings.max_by { |name, count| [count, name == name.downcase ? 0 : 1] }.first }
         .sort_by(&:downcase)
  end
  scope :rvs, -> { where(listing_type: 'rv') }
  scope :manufactured_homes, -> { where(listing_type: 'manufactured_home') }
  scope :with_building_code, ->(codes) { where(building_code: BuildingCode.matching(codes)) }
  scope :search, ->(query) do
    # Use case-insensitive search that works with both SQLite and PostgreSQL
    operator = connection.adapter_name.downcase.include?('sqlite') ? 'LIKE' : 'ILIKE'
    where(
      "inventory_id #{operator} ? OR vin #{operator} ? OR serial_number #{operator} ? OR make #{operator} ? OR model #{operator} ? OR description #{operator} ?",
      "%#{query}%", "%#{query}%", "%#{query}%", "%#{query}%", "%#{query}%", "%#{query}%"
    )
  end
  scope :recent, -> { order(created_at: :desc) }

  # Champion IMS sync scopes
  scope :champion_sourced, -> { where(source: 'champion_ims') }
  scope :champion_catalog,  -> { where(source: 'champion_ims') }                       # alias — catalog rows
  scope :champion_clones,   -> { where(source: 'champion_ims_clone') }                  # dealer working copies
  scope :champion_any,      -> { where(source: %w[champion_ims champion_ims_clone]) }   # both
  scope :needs_pricing_from_champion, -> { champion_sourced.where(sale_price: nil) }

  # Source filter scopes for the inventory list / brochure / feed `source_filter` param.
  # `dealer_preferred`: hide a catalog row IF the dealer has any non-deleted clone of it
  #   for this scope (the clone supersedes the original). Used by feeds and brochures so
  #   customers see exactly one version of each home.
  # `originals_only`:    catalog rows + manual entries; excludes clones (no dupes from edits)
  # `dealer_only`:       clones + manual entries; excludes raw catalog rows
  # `synced_only`:       just catalog rows (debugging / sync verification)
  CATALOG_ROW_SOURCES = %w[champion_ims catalog_import].freeze
  CATALOG_CLONE_SOURCES = %w[champion_ims_clone catalog_import_clone].freeze
  SEEDED_SOURCE = 'catalog_inventory'

  scope :originals_only, -> { where("source IS NULL OR source IN (?)", ['manual', SEEDED_SOURCE, *CATALOG_ROW_SOURCES]) }
  scope :dealer_only,    -> { where("source IS NULL OR source IN (?)", ['manual', SEEDED_SOURCE, *CATALOG_CLONE_SOURCES]) }
  scope :synced_only,    -> { where(source: CATALOG_ROW_SOURCES) }
  scope :dealer_preferred, -> {
    # Subquery: catalog row IDs that have at least one non-deleted clone in scope.
    # We hide those catalog rows because the clone is the dealer-preferred version.
    superseded_catalog_ids = where(source: CATALOG_CLONE_SOURCES, is_deleted: [false, nil])
                              .where.not(cloned_from_id: nil)
                              .select(:cloned_from_id)
    where.not(id: superseded_catalog_ids)
  }

  # Callbacks
  before_validation :normalize_fields
  before_validation :normalize_bedroom_bathroom_values  # FIX: Added to handle "4+" values
  before_validation :generate_inventory_id, on: :create
  after_commit :fire_lifecycle_webhooks, if: :saved_change_to_status?
  after_save :sync_inventory_features, if: :saved_change_to_features?
  before_save :process_media_urls

  # Soft delete
  def soft_delete!
    update!(is_deleted: true, deleted_at: Time.current)
  end

  def restore!
    update!(is_deleted: false, deleted_at: nil)
  end

  # Whose sale this is: the storewide one, the home's own, or neither. Before
  # the price is worked out from it.
  before_save :settle_storewide_sale
  # Auto-compute discounted sale price when discount fields change
  before_save :compute_discounted_price
  # A home going onto floor plan by any route (the edit form, the floor plan
  # list, a CSV import, the API) takes the company's default rate and lender
  # and a start date, so it never sits on floor plan building up $0.
  before_save :apply_floor_plan_defaults,
              if: -> { company_id.present? && floor_plan_amount.to_f.positive? && going_onto_floor_plan? }

  # TrueBuild: a home arriving from a Champion feed finds its factory model,
  # and so its factory prices, by the Champion model id (see InventoryLinker).
  # Tried on every save while unlinked, so each feed sync tries again: a
  # catalog model can learn its Champion id after the home arrived (Summit
  # Park's Prime Monte, Pike and Pinnacle sat unlinked for two weeks).
  before_save :link_catalog_variant,
              if: -> { champion_model_id.present? && catalog_plan_variant_id.nil? }
  # A feed home links by the feed's own key when a priced model was matched
  # to it (HomeMatcher#by_feed_key): Clayton's "DOGWOOD", Cavco's "28603A".
  before_save :link_catalog_variant_by_feed_key,
              if: -> { champion_model_id.blank? && catalog_plan_variant_id.nil? && catalog_source_key.present? &&
                       condition.to_s.downcase != 'used' && (new_record? || will_save_change_to_catalog_source_key?) }
  # A home with no Champion id (a site scan, typed in) links when its model
  # text carries a priced model number and its size agrees (HomeMatcher#confident).
  before_save :link_catalog_variant_by_number,
              if: -> { champion_model_id.blank? && catalog_plan_variant_id.nil? && condition.to_s.downcase != 'used' &&
                       model.to_s.match?(/\d{4}/) && (new_record? || will_save_change_to_model?) }
  # A home of a line loaded without prices links by its name, which is all its
  # feed gives (HomeMatcher#by_name: Timber Creek's "The Cedar Creek").
  before_save :link_catalog_variant_by_name,
              if: -> { champion_model_id.blank? && catalog_plan_variant_id.nil? && condition.to_s.downcase != 'used' &&
                       (new_record? || will_save_change_to_model? || will_save_change_to_make?) }

  # Structured "landed" cost of the unit — the single source of truth for cost.
  # `total_cost` is authoritative when maintained; otherwise the sum of its components
  # (dealer_cost + freight_cost + pdi_cost). It is NOT maintained by any callback, so we
  # compute it on read. Returns nil when no cost has been entered — 0 is treated as
  # MISSING, never as free. Callers must flag nil as "cost not entered" rather than
  # assuming a default margin.
  def structured_cost
    tc = total_cost.to_f
    return tc.round(2) if tc > 0

    # A surcharge typed on the home counts, unless an invoice carries it (the
    # invoice's figures already include it).
    surcharge = surcharge_amount.to_f.positive? && invoice.blank? ? surcharge_amount : nil
    components_sum = [dealer_cost, freight_cost, pdi_cost, surcharge].compact.sum(&:to_f)
    components_sum > 0 ? components_sum.round(2) : nil
  end

  # Floor plan interest to date, the same figure the books carry (2026-11-20).
  # With tracking on it is what has been posted (the nightly run plus any
  # catch-up the dealer chose). With tracking off nothing posts, so it is an
  # estimate on the same daily basis the books would use, not whole months.
  # Returns 0.0 when floor plan isn't set up, so a deal can safely pre-fill it.
  def floor_plan_interest_to_date(as_of: Date.current)
    return 0.0 if floor_plan_amount.to_f <= 0 && floor_plan_accrued_interest.to_f <= 0

    return floor_plan_accrued_interest.to_f.round(2) if AccountingSettings.find_by(company_id: company_id)&.floor_plan_tracking_enabled
    return 0.0 if floor_plan_amount.to_f <= 0 || floor_plan_rate.to_f <= 0 || floor_plan_start_date.blank?

    end_date = (floor_plan_curtailed_at || as_of).to_date
    days = (end_date - floor_plan_start_date.to_date).to_i
    return 0.0 unless days.positive?

    (floor_plan_amount.to_f * floor_plan_rate.to_f / 100.0 / 365.0 * days).round(2)
  end

  def going_onto_floor_plan?
    return true if new_record?
    return false unless will_save_change_to_floor_plan_amount?

    floor_plan_amount_in_database.to_f <= 0
  end

  def apply_floor_plan_defaults
    settings = AccountingSettings.find_by(company_id: company_id)
    self.floor_plan_rate = settings.default_floor_plan_rate if floor_plan_rate.to_f <= 0 && settings&.default_floor_plan_rate.to_f.positive?
    self.floor_plan_lender = settings.default_floor_plan_lender if floor_plan_lender.blank? && settings&.default_floor_plan_lender.present?
    self.floor_plan_start_date ||= [date_in_stock&.to_date, Date.current].compact.min
  end

  # Display helpers
  def display_name
    "#{year} #{make} #{model}#{trim.present? ? " #{trim}" : ''}"
  end

  def identifier
    listing_type == 'rv' ? vin : serial_number
  end

  def full_location
    return nil unless location_city && location_state
    [location_city, location_state].compact.join(', ')
  end

  def location_address
    parts = [address1, address2].compact.reject(&:blank?)
    parts.any? ? parts.join(', ') : ''
  end

  def price_display
    sale_price || rent_price
  end

  # A sale that ran through its end date, in the dealer's own time zone: it
  # shows all of that day, and is off the next.
  def sale_expired?(today = nil)
    return false unless special_discount_enabled && special_discount_ends_on

    special_discount_ends_on < (today || Time.current.in_time_zone(company&.time_zone || 'America/New_York').to_date)
  end

  # A sale set to start on a later day: on, but not showing yet. Dealer's
  # time zone, like the end date.
  def sale_not_started?(today = nil)
    return false unless special_discount_enabled && special_discount_starts_on

    special_discount_starts_on > (today || Time.current.in_time_zone(company&.time_zone || 'America/New_York').to_date)
  end

  # A sale buyers can see right now: on, priced, started, not ended. The end
  # date is optional, so a sale can stay open until someone turns it off.
  def sale_live?(today = nil)
    special_discount_enabled && discounted_price.to_f.positive? && !sale_not_started?(today) && !sale_expired?(today)
  end

  # The price before the sale, as the sale was worked out: the home plus the
  # packages counted in its total, the figure a "$ off" or "% of total" sale
  # comes off. A "% of Home Price" sale comes off the home alone.
  def price_before_sale
    base = msrp.to_f
    return nil unless base.positive?

    return base.round(2) if discount_type == '% of Home Price'

    packages = if inventory_packages.loaded?
                 inventory_packages.select(&:include_in_total).sum { |p| p.price.to_f }
               else
                 inventory_packages.where(include_in_total: true).sum(:price).to_f
               end
    (base + packages).round(2)
  end

  # This home's sale taken off a price it does not hold itself: the price
  # book's, for a home with no asking price typed. Nil when no sale runs today
  # or it would leave nothing.
  def sale_price_off(price, today = nil)
    return nil unless special_discount_enabled && discount_value.to_f.positive? && price.to_f.positive?
    return nil if sale_not_started?(today) || sale_expired?(today)

    now = discount_type == '$ Flat Amount' ? price.to_f - discount_value.to_f : price.to_f * (1 - (discount_value.to_f / 100))
    now.positive? && now < price.to_f ? now.round(2) : nil
  end

  # ---- The storewide sale (StorewideSale) on this home ----

  SALE_FIELDS = %w[special_discount_enabled discount_type discount_value special_discount_starts_on special_discount_ends_on].freeze

  # StorewideSale#apply! has already decided; do not decide again on save.
  attr_accessor :settling_storewide_sale

  # Set true to drop the home's own sale, or its place outside the storewide
  # sale, and follow the storewide sale again.
  def use_storewide_sale=(value)
    return unless ActiveModel::Type::Boolean.new.cast(value)

    leave_storewide_sale
    self.special_discount_source = nil
  end

  def join_storewide_sale(sale)
    # An older home holds its asking price in sale_price alone, which the sale
    # is about to use.
    self.msrp = sale_price if msrp.to_f.zero? && sale_price.to_f.positive? && !special_discount_enabled
    assign_attributes(special_discount_source: 'storewide', special_discount_enabled: true,
                      discount_type: sale.discount_type, discount_value: sale.discount_value,
                      special_discount_starts_on: sale.starts_on, special_discount_ends_on: sale.ends_on)
  end

  def leave_storewide_sale
    self.special_discount_source = nil if special_discount_source == 'storewide'
    return unless special_discount_enabled

    assign_attributes(special_discount_enabled: false, discount_type: nil, discount_value: nil,
                      special_discount_starts_on: nil, special_discount_ends_on: nil)
  end

  # Every sale past its end date turns off, as if a rep turned it off: the
  # discount clears and the home shows its base price. Hourly (recurring.yml).
  def self.expire_sales!
    ended = 0
    where(special_discount_enabled: true).where('special_discount_ends_on < ?', Date.current + 1).includes(:company).find_each do |v|
      next unless v.sale_expired?

      # Its own sale ran out by date, which is not someone taking the home off
      # sale: a storewide sale still running has it from here.
      if v.special_discount_source == 'storewide' || v.company&.storewide_sale&.running?
        v.use_storewide_sale = true
      else
        v.special_discount_enabled = false
        v.special_discount_source = nil
      end
      v.save(validate: false)
      ended += 1
    end
    ended
  end

  # Computed total: sale_price + all packages that are included_in_total
  def total_home_price
    # Uses packages already loaded (a list sorting by price loads them once).
    package_total = if inventory_packages.loaded?
                      inventory_packages.select(&:include_in_total).sum { |p| p.price.to_f }
                    else
                      inventory_packages.included_in_total.sum(:price).to_f
                    end

    if respond_to?(:special_discount_enabled) && special_discount_enabled && discounted_price.present?
      # When discount includes packages in its calculation, don't add them again
      case discount_type
      when '$ Flat Amount', '% of Total w/ Packages'
        discounted_price.to_f
      else
        # '% of Home Price' discounts base MSRP only — add packages on top
        discounted_price.to_f + package_total
      end
    else
      # No discount: use MSRP as base, fall back to sale_price, add packages
      base = msrp.to_f > 0 ? msrp.to_f : sale_price.to_f
      base + package_total
    end
  end

  def is_rv?
    listing_type == 'rv'
  end

  def is_manufactured_home?
    listing_type == 'manufactured_home'
  end

  # True when this vehicle was imported from the Champion IMS feed (catalog row).
  def champion_sourced?
    source == 'champion_ims'
  end
  alias_method :catalog?, :champion_sourced?

  # True when this vehicle is a manufacturer-catalog row imported by the generic
  # scraper pipeline (Sunshine, Kabco, …) — the analogue of a Champion catalog row.
  def catalog_import?
    source == 'catalog_import'
  end

  # Any immutable catalog row (Champion or generic import) — these clone-on-edit.
  # Statuses that mean the home physically exists with the dealer. The others
  # (available to order, ordered, RSO, on order) are still to come from a factory.
  ON_LOT_STATUSES = %w[available repo reserved pending sold service trade_in].freeze

  def on_lot? = ON_LOT_STATUSES.include?(status)

  def catalog_row?
    champion_sourced? || catalog_import?
  end

  # True when this vehicle is a dealer-owned clone of a Champion catalog row.
  def champion_clone?
    source == 'champion_ims_clone'
  end
  alias_method :clone?, :champion_clone?

  def catalog_import_clone?
    source == 'catalog_import_clone'
  end

  # The source value a clone of THIS catalog row should carry.
  def clone_source
    catalog_import? ? 'catalog_import_clone' : 'champion_ims_clone'
  end

  # Photos and tours a dealer changed in place on a Champion row. That sync
  # rewrites its rows in full, so it needs telling which fields to leave alone.
  # The other catalog sync works this out from catalog_last_synced_values.
  DEALER_MEDIA_KEY = '__dealer_media__'

  def dealer_media_fields
    Array((catalog_last_synced_values || {})[DEALER_MEDIA_KEY])
  end

  def record_dealer_media_edit!(fields)
    fields = fields.map(&:to_s)
    fields |= %w[photo_url] if fields.include?('images')
    return if fields.empty?

    values = (catalog_last_synced_values || {})
    update_columns(catalog_last_synced_values: values.merge(DEALER_MEDIA_KEY => dealer_media_fields | fields))
  end

  # True if any version of this row should NOT be cloned again on edit.
  # Clones-of-clones are not allowed: editing a clone updates it in place.
  def cloneable?
    catalog_row?
  end

  # True when status change should trigger a clone instead of an in-place update.
  # Catalog rows must stay at `available_to_order`; any other status means the
  # dealer is taking action on a specific home and needs their own working copy.
  def requires_clone_on_status_change?(new_status)
    catalog_row? && new_status.to_s != 'available_to_order'
  end

  # True when this catalog row has any associated dealer activity that should
  # prevent it from being tombstoned even if Champion drops it from the feed.
  def has_dealer_activity?
    return false unless catalog_row?
    clones.any? || deals.any? || quotes.any? || listings.any? || inventory_packages.any?
  end
  
  # RV-specific helper methods
  def total_water_capacity
    return nil unless is_rv?
    (fresh_water_capacity.to_f + gray_water_capacity.to_f + black_water_capacity.to_f).round(2)
  end
  
  def has_slideouts?
    slideouts.to_i > 0
  end
  
  def has_generator?
    generator == true
  end
  
  def rvt_ready?
    return false unless is_rv?
    # RVT.com requires: rv_class, year, make, model, price
    rv_class.present? && year.present? && make.present? && model.present? && (sale_price.present? || rent_price.present?)
  end

  private

  def link_catalog_variant
    self.catalog_plan_variant_id = Catalog::PriceBooks::InventoryLinker.variant_for(self)&.id
  end

  def link_catalog_variant_by_feed_key
    self.catalog_plan_variant_id = Truebuild::HomeMatcher.new.by_feed_key(self)&.id
  end

  def link_catalog_variant_by_number
    self.catalog_plan_variant_id = Truebuild::HomeMatcher.new.confident(self)&.id
  end

  def link_catalog_variant_by_name
    self.catalog_plan_variant_id = Truebuild::HomeMatcher.new.by_name(self)&.id
  end

  # Capitalizes a typed make or model name without touching model numbers.
  # A word with a digit in it is kept exactly as typed: titleize re-spaced
  # "Liberty 28604A" into "Liberty 28604 A" on every home entered by hand
  # (Best Buy Homes, 2026-12-11). Plain words are still tidied ("CAVCO" and
  # "cavco" read "Cavco"), and hyphens stay ("cross-mod" reads "Cross-Mod",
  # where titleize dropped the hyphen).
  def self.title_case_name(text)
    return text if text.nil?

    text.to_s.split(/(\s+)/).map do |word|
      next word if word.match?(/\s|\d/)

      word.downcase.gsub(/(\A|[-\/(])([[:alpha:]])/) { "#{Regexp.last_match(1)}#{Regexp.last_match(2).upcase}" }
    end.join
  end

  def factory_model_name?
    number = catalog_plan_variant&.model_number.to_s
    number.present? && model.to_s.include?(number)
  end

  def normalize_fields
    # Champion catalog rows come pre-formatted from the manufacturer's master
    # data — titleizing them breaks part numbers (DAP1676H32222 → "Dap 1676 H 32222")
    # and re-spaces model names ("Skyliner 6380P" → "Skyliner 6380 P"), causing
    # an infinite update loop on every sync.
    # catalog_inventory is the same story: Cavco's model numbers ("Matrix
    # 30724X") titleize into "Matrix 30724 X", which is not a real part number.
    # Nor a home whose model carries its catalog model number (one received on a
    # factory PO, "Apex 2856H32P01"), which titleizing re-spaces to "2856 H32 P01".
    unless %w[champion_ims catalog_import catalog_import_clone catalog_inventory].include?(source) || factory_model_name?
      self.make = self.class.title_case_name(make)
      self.model = self.class.title_case_name(model)
    end
    self.status = normalize_status(status)
    self.listing_type = listing_type&.downcase

    # Empty string vin collides on the partial unique index
    # `index_vehicles_on_company_id_and_vin` (WHERE vin IS NOT NULL): '' is
    # indexed but NULL isn't, so two rows with vin='' hit RecordNotUnique.
    self.vin = nil if vin.is_a?(String) && vin.strip.empty?

    # MH: Auto-copy vin to serial_number if serial_number is blank
    if listing_type == 'manufactured_home' && serial_number.blank? && vin.present?
      self.serial_number = vin
    end

    normalize_building_code
  end

  # Imports and the API send "Modular" or "hud"; store the code. A dealer who
  # picks Home Type "Modular Home" or "Park Model" has said the code too, so
  # fill it in when they have not set one.
  def normalize_building_code
    self.building_code = BuildingCode.from_label(building_code) if building_code_changed?
    self.building_code ||= BuildingCode.from_label(home_type) if home_type_changed?
  end

  # FIX: New method to handle "4+" bedroom/bathroom values
  # Process photo_url (pipe-delimited → images array) and floor_plan_url → floor_plan_images
  def process_media_urls
    # Split pipe-delimited photo_url into images array
    if photo_url.present? && photo_url.include?('|')
      urls = photo_url.split('|').map(&:strip).reject(&:blank?)
      self.photo_url = urls.first
      self.images = urls.map { |url| { 'url' => url } } if images.blank? || images.empty?
    end

    # Convert floor_plan_url string → floor_plan_images array
    if floor_plan_url.present? && (floor_plan_images.blank? || floor_plan_images.empty?)
      fp_urls = floor_plan_url.to_s.split('|').map(&:strip).reject(&:blank?)
      self.floor_plan_images = fp_urls.map { |url| { 'url' => url } }
    end

    # If no photos but floor plans exist, copy first floor plan as primary photo
    if photo_url.blank? && floor_plan_images.present? && floor_plan_images.any?
      first_fp = floor_plan_images.first
      fp_url = first_fp.is_a?(Hash) ? (first_fp['url'] || first_fp[:url]) : first_fp
      self.photo_url = fp_url if fp_url.present?
      self.images = [{ 'url' => fp_url }] if (images.blank? || images.empty?) && fp_url.present?
    end
  end

  def normalize_status(raw)
    return 'available' if raw.blank?
    mapped = {
      'active' => 'available',
      'in stock' => 'available',
      'for sale' => 'available',
      'on hold' => 'reserved',
      'under contract' => 'pending',
      'available to order' => 'available_to_order',
      'availabletoorder' => 'available_to_order',
      'to order' => 'available_to_order',
      'catalog' => 'available_to_order',
      'on order' => 'available_to_order', # catalog rows (Champion) — kept for import back-compat
      'retail sold order' => 'rso',
      'trade in' => 'trade_in',
      'trade-in' => 'trade_in',
      'repossessed' => 'repo',
      'repossession' => 'repo',
    }
    downcased = raw.to_s.strip.downcase
    mapped[downcased] || (STATUSES.include?(downcased) ? downcased : 'available')
  end

  # A manufacturer whose site never publishes baths (Live Oak) marks bathrooms
  # untracked on its catalog source. Those homes may load blank until a spec
  # sheet supplies the number. Every other source stays strict, so a parsing
  # failure on a site that does publish baths still cannot reach a dealer.
  def catalog_source_omits_bathrooms?
    return false if bathrooms.present? || catalog_source_id.blank?

    CatalogSource.find_by(id: catalog_source_id)&.untracked_fields.to_a.include?('bathrooms')
  end

  def normalize_bedroom_bathroom_values
    return unless listing_type == 'manufactured_home'
    
    # Convert "4+" to 4 for storage
    # This allows the form to submit "4+" but stores it as a valid number
    if bedrooms.present?
      bedroom_str = bedrooms.to_s.strip
      if bedroom_str =~ /^(\d+)\+?$/
        self.bedrooms = $1.to_i
      end
    end
    
    if bathrooms.present?
      bathroom_str = bathrooms.to_s.strip
      if bathroom_str =~ /^(\d+(?:\.\d+)?)\+?$/
        self.bathrooms = $1.to_f
      end
    end
  end

  def generate_inventory_id
    return if inventory_id.present?
    
    prefix = listing_type == 'rv' ? 'RV' : 'MH'
    timestamp = Time.current.strftime('%Y%m%d')
    random = SecureRandom.hex(3).upcase
    
    self.inventory_id = "#{prefix}-#{timestamp}-#{random}"
  end

  # Works out whose sale the discount fields hold as the home is saved, from
  # any screen: the Pricing tab, Edit Home, Featured Homes, an import.
  #
  #   storewide, fields changed   -> the home's own sale now
  #   turned off while one runs   -> excluded: someone took this home off sale
  #   no sale, and one covers it  -> joins (a new home, a builder corrected)
  def settle_storewide_sale
    return if settling_storewide_sale || company.nil?

    sale = company.storewide_sale
    if special_discount_enabled
      if special_discount_source != 'storewide'
        self.special_discount_source = 'home'
      elsif (changed & SALE_FIELDS).any? && !sale&.same_as?(self)
        self.special_discount_source = 'home'
      elsif status.in?(StorewideSale::FOR_SALE_STATUSES) && (will_save_change_to_status? || will_save_change_to_make?)
        # Back for sale after a deal fell through, or its builder corrected.
        sale&.covers?(self) ? join_storewide_sale(sale) : leave_storewide_sale
      end
      return
    end

    if special_discount_source.in?(%w[storewide home])
      self.special_discount_source = sale&.covers?(self) ? 'excluded' : nil
    end
    join_storewide_sale(sale) if special_discount_source.nil? && sale&.covers?(self)
  end

  # Compute discounted price and auto-write to sale_price for marketing views
  def compute_discounted_price
    return unless respond_to?(:special_discount_enabled)

    # If discount is disabled, clear the computed prices
    unless special_discount_enabled
      self.discounted_price = nil
      if special_discount_enabled_changed?
        # A storewide sale ends over the whole lot at once: each home goes back
        # to its asking price in both columns, as it was before.
        self.sale_price = special_discount_source_was == 'storewide' && msrp.to_f.positive? ? msrp : nil
      elsif msrp_changed? && msrp.to_f.positive? && sale_price.present? && !sale_price_changed?
        # No discount running: the sale price is the asking price. Keep the
        # older sale_price column in step, or screens that read it first (deal
        # start price, websites) keep showing a figure nobody can see to change
        # (Tom 2026-11-11, home 69 kept $142,566 after its base became $132,245).
        self.sale_price = msrp
      elsif msrp_changed? && msrp.to_f.zero? && msrp_was.to_f.positive? && !sale_price_changed?
        # Asking price cleared: the home goes back to its price list or
        # marked-up price, so the older column must not keep the old figure.
        self.sale_price = nil
      end
      return
    end

    return if discount_type.blank? || discount_value.blank? || discount_value.to_f <= 0

    base = msrp.to_f
    if base <= 0
      # Priced from the price book: the sale is worked out live off that price.
      # A figure left from an asking price since cleared would still show.
      if msrp_changed? && discounted_price.present?
        self.discounted_price = nil
        self.sale_price = nil unless sale_price_changed?
      end
      return
    end

    # Calculate total home price (base + included packages)
    package_total = inventory_packages.where(include_in_total: true).sum(:price).to_f
    total_with_packages = base + package_total

    computed = case discount_type
              when '% of Home Price'
                base - (base * (discount_value.to_f / 100.0))
              when '$ Flat Amount'
                total_with_packages - discount_value.to_f
              when '% of Total w/ Packages'
                total_with_packages - (total_with_packages * (discount_value.to_f / 100.0))
              else
                nil
              end

    if computed && computed > 0
      self.discounted_price = computed.round(2)
      self.sale_price = computed.round(2)  # Feeds marketing/public views
    end
  end

  # Fire custom lifecycle webhook events on status transitions
  # WebhookNotifiable handles generic vehicle.created/updated/deleted
  # This adds vehicle.sold when a vehicle is marked sold.
  # Sync the features JSON array → inventory_features table (Option B)
  # Runs whenever the features column changes, keeping both in sync.
  def sync_inventory_features
    return unless company_id.present?
    return unless features.is_a?(Array)

    existing_names = inventory_features.pluck(:name).map(&:downcase)
    new_names = features.map(&:strip).reject(&:blank?)

    # Add new features not yet in the table
    new_names.each do |name|
      next if existing_names.include?(name.downcase)
      inventory_features.create(name: name, company_id: company_id, is_standard: true)
    rescue ActiveRecord::RecordInvalid
      # Skip duplicates
    end

    # Remove standard features no longer in the array (keep custom ones)
    if new_names.any?
      stale = inventory_features.standard.where.not('LOWER(name) IN (?)', new_names.map(&:downcase))
      stale.destroy_all
    end
  end

  def fire_lifecycle_webhooks
    event = case status
            when 'sold' then 'vehicle.sold'
            end

    return unless event

    WebhookService.fire(
      company_id: company_id,
      event: event,
      payload: webhook_payload,
      location_id: webhook_location_id
    )
  rescue => e
    Rails.logger.error "[Vehicle] Failed to fire lifecycle webhook #{event}: #{e.message}"
  end

  # ActivityTrackable overrides
  def activity_display_name
    [try(:year), try(:make), try(:model)].compact.join(' ').presence || "Vehicle ##{id}"
  end

  def activity_module_name
    'inventory'
  end

  def activity_account_id
    nil
  end
end

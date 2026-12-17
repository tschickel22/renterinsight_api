# frozen_string_literal: true

module Truebuild
  # Which TrueBuild model a home on the lot is. A home from a feed carries
  # the model number ("1440 H11065"); one entered by hand or found by a site
  # scan carries it inside a name ("Aspire Dap1676 H32222"), or only a name
  # and a length ("56' Bay Port"), matched on the plan name, the length, and
  # HUD or modular from the home's type.
  #
  # Only a model number is sure enough to link on its own (#confident); a
  # name is a suggestion for the dealer to accept.
  class HomeMatcher
    # Shorter numbers ("1676") turn up inside sizes and stock numbers.
    MIN_NUMBER = 8

    def priced_ids
      @priced_ids ||= CatalogVariantPrice.where(catalog_price_book_id: CatalogPriceBook.published.select(:id))
                                         .distinct.pluck(:catalog_plan_variant_id).to_set
    end

    def priced?(variant_id) = priced_ids.include?(variant_id)

    def variants
      @variants ||= CatalogPlanVariant.active.where(id: priced_ids.to_a).includes(:catalog_plan).to_a
    end

    # The model this home surely is, or nil: one priced model whose number is
    # the home's model text or sits inside it, with the size agreeing where
    # the home records one.
    def confident(vehicle)
      found = by_number(vehicle).select { |v| fits?(vehicle, v) }
      found.one? ? found.first : nil
    end

    # A line loaded without prices (Catalog::UnpricedLine) whose feed names its
    # homes and prints no model number: Timber Creek's "The Cedar Creek". The
    # one model of the home's builder with that name, or nil. The name decides,
    # not the size: the feed gives the box (32x76) where the factory sheet
    # prints the overall length (32x80).
    #
    # A name alone does not say which plant built the home. Clayton's plants
    # reuse names: on 2026-12-16 loading Clayton Buckeye linked Acme Homes'
    # Tempo homes from plants 57 and 58 ("57TPO16602AH" Born To Run), two
    # "GRAND"s from plant 35 and Easy Homesource's typed Hey Jude to Buckeye
    # (plant 51) models. So a model is passed over when the home says it is
    # from somewhere else: its feed key names another plant, its feed feeds
    # other factories, or its dealer was given factories and not this one.
    def by_name(vehicle)
      key = name_key(vehicle.model)
      return nil if key.length < 3

      builder = vehicle.make.to_s.downcase.scan(/[a-z]{3,}/) - %w[homes home the housing]
      found = unpriced_lines.select do |v|
        names = [v.catalog_plan&.name, *Array(v.external_ids['names'])].map { |n| name_key(n) }
        names.include?(key) && builder.any? { |w| v.manufacturer.name.to_s.downcase.include?(w) } && from_here?(vehicle, v)
      end
      found.one? ? found.first : nil
    end

    def name_key(text) = text.to_s.downcase.sub(/\Athe\s+/, '').gsub(/[^a-z0-9]/, '')

    # Clayton's plant: the two digits before the series letters ("51TPO16602AH" is 51, Buckeye).
    def self.plant(number) = number.to_s.upcase[/\A(\d{2})[A-Z]{3}\d/, 1]

    def from_here?(vehicle, variant)
      home_plant = self.class.plant(vehicle.catalog_source_key)
      model_plant = self.class.plant(variant.model_number)
      return false if home_plant && model_plant && home_plant != model_plant

      factory_id = variant.catalog_plan&.factory_id
      return true if factory_id.nil?

      fed = source_factories[vehicle.catalog_source_id]
      return false if fed.present? && !fed.include?(factory_id)

      given = dealer_factories[vehicle.company_id]
      given.blank? || given.include?(factory_id)
    end

    # { catalog source id => factory ids its feed feeds (config factory_ids) }
    def source_factories
      @source_factories ||= CatalogSource.all.to_h { |s| [s.id, Array(s.config.to_h['factory_ids']).map(&:to_i)] }
    end

    # { company id => factory ids given to the dealer for TrueBuild }
    def dealer_factories
      @dealer_factories ||= DealerFactory.pluck(:company_id, :factory_id)
                                         .group_by(&:first).transform_values { |rows| rows.map(&:last) }
    end

    def unpriced_lines
      @unpriced_lines ||= CatalogPlanVariant.active.where("external_ids->>'unpriced' = 'true'").includes(:catalog_plan, :manufacturer).to_a
    end

    # Links every unlinked new home of an unpriced line by its name (by_name).
    # Returns [vehicle id, model number] pairs; dry_run links none.
    def link_by_name_all(vehicles, dry_run: false)
      vehicles.where(catalog_plan_variant_id: nil, champion_model_id: [nil, '']).where.not(condition: 'used').find_each.filter_map do |vehicle|
        variant = by_name(vehicle) or next
        vehicle.update_columns(catalog_plan_variant_id: variant.id) unless dry_run
        [vehicle.id, variant.model_number]
      end
    end

    # The priced model a feed home is, by the feed's own key: when a book's
    # photos were linked, each model kept the key of the feed home it is
    # (CavcoModelMedia: the Cavco floorplan id; FeedModelMedia: the feed key,
    # Clayton's SKU). Works where the listing's name carries no number
    # ("DOGWOOD") or one too short to trust alone (Cavco's "28603A").
    FEED_KEYS = %w[cavco_floorplan_id feed_key].freeze

    def by_feed_key(vehicle)
      key = vehicle.catalog_source_key.to_s
      return nil if key.blank? || vehicle.condition.to_s.downcase == 'used'

      found = feed_keyed[key]
      found&.one? ? found.first : nil
    end

    # { feed key => [priced models] }, loaded once.
    def feed_keyed
      @feed_keyed ||= CatalogPlanVariant.active.where(id: priced_ids.to_a)
                                        .where(FEED_KEYS.map { |k| "external_ids ? '#{k}'" }.join(' OR ')).to_a
                                        .each_with_object(Hash.new { |h, k| h[k] = [] }) do |v, out|
        FEED_KEYS.filter_map { |k| v.external_ids[k].presence&.to_s }.uniq.each { |k| out[k] << v }
      end
    end

    # Links every unlinked feed home whose key names one priced model.
    # Returns [vehicle id, model number] pairs; dry_run links none.
    def link_by_feed_key_all(vehicles, dry_run: false)
      keys = feed_keyed.keys
      return [] if keys.empty?

      vehicles.where(catalog_plan_variant_id: nil, catalog_source_key: keys)
              .where("vehicles.condition IS NULL OR lower(vehicles.condition) <> 'used'")
              .find_each.filter_map do |vehicle|
        variant = by_feed_key(vehicle) or next
        vehicle.update_columns(catalog_plan_variant_id: variant.id, updated_at: Time.current) unless dry_run
        [vehicle.id, variant.model_number]
      end
    end

    # Up to three likely models, best first, with why.
    def suggest(vehicle)
      numbered = by_number(vehicle)
      return numbered.first(3).map { |v| variant_json(v).merge(reason: 'Same model number') } if numbered.any?

      text = vehicle.model.to_s
      named = variants.select { |v| (name = v.catalog_plan&.name.to_s.downcase).length >= 3 && text.downcase.include?(name) }
      length = text[/(\d{2})\s*['’]/, 1]&.to_i || vehicle.try(:length).to_i
      sized = named.select { |v| v.length_ft.to_i == length }
      code = building_code(vehicle)
      sized = sized.select { |v| v.building_code == code } if code
      list = sized.any? ? sized.map { |v| [v, "Same name and #{length}' long"] } : named.map { |v| [v, 'Same name'] }
      list.first(3).map { |v, why| variant_json(v).merge(reason: why) }
    end

    # Could a published book cover this home at all? New homes only (a used
    # home sells as it stands), from a builder or plant some book prices.
    # A home that cannot be covered gets no model picker.
    def coverable?(vehicle)
      return true if vehicle.catalog_plan_variant_id
      return false if vehicle.condition.to_s.downcase == 'used'

      words = vehicle.make.to_s.downcase.scan(/[a-z]{3,}/) - %w[homes home the]
      words.any? { |w| covered_words.include?(w) }
    end

    # Links every unlinked new home without a Champion id that surely is a
    # priced model: the one-time sweep for homes saved before #confident
    # existed. Returns [vehicle id, model number] pairs; dry_run links none.
    def link_all(vehicles, dry_run: false)
      vehicles.where(catalog_plan_variant_id: nil, champion_model_id: [nil, ''])
              .where.not(condition: 'used').where("model ~ '[0-9]{4}'").find_each.filter_map do |vehicle|
        variant = confident(vehicle) or next
        vehicle.update_columns(catalog_plan_variant_id: variant.id) unless dry_run
        [vehicle.id, variant.model_number]
      end
    end

    def variant_json(v)
      plan = v.catalog_plan
      { variant_id: v.id, name: [plan&.series, plan&.name].compact.join(' '), model_number: v.model_number,
        size: (v.width_ft && v.length_ft ? "#{v.width_ft}' x #{v.length_ft}'" : nil), building_code: v.building_code }
    end

    private

    def by_number(vehicle)
      text = vehicle.model.to_s.upcase.gsub(/[^A-Z0-9]/, '')
      return [] if text.length < MIN_NUMBER

      found = variants.select { |v| v.model_number.to_s.length >= MIN_NUMBER && text.include?(v.model_number) }
      # A HUD and a modular build can share a number; the home says which.
      by_code = found.select { |v| v.building_code == building_code(vehicle) }
      by_code.any? ? by_code : found
    end

    # A suggestion survives a size that disagrees (a recorded length often
    # includes the hitch); a link made without the dealer does not.
    def fits?(vehicle, variant)
      [[vehicle.try(:width), variant.width_ft], [vehicle.try(:length), variant.length_ft]].all? do |home, model|
        home.to_i.zero? || model.to_i.zero? || home.to_i == model.to_i
      end
    end

    # HUD, MOD or ANSI (a park model), the builds a price book prices; nil
    # when either HUD or MOD fits the home (HUD_MOD), so no build is ruled
    # out. Homes saved before building_code existed fall back to their
    # home type.
    def building_code(vehicle)
      code = vehicle.try(:building_code)
      return code if [BuildingCode::HUD, BuildingCode::MOD, BuildingCode::ANSI].include?(code)
      return nil if code.present?

      vehicle.try(:home_type).to_s.match?(/\bmod(ular)?\b/i) ? 'MOD' : 'HUD'
    end

    # Words naming a builder or plant that a published book prices:
    # "champion" from Champion Homes, "dutch" from the Topeka, Dutch Housing plant.
    def covered_words
      @covered_words ||= begin
        books = CatalogPriceBook.published.includes(:manufacturer, :factory)
        plants = Factory.where(id: CatalogPlan.where(id: variants.map(&:catalog_plan_id)).select(:factory_id))
        names = books.flat_map { |b| [b.manufacturer&.name, b.factory&.name] } + plants.pluck(:name)
        names.compact.flat_map { |n| n.downcase.scan(/[a-z]{3,}/) }.to_set - %w[homes home the housing]
      end
    end
  end
end

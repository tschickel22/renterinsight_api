# frozen_string_literal: true

module Truebuild
  # Photos of each catalog model from Champion's own site, so a buyer
  # designing a home sees the home: gallery shots tagged by room, elevations,
  # floor plans and the 3D tour.
  #
  # Champion's retailer feeds list the models a dealer sells, with Champion's
  # model id and photos whose file names often carry the factory model
  # number ("Prime-1676H32P01-Exterior"). A feed model links to our variants
  # by that model id, else by a model number in its photos when the series
  # agrees too: Champion's photos are sometimes labelled with another model's
  # number, and a number alone would hang the wrong kitchen on a home.
  module ModelMedia
    module_function

    # Retailer codes whose feeds are read: every Champion retailer a dealer
    # has connected, plus two active dealers' codes (Factory Direct Homes
    # Center and Heartland Homes) so the catalog has photos before any
    # dealer on this environment connects one.
    DEFAULT_RETAILERS = %w[2264IN 0551KS].freeze
    ROOMS = {
      'kitchen' => /kitchen|island|pantry/i, 'bath' => /bath|shower|vanity|lav\b/i, 'bedroom' => /bed ?room|primary|master|closet/i,
      'living' => /living|family|den|great ?room|fireplace/i, 'dining' => /dining/i, 'laundry' => /laundry|utility|mud/i,
      'exterior' => /exterior|front|porch|elevation|rendering/i
    }.freeze

    # catalog: fetches Champion's public catalog near a plant (catalog_page);
    # specs pass their own.
    def refresh!(manufacturer, client_class: Scrapers::ChampionImsClient, catalog: method(:catalog_page))
      variants = CatalogPlanVariant.where(manufacturer_id: manufacturer.id).includes(:catalog_plan).to_a
      by_champion_id = variants.group_by { |v| v.external_ids['champion_model_id'] }.except(nil)
      by_number = variants.group_by(&:model_number)
      linked = 0
      fed = {} # variant id => the feed's media, for its other sizes

      feed_homes(client_class, manufacturer, catalog).each do |home|
        same_series = variants.select { |v| series_agrees?(v, home) }
        named = same_series.select { |v| name_agrees?(v, home) }
        # "Barkley Reverse Aisle" is Barkley mirrored: its photos fit.
        named = same_series.select { |v| name_agrees?(v, home, prefix: true) } if named.empty?
        # A number in the photos names the size photographed, unless it names
        # another plan: Champion labels Aspire Easton's photos with Belvidere's
        # 2856H32392, which left Easton without photos and could hang its
        # kitchen on Belvidere. Then the model's own name decides.
        numbered = numbers_in(home).flat_map { |n| Array(by_number[n]) }.select { |v| series_agrees?(v, home) }
        numbered = [] if named.any? && (numbered & named).empty?
        matches = Array(by_champion_id[home['id']]) | (numbered.any? ? numbered : named)
        if matches.empty?
          linked += 1 if add_unpriced!(manufacturer, home, variants, client_class)
          next
        end
        retire_unpriced!(home, matches)

        media = media_for(home, client_class)
        matches.each do |v|
          v.update_columns(media: v.media_from_feed(media), external_ids: v.external_ids.merge('champion_model_id' => v.external_ids['champion_model_id'] || home['id'],
                                                                            'champion_slug' => v.external_ids['champion_slug'] || home['slug']),
                           updated_at: Time.current)
          fed[v.id] = media
        end
        linked += matches.size
      end
      share_with_sizes!(variants, fed)
      linked
    end

    # A model Champion's site lists for a plant we have loaded, with photos,
    # that no price book prices (Aspire 184 at Topeka, Prime Grand 043 at
    # Decatur): added to the catalog so buyers can design it with the plant's
    # options and finishes, and ask the dealer for the price. The model number
    # comes from its photos; without one, a stand-in from its name.
    def add_unpriced!(manufacturer, home, variants, client_class)
      return nil unless manufacturer

      factory = manufacturer.factories.find { |f| f.city.present? && f.city.casecmp?(home['factoryBrandCity'].to_s) }
      like = factory && variants.find { |v| v.catalog_plan&.factory_id == factory.id && series_agrees?(v, home) }
      return nil unless like

      media = media_for(home, client_class)
      return nil if Array(media['photos']).empty?

      series = like.catalog_plan.series
      words = series.downcase.split
      name = home['name'].to_s.split.reject { |w| words.include?(w.downcase) || w.match?(/\A\d{3}\z/) }.join(' ').presence || home['name'].to_s
      number = numbers_in(home).first || home['slug'].to_s.upcase.delete('^A-Z0-9')
      parsed = Catalog::ModelNumber.parse(number)
      code = parsed.building_code || (BuildingCode.from_label(home.dig('buildingCode', 'code')) == BuildingCode::MOD ? 'MOD' : 'HUD')
      plan = CatalogPlan.find_or_create_by!(manufacturer: manufacturer, series: series, slug: name.parameterize) do |p|
        p.name = name
        p.factory = factory
        p.status = 'active'
      end
      CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: manufacturer, model_number: number, building_code: code,
                                 width_ft: parsed.width_ft, length_ft: parsed.length_ft, beds: home['numberOfBeds'],
                                 baths: home['numberOfBaths'], square_feet: home['squareFeet'], media: media,
                                 external_ids: { 'champion_model_id' => home['id'], 'champion_slug' => home['slug'],
                                                 'champion_name' => home['name'], 'champion_only' => true })
    rescue ActiveRecord::RecordInvalid => e
      Rails.logger.warn("[ModelMedia] could not add #{home['name']}: #{e.message.first(200)}")
      nil
    end

    # A book now prices a model that was Champion's only: the stand-in
    # retires and the homes on lots move to the priced model.
    def retire_unpriced!(home, matches)
      return if matches.all?(&:champion_only?)

      CatalogPlanVariant.active.where("external_ids->>'champion_model_id' = ?", home['id']).select(&:champion_only?).each do |v|
        v.update_columns(status: 'discontinued', updated_at: Time.current)
        Vehicle.where(catalog_plan_variant_id: v.id).update_all(catalog_plan_variant_id: nil)
      end
      Catalog::PriceBooks::InventoryLinker.link_all([home['id']])
    end

    # Champion photographs one size of a plan. Its other sizes, its HUD and
    # modular builds (2856H32168, 2860H32168, 2860M32168: one plan, Bay Port)
    # and its reverse aisle ("Barkley Reverse Aisle" is Barkley mirrored) are
    # the same home, so they show its photos and floor plans: tagged
    # shared_from, and never over a model's own photos.
    def share_with_sizes!(variants, fed)
      return 0 if fed.empty?

      by_id = variants.index_by(&:id)
      shared = 0
      variants.each do |v|
        next if fed.key?(v.id)
        next if Array(v.media.to_h['photos']).any? && v.media.to_h['shared_from'].blank?

        source = fed.keys.map { |id| by_id[id] }.find { |src| same_home?(src, v) }
        next unless source

        v.update_columns(media: v.media_from_feed(fed[source.id].merge('shared_from' => source.model_number)), updated_at: Time.current)
        shared += 1
      end
      shared
    end

    def same_home?(source, variant)
      a = source.catalog_plan
      b = variant.catalog_plan
      return false unless a && b && a.series == b.series && a.factory_id == b.factory_id
      return true if a.id == b.id

      b.name.to_s.downcase.squish == "#{a.name.to_s.downcase.squish} reverse aisle"
    end

    # Retailers' feeds list only what those retailers stock; Champion's public
    # catalog lists every model a plant builds (most of a price book's models
    # have no retailer feed photos otherwise).
    def feed_homes(client_class, manufacturer = nil, catalog = method(:catalog_page))
      codes = (ChampionImsRetailer.distinct.pluck(:retailer_navision_id) + DEFAULT_RETAILERS).map(&:upcase).uniq
      ims = codes.flat_map { |code| client_class.new(navision_id: code).fetch_all }
      (ims + catalog_homes(manufacturer, ims, catalog)).uniq { |h| h['id'] }
    end

    # The catalog answers by distance from a place, so each plant is asked for
    # near its own town, under its brand, keeping only that plant's homes.
    # A plant's town and state come from the feeds' homes when not set.
    def catalog_homes(manufacturer, ims_homes, catalog)
      return [] unless manufacturer

      locate_factories!(manufacturer, ims_homes)
      # A plant builds under its own brand and the manufacturer's: Topeka
      # builds Dutch Housing's Aspire and Champion Homes' Genesis.
      manufacturer.factories.where.not(city: [nil, '']).where.not(state: [nil, '']).flat_map do |f|
        [f.brand, manufacturer.name].compact.map { |b| b.to_s.parameterize }.uniq.flat_map do |brand|
          Array(catalog.call(brand, "#{f.city}, #{f.state}"))
            .select { |h| h['factoryBrandCity'].to_s.casecmp?(f.city.to_s) && h['factoryBrandState'].to_s.casecmp?(f.state.to_s) }
        rescue StandardError => e
          Rails.logger.warn("[ModelMedia] Champion catalog near #{f.name} (#{brand}): #{e.message}")
          []
        end
      end
    end

    # "Topeka, Dutch Housing" is the Dutch Housing plant in the town a feed's
    # home names (factoryBrandCity Topeka, factoryBrandState IN).
    def locate_factories!(manufacturer, ims_homes)
      manufacturer.factories.select { |f| f.city.blank? || f.state.blank? }.each do |f|
        town = f.name.to_s.split(',').first.to_s.strip
        home = ims_homes.find do |h|
          h['factoryBrandCity'].to_s.casecmp?(town) && h['factoryBrandState'].present? &&
            h['factoryBrand'].to_s.downcase.include?(f.brand.to_s.downcase.split.first.to_s)
        end
        f.update_columns(city: home['factoryBrandCity'], state: home['factoryBrandState'], updated_at: Time.current) if home
      end
    end

    def catalog_page(brand_slug, location)
      uri = URI(Catalog::PriceBooks::LinkSources::CHAMPION_ENDPOINT)
      uri.query = URI.encode_www_form('Radius' => 150, 'BrandSlug' => brand_slug, 'Location' => location,
                                      'pagination-limit' => 500, 'pagination-page' => 1)
      Array(Catalog::PriceBooks::LinkSources.get_json(uri)['data'])
    end

    # Model numbers printed in the feed's photo file names.
    def numbers_in(home)
      Array(home['images']).flat_map { |i| "#{i['assetPath']} #{i['path']}".scan(/\d{4}\s*[HM]\s*\d\d[0-9A-Z]{3}/i) }
                           .map { |n| Catalog::ModelNumber.normalize(n) }.uniq
    end

    def series_agrees?(variant, home)
      words = variant.catalog_plan.series.to_s.downcase.split - %w[champion homes of the]
      text = "#{home['seriesName']} #{home['name']}".downcase
      words.any? { |w| text.match?(/\b#{Regexp.escape(w)}\b/) }
    end

    # "Aspire Winston" is our Aspire plan Winston; "Prime Grand 043" our Prime Grand.
    def name_agrees?(variant, home, prefix: false)
      series_words = variant.catalog_plan.series.to_s.downcase.split
      home_name = (home['name'].to_s.downcase.split - series_words).join(' ').gsub(/\b\d{3}\b/, '').squish
      plan_name = (variant.catalog_plan.name.to_s.downcase.split - series_words).join(' ').squish
      return false if plan_name.length < 3 || home_name.length < 3

      prefix ? plan_name.start_with?("#{home_name} ") : home_name == plan_name
    end

    def media_for(home, client_class)
      pdp = client_class.new(navision_id: DEFAULT_RETAILERS.first).fetch_pdp_media(home['slug'])
      # The listing's own images include the floor plan render
      # ("Main_0003_3268H32396-"): a floor plan, never a gallery photo.
      feed_plans, feed_photos = Array(home['images']).map { |i| i['path'] }.compact.partition { |u| floor_plan_url?(u) }
      # The page and the feed spell one photo two ways ("kitchen%20(1)", "kitchen (1)").
      gallery = (Array(pdp[:gallery]) + feed_photos).uniq { |u| u.gsub('%20', ' ') }.reject { |u| floor_plan_url?(u) }
      {
        'source' => 'champion', 'slug' => home['slug'], 'name' => home['name'], 'plant' => home['factoryBrand'],
        'photos' => gallery.map { |url| { 'url' => url, 'room' => room_for(url) } },
        'elevations' => Array(pdp[:elevations]), 'floor_plans' => (Array(pdp[:floor_plans]) + feed_plans).uniq,
        'matterport_url' => pdp[:matterport_url], 'video_url' => pdp[:video_url], 'fetched_at' => Time.current.iso8601
      }.compact
    end

    # Champion names the floor plan render "Main" several ways:
    # "Main_0003_3268H32396-", "Main-_0000s_0012_2440H32382",
    # "Aspire_0023_2852H32172-Main", "043-prime-crest-043-main-image" (and
    # "-main-imgae"). Filed as photos, 40 Aspire and 17 Prime models looked
    # photographed with nothing to draw on. A room photo can say main too
    # ("1656H22208-VS-Living-Room-main"), so only one naming no room.
    MAIN_IMAGE = /(?:\A|[-_])main(?:[-_]|\z)/i

    def floor_plan_url?(url)
      name = url.to_s.split('/').last.to_s
      return true if name.match?(/\AMain_\d/i) || name.downcase.include?('-standard') || name.downcase.include?('floorplan')

      name.match?(MAIN_IMAGE) && room_for(url).nil?
    end

    def room_for(url)
      name = URI.decode_www_form_component(url.to_s.split('/').last.to_s) rescue url.to_s
      ROOMS.find { |_, pattern| name.match?(pattern) }&.first
    end
  end
end

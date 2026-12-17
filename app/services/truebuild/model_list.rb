# frozen_string_literal: true

module Truebuild
  # Every model a dealer can offer through TrueBuild, for a "Design your home"
  # block on their site: plans with a photo, sizes, and a starting price or
  # monthly estimate as the dealer shows prices. Cached per dealer; the key
  # moves when their rules, terms or the published books change.
  class ModelList
    # site_prices: as BuyerCatalog (the site's "Show asking prices" switch).
    def initialize(company, site_prices: nil)
      @company = company
      @site_prices = site_prices
      @terms = DealerCatalogTerm.effective(company, nil)
      @payments = PaymentEstimate.new(company)
    end

    # factory_ids, series: only those (a dealer showing the factories they
    # had drawn). trueview_only: only models whose TrueView is drawn. Every
    # plan says whether its TrueView is ready, for a badge.
    def call(manufacturer_id: nil, factory_ids: nil, series: nil, trueview_only: false)
      # Only manufacturers with a published book: an arbitrary id must not
      # force a fresh, expensive build on every request.
      manufacturer_id = nil unless manufacturer_id.blank? || CatalogPriceBook.published.exists?(manufacturer_id: manufacturer_id)
      manufacturer_id = manufacturer_id.presence&.to_i
      plans = Rails.cache.fetch(cache_key(manufacturer_id), expires_in: 30.minutes) { build(manufacturer_id) }
      factory_ids = Array(factory_ids).map(&:to_i).reject(&:zero?)
      series = Array(series).map(&:to_s).reject(&:blank?)
      plans = plans.select { |p| factory_ids.include?(p[:factory_id]) } if factory_ids.any?
      plans = plans.select { |p| series.include?(p[:series]) } if series.any?
      plans = with_sale(plans)
      ready = self.class.trueview_ready(plans.flat_map { |p| p[:variants].map { |v| v[:id] } })
      plans = plans.map do |p|
        variants = p[:variants].map { |v| v.merge(trueview: ready.include?(v[:id])) }
        # TrueView only: only the sizes it is drawn for, so a buyer never
        # opens one that falls back to plain photos.
        variants = variants.select { |v| v[:trueview] } if trueview_only
        p.merge(variants: variants, trueview: variants.any? { |v| v[:trueview] })
      end
      trueview_only ? plans.select { |p| p[:trueview] } : plans
    end

    # Models whose TrueView is drawn: every photo it draws on has finishes
    # drawn, under any cut. Only rooms the model offers a finish for count:
    # Lewistown's Independence (2026-12-16) offers only exterior packages,
    # and its kitchen and bath photos, with nothing to draw, held every
    # Independence home out of Design Your Home. A new Layer::VERSION re-cuts drawings a model
    # already has; counting only the current cut emptied Design Your Home
    # on every bump until each model was visited again. Cached briefly; a
    # factory run moves it.
    def self.trueview_ready(variant_ids)
      return Set.new if variant_ids.empty?

      Rails.cache.fetch("truebuild:trueview_ready:v4:#{Digest::SHA256.hexdigest(variant_ids.sort.join(','))[0, 16]}", expires_in: 10.minutes) do
        variants = CatalogPlanVariant.where(id: variant_ids).to_a
        photos = variants.to_h do |v|
          rooms = Trueview::Buyer.rooms_with_finishes(v)
          [v.id, Trueview::PhotoChoice.photos(v).select { |room, _| rooms.include?(room) }.map(&:last)]
        end
        urls = photos.values.flatten.uniq
        drawn = TruebuildRender.done.where(purpose: 'layer', model_key: Trueview::Buyer::MODEL, source_url: urls)
                               .distinct.pluck(:source_url).to_set
        drawn |= nothing_to_draw(urls.reject { |u| drawn.include?(u) })
        photos.select { |_, urls| urls.any? && urls.all? { |u| drawn.include?(u) } }.keys.to_set
      end
    end

    # Photos where every surface was outlined and found not there: nothing
    # will ever be drawn on them, so they must not hold a model out. Gem's
    # Peridot (2026-12-16) offers only a bath floor, and its bath photo shows
    # the tub, toilet and vanity with no floor in frame; the outline check
    # said so (present: false), and the home was never designable. An
    # outline turned down (present, but a poor fit) is not this: that
    # surface is there and still waits for an outline. A photo still being
    # drawn waits too.
    def self.nothing_to_draw(urls)
      return Set.new if urls.empty?

      masks = TruebuildSurfaceMask.where(version: Trueview::Surfaces::VERSION, source_url: urls).group_by(&:source_url)
      busy = TruebuildRender.where(purpose: 'layer', source_url: masks.keys, status: %w[queued running]).distinct.pluck(:source_url).to_set
      masks.select do |url, ms|
        !busy.include?(url) && ms.all? { |m| m.status == 'done' && m.coverage.to_f.zero? && absent?(m) }
      end.keys.to_set
    end

    def self.absent?(mask)
      seen = mask.usage['presence'].presence || Array(mask.usage['attempts']).last.to_h
      seen['present'] == false
    end

    # The factories and series a dealer's models come from, to choose what a
    # site shows.
    def facets(manufacturer_id: nil)
      plans = call(manufacturer_id: manufacturer_id)
      # By brand, never by plant name: a brand's factories travel together.
      factories = Factory.where(id: plans.map { |p| p[:factory_id] }.compact.uniq).includes(:manufacturer).to_a
      brands = factories.group_by(&:brand).map do |brand, fs|
        ids = fs.map(&:id)
        { name: brand, factory_ids: ids, models: plans.count { |p| ids.include?(p[:factory_id]) } }
      end
      { brands: brands.sort_by { |b| b[:name].to_s },
        series: plans.group_by { |p| p[:series] }.reject { |s, _| s.blank? }
                     .map { |s, ps| { name: s, factory_ids: ps.map { |p| p[:factory_id] }.uniq, models: ps.size } }.sort_by { |s| s[:name] },
        trueview_ready: plans.count { |p| p[:trueview] } }
    end

    private

    # Prices with the storewide sale on them (HomeSale), outside the cache: a
    # sale starts and ends by its dates with nothing here changing.
    #   starting_price what a buyer pays now, regular_price the one to cross out
    def with_sale(plans)
      sales = {} # one per builder
      running = StorewideSale.shows_prices?(@company)
      plans.map do |p|
        starting, home, variant_id, maker = p[:cheapest]
        sales[maker] = HomeSale.for(@company, variant: CatalogPlanVariant.find(variant_id)) if running && starting && !sales.key?(maker)
        off = running && starting ? sales[maker]&.off(home) : nil
        now = off ? (starting.to_d - off.to_d).round(2).to_f : starting
        p.except(:cheapest).merge(starting_price: show_prices? ? now : nil, regular_price: (starting if show_prices? && off),
                                  starting_monthly: show_monthly? && now ? @payments.monthly(now) : nil)
      end
    end

    def build(manufacturer_id)
      books = CatalogPriceBook.published
      books = books.where(manufacturer_id: manufacturer_id) if manufacturer_id
      priced = CatalogPlanVariant.where(id: CatalogVariantPrice.where(catalog_price_book_id: books.select(:id)).select(:catalog_plan_variant_id))
      # Models with no factory price (Timber Creek, Champion-only models) are
      # listed too, priced on request: only priced ones were, so a whole
      # unpriced line was missing from Floor Plans while its homes could be
      # designed. A dealer who has not set up pricing offers only those, as
      # on the lot (BuyerCatalog.designable_homes).
      unpriced = CatalogPlanVariant.where("catalog_plan_variants.external_ids ?| array['champion_only','unpriced']")
      unpriced = unpriced.where(manufacturer_id: manufacturer_id) if manufacturer_id
      scope = BuyerCatalog.pricing_set_up?(@company) ? priced.or(unpriced) : unpriced
      variants = scope.where(status: 'active').includes(:catalog_plan, :manufacturer).to_a

      # Only factories a platform admin gave this dealer, while released (E64).
      offered = DealerFactories.offered_ids(@company)
      makers = DealerFactories.offered_manufacturer_ids(offered)
      variants = variants.select { |v| DealerFactories.offered?(@company, v, offered, makers) }

      variants.group_by(&:catalog_plan).filter_map do |plan, vs|
        priced = vs.filter_map { |v| (r = base_retail(v)) ? [v, r] : nil }
        # No retail for any size: nothing a buyer can price, unless it has no factory price at all.
        next if priced.empty? && vs.none?(&:unpriced?)

        cheapest = priced.min_by { |_, r| r.first }
        media = vs.map(&:shown_media).find { |m| m.present? && (Array(m['photos']).any? || Array(m['elevations']).any?) } || {}
        {
          plan_id: plan.id, name: plan.name, series: plan.series, manufacturer: vs.first.manufacturer&.name, factory_id: plan.factory_id,
          image: card_photo(media),
          # For a builder's floor plan cards, which lead with the plan drawing.
          floor_plan: vs.lazy.map { |v| Array(v.shown_media['floor_plans']).first }.find(&:present?),
          photo_count: Array(media['photos']).size, tour: vs.any? { |v| v.shown_media['matterport_url'].present? },
          beds: vs.map(&:beds).compact.uniq.sort, baths: vs.map { |v| v.baths&.to_f }.compact.uniq.sort,
          square_feet: vs.map(&:square_feet).compact.uniq.sort,
          sizes: vs.filter_map { |v| "#{v.width_ft}' x #{v.length_ft}'" if v.width_ft && v.length_ft }.uniq,
          # Taken out by #with_sale, which sets the prices a buyer sees.
          cheapest: cheapest && [*cheapest.last, cheapest.first.id, cheapest.first.manufacturer_id],
          variants: vs.sort_by { |v| [v.width_ft.to_i, v.length_ft.to_i, v.model_number] }
                      .map { |v| { id: v.id, model_number: v.model_number, building_code: v.building_code, beds: v.beds,
                                   baths: v.baths&.to_f, width_ft: v.width_ft, length_ft: v.length_ft, square_feet: v.square_feet } }
        }
      end.sort_by { |p| [p[:image] ? 0 : 1, p[:series].to_s, p[:name].to_s] } # photographed homes lead
    end

    # The card's picture: the outside of the home, else its kitchen, else
    # whatever photo there is. A bath or closet first read as the home on
    # Floor Plans. Nil when there is no photo; the card then shows the plan.
    def card_photo(media)
      photos = Array(media['photos'])
      Array(media['elevations']).first ||
        photos.find { |p| p['room'] == 'exterior' }&.dig('url') ||
        photos.find { |p| p['room'] == 'kitchen' }&.dig('url') ||
        photos.dig(0, 'url')
    end

    # [starting price, the home's own part of it], or nil when unpriced.
    def base_retail(variant)
      lines = PricingEngine.new(company: @company, variant: variant, include_freight: false).call.lines
      starting = BuyerCatalog.starting_retail(lines)
      starting && [starting, lines.find { |l| l[:kind] == 'base' }&.dig(:retail)]
    rescue ArgumentError
      nil
    end

    def show_prices? = @site_prices.nil? ? (StorewideSale.shows_prices?(@company) || BuyerCatalog::SHOWS_PRICES.include?(@terms.price_display)) : @site_prices
    def show_monthly? = @site_prices != false && BuyerCatalog::SHOWS_MONTHLY.include?(@terms.price_display) && @payments.enabled?

    def cache_key(manufacturer_id)
      stamp = [@company.dealer_markup_rules.maximum(:updated_at), @company.dealer_catalog_terms.maximum(:updated_at),
               @company.truebuild_addons.maximum(:updated_at),
               @company.dealer_price_book_adoptions.maximum(:updated_at), CatalogPriceBook.published.maximum(:published_at),
               CatalogPlanVariant.maximum(:updated_at), @company.updated_at,
               @company.dealer_factories.maximum(:updated_at), Factory.maximum(:updated_at)].map { |t| t&.to_i }.join('-')
      # The count too: removing a dealer's factory leaves no newer timestamp.
      stamp += "-#{@company.dealer_factories.count}"
      "truebuild:models:v5:#{@company.id}:#{manufacturer_id}:#{stamp}#{":site-#{@site_prices}" unless @site_prices.nil?}"
    end
  end
end

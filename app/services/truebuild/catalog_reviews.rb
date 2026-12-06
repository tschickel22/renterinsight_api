# frozen_string_literal: true

module Truebuild
  # What the catalog feeds changed on TrueBuild dealers' lots, as questions
  # for a platform admin (Settings, Integrations, Catalog Changes), with an
  # email when there are new ones:
  #
  #   new      a home came in on a TrueBuild dealer's lot whose model is not
  #            in TrueBuild yet (not drawn, or no model matched it). Build it,
  #            or skip it. Each says whether the factory's finishes are
  #            loaded, or the admin has to send the decor sheet.
  #   removed  a feed took the last home of a TrueBuild model off every
  #            TrueBuild dealer's lot. Remove the model from TrueBuild, or
  #            keep it. Nothing is removed without that answer.
  #
  # A dealer counts while it has TrueBuild (the configurator module) and the
  # home's factory is given to it. Each model is asked about once; it is
  # asked again only after the other question (removed, then back).
  module CatalogReviews
    module_function

    FEEDS = NewHomes::FEEDS.keys
    IN_STOCK = (Vehicle::ON_LOT_STATUSES - ['sold']).freeze # a built home on a lot, not one to order
    REMOVED_KEY = 'truebuild_removed_models' # platform Setting: variant ids an admin took out of TrueBuild

    # From the daily digest's window. Returns the reviews it opened; the
    # digest's one email carries them (NewHomes.notify!).
    def sweep!(since, now)
      customers = customer_factories
      return [] if customers.empty?

      new_homes(since, now, customers) + removed_homes(since, now, customers)
    end

    # { company_id => [factory ids given to it] } for every dealer with TrueBuild.
    def customer_factories
      given = DealerFactory.joins(:factory).merge(Factory.truebuild_released).pluck(:company_id, :factory_id)
                           .group_by(&:first).transform_values { |rows| rows.map(&:last) }
      Company.where(id: given.keys).select { |c| c.has_module?(BuyerCatalog::MODULE) }.to_h { |c| [c.id, given[c.id]] }
    end

    def new_homes(since, now, customers)
      homes = Vehicle.where(source: FEEDS, is_deleted: false, created_at: since...now, company_id: customers.keys)
                     .includes(catalog_plan_variant: :catalog_plan).to_a
      homes = homes.select { |h| counts?(h, customers) }
      variants = homes.filter_map(&:catalog_plan_variant).uniq
      drawn = ModelList.trueview_ready(variants.map(&:id))
      homes = homes.reject do |h|
        v = h.catalog_plan_variant
        v && (drawn.include?(v.id) || v.status != 'active') # in TrueBuild already, or taken out on purpose
      end
      homes.group_by { |h| key_for(h) }.filter_map do |key, list|
        come_back!(key)
        next if last_asked(key)&.kind == 'new'

        variant = list.first.catalog_plan_variant
        TruebuildCatalogReview.create!(
          kind: 'new', subject_key: key, catalog_plan_variant: variant, catalog_source_id: list.first.catalog_source_id,
          name: variant ? NewHomes.name(variant) : home_name(list.first),
          company_ids: list.map(&:company_id).uniq, vehicle_ids: list.map(&:id), details: facts(variant)
        )
      end
    end

    def removed_homes(since, now, customers)
      gone = Vehicle.where(source: FEEDS, is_deleted: true, deleted_at: since...now, company_id: customers.keys)
                    .where.not(catalog_plan_variant_id: nil).includes(catalog_plan_variant: :catalog_plan).to_a
      gone = gone.select { |h| counts?(h, customers) && h.catalog_plan_variant.status == 'active' }
      gone.group_by(&:catalog_plan_variant).filter_map do |variant, list|
        key = "variant:#{variant.id}"
        # Still on some TrueBuild dealer's lot from a feed, or one is in stock somewhere: nothing to ask.
        next if Vehicle.where(source: FEEDS, is_deleted: false, catalog_plan_variant_id: variant.id, company_id: customers.keys).exists?
        next if in_stock?(variant)
        next if last_asked(key)&.kind == 'removed'

        TruebuildCatalogReview.create!(
          kind: 'removed', subject_key: key, catalog_plan_variant: variant, catalog_source_id: list.first.catalog_source_id,
          name: NewHomes.name(variant), company_ids: list.map(&:company_id).uniq, vehicle_ids: list.map(&:id),
          details: facts(variant)
        )
      end
    end

    # A home counts for a dealer whose TrueBuild has the home's factory. A
    # home no model matched has no factory yet: it counts for any TrueBuild dealer.
    def counts?(home, customers)
      factory_id = home.catalog_plan_variant&.catalog_plan&.factory_id
      factory_id.nil? || customers.fetch(home.company_id, []).include?(factory_id)
    end

    def key_for(home)
      return "variant:#{home.catalog_plan_variant_id}" if home.catalog_plan_variant_id

      "home:#{home.catalog_source_id}:#{home_name(home).downcase}"
    end

    def home_name(home) = [home.make, home.model].compact_blank.join(' ').squish.presence || "Home #{home.id}"

    def last_asked(key) = TruebuildCatalogReview.where(subject_key: key).order(:id).last

    # A removal still waiting when the model comes back on a lot needs no answer.
    def come_back!(key)
      TruebuildCatalogReview.pending.where(kind: 'removed', subject_key: key)
                            .update_all(status: 'resolved', decided_at: Time.current, updated_at: Time.current)
    end

    # What the admin needs to answer: is it priced, drawn, photographed, and
    # are its factory's finishes loaded or do they have to come from the admin.
    def facts(variant)
      return { 'matched' => false, 'finishes' => 'unknown' } unless variant

      plan = variant.catalog_plan
      factory = plan&.factory_id && Factory.find_by(id: plan.factory_id)
      swatches = CatalogSwatch.where(manufacturer_id: variant.manufacturer_id, factory_id: [plan&.factory_id, nil].uniq).count
      {
        'matched' => true, 'factory' => factory&.name, 'factory_id' => factory&.id, 'series' => plan&.series,
        'model_number' => variant.model_number,
        'priced' => CatalogPlanVariant.designable.exists?(variant.id),
        'drawn' => ModelList.trueview_ready([variant.id]).include?(variant.id),
        'photos' => Array(variant.shown_media['photos']).size,
        'swatches' => swatches, 'finishes' => swatches.positive? ? 'loaded' : 'needed'
      }
    end

    # build: a batch factory run draws it, at its estimate. skip: nothing.
    # remove: out of TrueBuild (and kept out through new price books). keep: nothing.
    def decide!(review, action, by:)
      raise ArgumentError, 'Already answered' unless review.pending?

      allowed = review.kind == 'new' ? %w[build skip] : %w[remove keep]
      raise ArgumentError, "#{action} is not an answer to this" unless allowed.include?(action)

      attrs = { status: action, decided_by: by, decided_at: Time.current }
      case action
      when 'build' then attrs[:factory_run_id] = build!(review, by).id
      when 'remove' then remove!(review.catalog_plan_variant)
      end
      review.update!(attrs)
      review
    end

    def build!(review, by)
      variant = review.catalog_plan_variant or raise ArgumentError, 'No model matched this home yet, so there is nothing to draw'
      raise ArgumentError, 'It has no factory prices yet, so buyers could not configure it' unless CatalogPlanVariant.designable.exists?(variant.id)

      cost = Trueview::FactoryRun.estimate([variant], batch: true)[:totals][:cost_usd].to_f
      raise ArgumentError, 'It has no photos to draw' unless cost.positive?

      budget = (cost * 1.1 * 20).ceil / 20.0 # a little room, to the nickel
      Trueview::FactoryRun.start!([variant], budget_usd: budget, scope: { manufacturer_id: variant.manufacturer_id }, by: by, batch: true)
    end

    def removed_ids = Array(Setting.get('platform', nil, REMOVED_KEY, [])).map(&:to_i)

    def remove!(variant)
      raise ArgumentError, 'No model to remove' unless variant

      Setting.set('platform', nil, REMOVED_KEY, (removed_ids | [variant.id]).sort)
      variant.update!(status: 'discontinued')
    end

    # Undoing a removal: the model is back in TrueBuild.
    def restore!(review)
      raise ArgumentError, 'Only a removed model can be put back' unless review.status == 'remove'

      variant = review.catalog_plan_variant
      Setting.set('platform', nil, REMOVED_KEY, removed_ids - [variant.id])
      variant.update!(status: 'active')
      review.update!(status: 'pending', decided_by: nil, decided_at: nil)
    end

    # A home of the model built and on some dealer's lot: it stays in
    # TrueBuild and on price books whatever the feeds and books say.
    def in_stock?(variant)
      Vehicle.where(catalog_plan_variant_id: variant.id, is_deleted: false, status: IN_STOCK).exists?
    end

    # A price book dropped a model: TrueBuild and the lots follow it, so a
    # model that cannot be ordered is not offered to order anywhere. Its
    # to-order homes from the feeds leave the dealers' lots (not one a dealer
    # worked on: priced, on a deal, given a status). A home of it in stock
    # keeps the model in TrueBuild. Returns :kept_in_stock or :discontinued.
    def book_removed!(variant)
      orderable = Vehicle.where(catalog_plan_variant_id: variant.id, is_deleted: false, source: FEEDS, status: 'available_to_order')
      orderable.find_each do |home|
        next if home.has_dealer_activity? || home.sale_price.to_f.positive?

        home.update_columns(is_deleted: true, deleted_at: Time.current)
      end
      TruebuildCatalogReview.pending.where(subject_key: "variant:#{variant.id}")
                            .update_all(status: 'resolved', decided_at: Time.current, updated_at: Time.current)
      return :kept_in_stock if in_stock?(variant)

      variant.update!(status: 'discontinued')
      :discontinued
    end

    # After a price book publish, which makes every model it prices active
    # again: a model an admin removed stays removed.
    def apply_removed!
      ids = removed_ids
      return 0 if ids.empty?

      CatalogPlanVariant.where(id: ids, status: 'active').update_all(status: 'discontinued', updated_at: Time.current)
    end

    # For the digest's email.
    def title_part(reviews)
      added = reviews.count { |r| r.kind == 'new' }
      gone = reviews.size - added
      parts = []
      parts << "#{added} #{'model'.pluralize(added)} to build or skip" if added.positive?
      parts << "#{gone} #{'model'.pluralize(gone)} to remove or keep" if gone.positive?
      parts.join(' and ')
    end

    def lines(reviews)
      return [] if reviews.empty?

      added = reviews.select { |r| r.kind == 'new' }
      gone = reviews.select { |r| r.kind == 'removed' }
      out = ['To answer under Settings, Integrations, Catalog Changes (nothing is built or removed until you do):']
      out << "Build or skip: #{NewHomes.listed(added.map(&:name))}." if added.any?
      needed = added.count { |r| r.details['finishes'] == 'needed' }
      out << "#{needed} #{needed == 1 ? 'needs' : 'need'} the factory's finishes from you (no decor sheet loaded)." if needed.positive?
      out << "The feeds removed, so remove from TrueBuild or keep: #{NewHomes.listed(gone.map(&:name))}." if gone.any?
      out
    end
  end
end

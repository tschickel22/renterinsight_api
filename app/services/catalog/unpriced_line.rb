# frozen_string_literal: true

module Catalog
  # A factory's line loaded without prices: its models, finishes and decor
  # samples, so buyers design its homes and ask the dealer for the price.
  # Timber Creek (2026-10-18) sent a model sheet, an order form and a finishes
  # guide but no upgrade prices, and many factories will be the same.
  #
  # Read from a spec (a hash, as JSON) that names everything, so it is read
  # once by a person or a Claude Code session, not by the API. Loading it again
  # updates what it names and adds what is new; nothing is removed.
  #
  #   manufacturer: { name:, code: }
  #   factory: { name:, code:, city:, state: }
  #   book: { name: }
  #   groups: [{ key:, name:, position:, sets: [{ name:, options: [{ name:, standard:, swatch: { image_url:, hex:, page: } }] }] }]
  #   models: [{ number:, name:, series:, width_ft:, length_ft:, beds:, baths:, square_feet:, names: [], media: {},
  #              external_ids: {} }]
  #
  # external_ids ties a model to the manufacturer's own record of it, such as
  # Champion's champion_model_id (Skyline Leola, 2026-12-12), so the photo
  # linker (Truebuild::ModelMedia) matches it exactly, not by name.
  #
  # A finish not marked standard is an upgrade with no price (price on request).
  #
  # series: on a set or an option, offers it to that series' models only; "*"
  # on an option offers it to every series, whatever its set says. Clayton
  # Lewistown's Independence series (2026-12-14) offers only Flint or Clay
  # siding and white or black shutters, taken from the Gem decor; everything
  # else in the book is Gem only. Left out, a finish is offered to every model.
  #
  # parts: on an option, the finishes a package is made of, each drawn on its
  # own and laid together: [{ surface:, value:, swatch: }]. Clayton's Epic
  # Journey and Epic Experience (2026-12-16) sell the interior only as four
  # packages (main cabinets, countertops, accent wallboard, the island and
  # vanity colors), so a buyer picks a package, never a pairing Clayton does
  # not build. Each part's swatch is stored under its own surface.
  #
  # surface_notes: { "<TrueView surface>" => "what it is in this line's photos" },
  # stored on the book; TrueView outlines and checks this plant's photos by
  # these words instead of its own (Truebuild::Trueview::Surfaces.description).
  # Clayton's kitchen accent wall (2026-12-17) is the decorative wallboard
  # behind the range, not a painted wall. Keys are Surfaces' own surfaces
  # ("accent wall", "backsplash", ...).
  class UnpricedLine
    def self.load!(spec) = new(spec.deep_stringify_keys).load!

    def initialize(spec)
      @spec = spec
    end

    # => { manufacturer:, factory:, book:, options:, swatches:, models: } counts and records.
    def load!
      ActiveRecord::Base.transaction do
        @mfr = manufacturer
        @factory = factory
        @book = book
        options = @spec['groups'].to_a.sum { |g| load_group(g) }
        models = @spec['models'].to_a.map { |m| load_model(m) }
        { manufacturer: @mfr, factory: @factory, book: @book, options: options, swatches: @swatches.to_i, models: models.size }
      end
    end

    private

    def manufacturer
      m = @spec['manufacturer']
      Manufacturer.global.where('lower(name) = ?', m['name'].downcase).first ||
        Manufacturer.create!(name: m['name'], code: m['code'], industry_type: 'manufactured_home', active: true)
    end

    def factory
      f = @spec['factory']
      row = @mfr.factories.find_or_initialize_by(code: f['code'])
      row.update!(name: f['name'], city: f['city'], state: f['state'], is_active: true)
      row
    end

    # Published at once: it carries no prices to review, only what a buyer
    # can choose. A later priced book for the plant supersedes it.
    def book
      b = @spec['book']
      row = CatalogPriceBook.find_or_initialize_by(manufacturer: @mfr, factory: @factory, name: b['name'])
      row.status = 'published' if row.new_record?
      row.published_at ||= Time.current
      row.metadata = row.metadata.to_h.merge('unpriced' => true, 'loaded_by' => 'Catalog::UnpricedLine')
      notes = surface_notes
      notes.any? ? row.metadata['surface_notes'] = notes : row.metadata.delete('surface_notes')
      row.save!
      row
    end

    def surface_notes
      notes = @spec['surface_notes'].to_h.transform_values { |v| v.to_s.strip }.compact_blank
      unknown = notes.keys - Truebuild::Trueview::Surfaces::CATEGORIES.map(&:first)
      raise ArgumentError, "surface_notes names no TrueView surface: #{unknown.join(', ')}" if unknown.any?

      notes
    end

    def load_group(spec)
      group = CatalogOptionGroup.find_or_initialize_by(manufacturer: @mfr, factory: @factory, key: spec['key'])
      group.update!(name: spec['name'], position: spec['position'] || 0, selection_type: 'multiple')
      spec['sets'].to_a.sum do |set|
        set['options'].to_a.each { |o| load_option(group, set['name'], o, set['series']) }.size
      end
    end

    def load_option(group, set_name, spec, set_series = nil)
      key = "#{group.key}--#{set_name}-#{spec['name']}".parameterize
      option = CatalogOption.find_or_initialize_by(manufacturer: @mfr, key: key)
      parts = spec['parts'].to_a.map { |pt| { 'surface' => pt['surface'], 'value' => pt['value'] } }
      metadata = option.metadata.to_h.merge('color_set' => set_name)
      parts.any? ? metadata['parts'] = parts : metadata.delete('parts')
      option.update!(group: group, name: spec['name'], kind: 'color', status: 'active', metadata: metadata)
      price = CatalogOptionPrice.find_or_initialize_by(price_book: @book, option: option, catalog_plan_variant_id: nil)
      standard = spec['standard'] == true
      series = spec.key?('series') ? spec['series'] : set_series
      price.update!(is_standard: standard, dealer_cost: nil, series: series == '*' ? nil : series.presence,
                    source_ref: price.source_ref.to_h.merge('price_on_request' => !standard, 'loaded_by' => 'Catalog::UnpricedLine'))
      load_swatch(set_name, spec['name'], spec['swatch']) if spec['swatch'].present?
      spec['parts'].to_a.each { |pt| load_swatch(pt['surface'], pt['value'], pt['swatch']) if pt['swatch'].present? }
      option
    end

    def load_swatch(set_name, name, spec)
      swatch = CatalogSwatch.where(manufacturer: @mfr, factory: @factory)
                            .where('lower(set_name) = ? AND lower(name) = ?', set_name.downcase, name.downcase)
                            .first_or_initialize(set_name: set_name, name: name)
      swatch.update!(image_url: stored(spec['image_url']), hex: spec['hex'], page: spec['page'], note: spec['note'])
      @swatches = @swatches.to_i + 1
    end

    # A sample cropped in the session comes inline (data:image/jpeg;base64,...)
    # and is stored where the decor sheet reader stores its swatches.
    def stored(url)
      return url unless url.to_s.start_with?('data:')

      bytes = Base64.decode64(url.split(',', 2).last.to_s)
      s3 = S3UploadService.new
      key = "truebuild/swatches/#{@mfr.id}/#{Digest::SHA256.hexdigest(bytes)[0, 20]}.jpg"
      s3.s3_client.put_object(bucket: s3.bucket_name, key: key, body: bytes, content_type: 'image/jpeg')
      "https://#{s3.bucket_name}.s3.#{s3.region}.amazonaws.com/#{key}"
    end

    # A plan is found by series and name, which another plant of the same
    # manufacturer can share: Clayton Addison and Clayton Buckeye both build a
    # Tempo "Born To Run" (2026-12-16). Loading one plant must never move the
    # other's plan, so a plan that belongs to another factory stops the load.
    def load_model(spec)
      plan = CatalogPlan.find_or_initialize_by(manufacturer: @mfr, series: spec['series'], slug: spec['name'].parameterize)
      if plan.persisted? && plan.factory_id.present? && plan.factory_id != @factory.id
        raise ArgumentError, "#{spec['series']} #{spec['name']} is factory #{plan.factory_id}'s plan; give this line its own series"
      end

      plan.update!(name: spec['name'], factory: @factory, status: 'active')
      variant = CatalogPlanVariant.find_or_initialize_by(manufacturer: @mfr, series: spec['series'],
                                                         model_number: Catalog::ModelNumber.normalize(spec['number']))
      media = spec['media'].present? ? variant.media_from_feed(spec['media']) : variant.media
      variant.update!(catalog_plan: plan, building_code: spec['building_code'] || 'HUD', status: 'active',
                      width_ft: spec['width_ft'], length_ft: spec['length_ft'], beds: spec['beds'], baths: spec['baths'],
                      square_feet: spec['square_feet'], media: media,
                      external_ids: variant.external_ids.to_h.merge(spec['external_ids'].to_h)
                                           .merge('unpriced' => true, 'names' => Array(spec['names'])))
      variant
    end
  end
end

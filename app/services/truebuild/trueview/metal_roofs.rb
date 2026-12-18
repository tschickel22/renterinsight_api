# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # A metal roof is drawn once per photo, in the line's lightest color, and
    # the other colors are laid on that drawing by arithmetic.
    #
    # Each color drawn on its own went wrong on Cavco Phoenix's two sample
    # houses (run 78, 2026-12-18). Of 8, only the two Polar Whites passed: the
    # rest left gray shingles on the strip over the porch, grew roof vents or
    # a vent pipe, and came out washed (Country Red #612720 drawn 165,123,125;
    # Emerald Green #152c1f drawn 121,148,152). Four drawn again all grew
    # vents. Laid on the white roof, all were the sample's color with no vents
    # and the porch strip covered, for one drawing instead of four.
    module MetalRoofs
      module_function

      # A white roof's ribs show as faint shadows, and at their own strength
      # they vanish under a dark color. The fine light and shade (against its
      # own blur) is raised to this power; the broad light stays as it was.
      # Compared by eye on both houses: 1 left the green flat, 3 faint, 5 read as ribs.
      RIBS = 5
      BLUR = 6.0 / 1376 # of the photo's width: wider than a rib's shadow, narrower than a panel
      LAID = %w[queued running done rejected].freeze

      def roof?(selection) = Array(selection).size == 1 && Surfaces.metal_roof?(selection.first['surface'])

      # The plan entry drawn for a photo: its lightest metal roof color. nil
      # when there are not two colors with a sample to lay.
      def base(plan, photo)
        hexes = plan.select { |p| p[:photo] == photo && roof?(p[:selection]) }
                    .filter_map { |p| (hex = hex_of(p[:swatch_ids])) && [p, hex] }.uniq { |p, _| p[:key] }
        hexes.size > 1 ? hexes.max_by { |_, hex| WallStyles.lightness(hex) }.first : nil
      end

      # Laid on the lightest color's drawing once that passes, not drawn.
      def laid?(entry, plan)
        return false unless roof?(entry[:selection]) && hex_of(entry[:swatch_ids])

        drawn = base(plan, entry[:photo])
        !drawn.nil? && drawn[:key] != entry[:key]
      end

      def hex_of(swatch_ids) = CatalogSwatch.find_by(id: Array(swatch_ids).first)&.hex.presence

      # Queues the other colors on every photo of the run whose lightest one
      # passed. Nothing is drawn, so they go as their own jobs in a batch run
      # too. => how many.
      def queue_for_run!(run)
        photos = CatalogPlanVariant.where(id: run.variant_ids).flat_map { |v| PhotoChoice.photos(v).map(&:last) }.uniq
        rows = TruebuildRender.done.where(purpose: 'layer', source_url: photos).where.not(layer_url: nil)
                              .where("selection->0->>'surface' ILIKE '%metal roof%'").where("NOT usage ? 'roof_from'").order(:id)
                              .select { |r| roof?(r.selection) && r.usage['mask_version'].to_i >= Layer::VERSION }
        rows.index_by { |r| [r.source_url, r.selection_key] }.values.sum { |drawn| queue_colors!(run, drawn) }
      end

      def queue_colors!(run, drawn)
        variant = CatalogPlanVariant.find_by(id: drawn.catalog_plan_variant_id) or return 0
        plan = Buyer.new(nil, variant).plan
        return 0 unless base(plan, drawn.source_url)&.fetch(:key) == drawn.selection_key

        same = TruebuildRender.where(purpose: 'layer', source_url: drawn.source_url)
        have = same.where(status: LAID).where("usage->>'roof_from' = ?", drawn.id.to_s).pluck(:selection_key).to_set
        todo = plan.select { |p| p[:photo] == drawn.source_url && laid?(p, plan) && !have.include?(p[:key]) }.uniq { |p| p[:key] }
        todo.each do |p|
          # One drawn on its own before gives way to the laid one.
          same.where(selection_key: p[:key], status: %w[done rejected]).update_all(status: 'superseded', updated_at: Time.current)
          row = TruebuildRender.create!(catalog_plan_variant_id: variant.id, room: drawn.room, source_url: drawn.source_url, selection: p[:selection],
                                        selection_key: p[:key], model_key: drawn.model_key, provider: drawn.provider, model: 'tint', purpose: 'layer',
                                        status: 'queued', cost_usd: 0, prompt: p[:prompt],
                                        usage: { 'factory_run_id' => run.id, 'roof_from' => drawn.id, 'swatch_ids' => p[:swatch_ids] })
          TruebuildRenderJob.set(queue: :low).perform_later(row.id)
        end
        todo.size
      end

      # Lays one color. Shown or hidden by its check ('style'), never drawn instead.
      def lay!(render)
        drawn = TruebuildRender.find_by(id: render.usage['roof_from'])
        return failed!(render, 'the roof it is laid on is no longer shown') unless drawn&.status == 'done' && drawn.layer_url.present?

        source = Trueview.fetch_source(render.source_url)
        record = Surfaces.mask_for(render.source_url, source[:bytes], render.selection.first['surface'])
        hex = hex_of(render.usage['swatch_ids'])
        return failed!(render, 'no outline or no sample color') unless record&.present? && hex

        photo = Surfaces.rgb(Vips::Image.new_from_buffer(source[:bytes], ''))
        layer = Layer.fit(Vips::Image.new_from_buffer(Trueview.fetch_source(drawn.layer_url)[:bytes], ''), photo.width, photo.height)
        roofed = photo.composite2(layer, :over).extract_band(0, n: 3).cast(:uchar).copy(interpretation: :srgb)
        mask = Trueview.mask_image(record)
        painted = paint(roofed, mask, hex) or return failed!(render, 'the roof is too small to measure')
        cut = Layer.build(source[:bytes], painted, mask: mask, blocked: Trueview.blocked_image(record, source[:bytes]))
        SessionChecks.await!(render, kind: 'style', layer: cut, image: { bytes: painted, mime: 'image/png' }, usage: { 'tint_hex' => hex, 'tinted' => true })
        SessionChecks.api_verdict!(render) unless SessionChecks.session?(render)
        render
      end

      # => PNG bytes of the house with its metal roof in hex, or nil.
      def paint(roofed, mask, hex)
        mask = Layer.fit(mask.bands > 1 ? mask.extract_band(0) : mask, roofed.width, roofed.height) > 127
        linear = roofed.colourspace(:scrgb)
        light = Tint.luminance(linear)
        typical = Tint.median(mask.ifthenelse(light, 0), mask)
        return nil unless typical&.positive?

        # Blurred within the roof only, or the white fascia and the sky bleed over its edges.
        sigma = [BLUR * roofed.width, 1.0].max
        inside = mask.ifthenelse(1.0, 0.0).cast(:float)
        broad = (light * inside).gaussblur(sigma, precision: :float) / (inside.gaussblur(sigma, precision: :float) + 1e-4)
        broad = (broad < 1e-3).ifthenelse(1e-3, broad)
        shade = ((light / broad)**RIBS) * broad * (Tint::EXPOSURE / typical)
        shade = (shade < Tint::SHADE.min).ifthenelse(Tint::SHADE.min, shade)
        shade = (shade > Tint::SHADE.max).ifthenelse(Tint::SHADE.max, shade)
        painted = Vips::Image.bandjoin(Tint.target_linear(hex).map { |c| shade * c })
        painted = (painted > 1.0).ifthenelse(1.0, painted).cast(:float).copy(interpretation: :scrgb)
        mask.ifthenelse(painted, linear).colourspace(:srgb).cast(:uchar).pngsave_buffer
      end

      def failed!(render, why) = render.tap { |r| r.update!(status: 'failed', error: "Not laid: #{why}") }
    end
  end
end

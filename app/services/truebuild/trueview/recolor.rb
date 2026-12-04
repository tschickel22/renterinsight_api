# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # The finish already in the photo moved to the factory sample's color,
    # with no image model: inside the surface's outline (Surfaces), the
    # photo's Lab color is shifted and stretched until its average and spread
    # match the sample's. Planks, grain, door panels, perspective, light and
    # reflections all stay the photo's own, so a vinyl plank floor recolored
    # to Sandbar looks photographed, not pasted.
    #
    # Only where the photo's finish and the sample are the same kind (both
    # grained, or both plain): a white door recolored to oak is orange paint
    # with no grain, so it is drawn. A recolor is checked like a drawing; one
    # that fails is drawn instead (Trueview.perform!, Batch.submit!), as a
    # failed Tint is. Off until the platform setting trueview_recolor is on.
    # Measured 2026-12-01 on production outlines: four Live Oak floors over
    # a light oak plank floor, and three Live Oak woods over a brown vanity.
    module Recolor
      module_function

      SURFACES = %w[flooring cabinets countertop].freeze
      SETTING = 'trueview_recolor'
      # Fine detail (Tint.detail_of) above which a finish is grained or
      # patterned. Plank floors always are, so any floor sample counts.
      TEXTURE_ABOVE = { 'flooring' => 0.0, 'cabinets' => 0.8, 'countertop' => 0.8 }.freeze
      # How far the sample's own contrast may stretch or shrink the photo's
      # color channels, so a near-grey sample does not blow up noise.
      SPREAD = (0.3..3.0)

      def enabled? = ActiveModel::Type::Boolean.new.cast(Setting.get('platform', nil, SETTING, false))

      # The sample to recolor toward, or nil when this drawing must be drawn.
      def swatch_for(render)
        return nil unless enabled? && render.purpose == 'layer'
        return nil if render.usage['recolor_failed'] || render.usage['tint_only']

        candidate(render.selection, Array(render.usage['swatch_ids']).first)
      end

      # selection: one finish; swatch_id: its factory sample. The sample when
      # the surface can be recolored at all (the photo decides the rest).
      def candidate(selection, swatch_id)
        return nil unless selection.size == 1 && swatch_id
        return nil unless SURFACES.include?(Surfaces.category(selection.first['surface']))
        return nil if Surfaces.hardware?(selection.first['surface']) # recolored across the cabinets' outline, not their pulls

        swatch = CatalogSwatch.find_by(id: swatch_id)
        swatch if swatch&.image_url.present?
      end

      # For the estimate, before any outline exists: floors always, cabinets
      # and counters when the sample is grained (most factory photos show a
      # wood or stone finish of the same kind; a plain one is tinted or drawn).
      def likely?(selection, swatch_id)
        return false unless enabled? && (swatch = candidate(selection, swatch_id))

        category = Surfaces.category(selection.first['surface'])
        category == 'flooring' || Tint.detail(swatch) > TEXTURE_ABOVE[category]
      end

      # Recolors, cuts and checks. => true when it passed and the row is done;
      # false when the photo's finish is another kind, it failed its check or
      # could not be made, so the row is to be drawn as usual.
      def apply!(render, ctx, swatch)
        return false unless ctx[:mask]&.present?

        bytes = ctx[:source][:bytes]
        photo = Surfaces.rgb(Vips::Image.new_from_buffer(bytes, ''))
        mask = Trueview.mask_image(ctx[:mask])
        inside = Layer.fit(mask.bands > 1 ? mask.extract_band(0) : mask, photo.width, photo.height) > 127
        sample = Surfaces.rgb(Vips::Image.new_from_buffer(Trueview.fetch_source(swatch.image_url)[:bytes], ''))
        category = Surfaces.category(render.selection.first['surface'])
        unless same_kind?(photo, inside, sample, category)
          render.update!(usage: render.usage.merge('recolor_failed' => true, 'recolor_note' => 'The photo shows another kind of finish'))
          return false
        end

        recolored = paint(photo, inside, sample) or return false
        layer = Layer.build(bytes, recolored[:bytes], mask: mask, blocked: Trueview.blocked_image(ctx[:mask], bytes))
        if SessionChecks.session?(render)
          SessionChecks.await!(render, kind: 'recolor', layer: layer, image: recolored, usage: { 'recolor_swatch' => swatch.id })
          return true
        end

        verdict = LayerCheck.judge(bytes, layer[:bytes], surface: render.selection.first['surface'],
                                                         value: render.selection.first['value'], **ctx[:check_with])
        spent = render.cost_usd.to_f + verdict['cost_usd'].to_f
        unless verdict['ok']
          render.update!(cost_usd: spent.round(4), usage: render.usage.merge('recolor_failed' => true, 'recolor_note' => verdict['note']).compact)
          return false
        end

        render.update!(status: 'done', image_url: Trueview.store(render, recolored[:bytes], recolored[:mime], suffix: 'recolor'),
                       layer_url: Trueview.store(render, layer[:bytes], layer[:mime], suffix: 'recolor-layer'),
                       mask_coverage: layer[:coverage], cost_usd: spent.round(4), latency_ms: 0, model: 'recolor',
                       usage: render.usage.merge('recolored' => true, 'recolor_swatch' => swatch.id, 'mask_version' => Layer::VERSION,
                                                 'check' => verdict.except('cost_usd'), 'outlined' => true))
        true
      end

      # Both grained or both plain, by the same measure Tint uses for samples.
      def same_kind?(photo, inside, sample, category)
        limit = TEXTURE_ABOVE.fetch(category)
        return true if limit.zero?

        (region_detail(photo, inside) > limit) == (Tint.detail_of(sample) > limit)
      end

      # Tint.detail_of for the part of the photo inside the outline.
      def region_detail(photo, inside)
        light = photo.colourspace(:lab).extract_band(0)
        fine = (light - light.gaussblur(3)).abs
        area = inside.ifthenelse(1, 0).avg
        return 0.0 unless area.positive?

        (inside.ifthenelse(fine, 0).avg / area).round(2)
      end

      # The photo with the outlined finish moved to the sample's color.
      # Lightness keeps the photo's light and shade around the sample's
      # average; the color channels take the sample's color and spread.
      def paint(photo, inside, sample)
        lab = photo.colourspace(:lab)
        from = stats(lab, inside) or return nil
        to = stats(middle(sample).colourspace(:lab), nil) or return nil
        to[0] = [exposed(to[0][0]), to[0][1]]
        bands = (0...3).map do |b|
          (mean_s, spread_s), (mean_t, spread_t) = from[b], to[b]
          scale = (spread_t / [spread_s, 1e-3].max).clamp(SPREAD.min, SPREAD.max)
          (lab.extract_band(b) - mean_s) * scale + mean_t
        end
        out = Vips::Image.bandjoin(bands).copy(interpretation: :lab).colourspace(:srgb)
        soft = inside.ifthenelse(255, 0).cast(:uchar).gaussblur(1.2) / 255.0
        blended = (out.cast(:float) * soft) + (photo.cast(:float) * ((soft * -1) + 1))
        { bytes: blended.cast(:uchar).copy(interpretation: :srgb).pngsave_buffer, mime: 'image/png' }
      end

      # A sample's lightness laid a little under itself, as Tint lays its
      # color (Tint::EXPOSURE): these photos are exposed bright, and at full
      # strength the first Live Oak floors were checked as washed out.
      def exposed(lightness)
        y = ((lightness + 16) / 116.0)**3
        (116 * ((y * Tint::EXPOSURE)**(1 / 3.0))) - 16
      end

      # The sample away from a door's frame or the sheet's border.
      def middle(sample)
        x = (sample.width * 0.15).round
        y = (sample.height * 0.15).round
        sample.crop(x, y, sample.width - 2 * x, sample.height - 2 * y)
      end

      # [[mean, spread]] per Lab band, inside the mask when one is given.
      def stats(lab, inside)
        area = inside ? inside.ifthenelse(1, 0).avg : 1.0
        return nil unless area.positive?

        (0...3).map do |b|
          band = lab.extract_band(b)
          mean = (inside ? inside.ifthenelse(band, 0).avg : band.avg) / area
          sq = (band - mean)**2
          var = (inside ? inside.ifthenelse(sq, 0).avg : sq.avg) / area
          [mean, Math.sqrt(var)]
        end
      end
    end
  end
end

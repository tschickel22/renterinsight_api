# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # A plain color laid on the photo itself, with no image model: the
    # surface's outline (Surfaces) is filled with the factory sample's color,
    # carrying the photo's own light and shade, siding laps and panel lines.
    # About half a factory run's drawings are plain colors (siding, shutters,
    # an accent wall, painted cabinets), and they are where the image model
    # most often missed the shade, so its drawing was held back.
    #
    # Only where the color is known from the factory's sample, never guessed
    # from a name, and only where that sample is flat: a wood grain or a
    # marble is a texture and is still drawn. A tint is checked like a
    # drawing; one that fails its check is drawn instead (Trueview.perform!,
    # Batch.submit!). Off until the platform setting trueview_tint is on.
    module Tint
      module_function

      # The gable band (board and batten, vertical siding) is the siding's
      # product in another profile. Drawn by the image model on Lewistown run
      # 46 (2026-12-13), 23 of its 63 drawings were held back: Grey read beige
      # three times on one photo, blue bars appeared over windows, panel lines
      # and a grid were added. A tint keeps the photo's own battens and light.
      SURFACES = ['siding', 'shutters', 'accent wall', 'corner posts', 'cabinets', 'shingles', 'gable cladding'].freeze
      SETTING = 'trueview_tint'
      CHECK_COST = 0.012 # what a tint costs: its check (FactoryRun::RECUT_COST measured the same)
      # Fine detail (grain, print) in the middle of the sample above which it
      # is a texture, per surface whose finishes can be either. Measured on
      # production's 66 samples: painted doors 0.0 to 0.6, Urban Oak 1.07,
      # Chai Oak 1.99; plain wall boards to 1.0, printed ones 2.3 to 6.9.
      # Siding, the gable band, shutters and shingles are the same product in another color,
      # so their samples (photographs with some noise) are not measured.
      TEXTURE_ABOVE = { 'cabinets' => 0.8, 'accent wall' => 1.5 }.freeze
      SHAKE = /\bshakes?\b/i # cedar shake is a texture, not a lap siding color ("Shaker" cabinets are not)
      # The surface's typical brightness is laid a little under the sample's: these
      # photos are exposed bright, and at full strength the check held light colors
      # back as too light (7 of 19 passed; 10 of 19 at 0.85 and at 0.72).
      EXPOSURE = 0.85
      SHADE = (0.15..2.6) # how far the photo's light and shade may scale the color, so noise in a dark photo is not blown up
      # A surface whose own light and shade varies this much (its brighter
      # pixels over its darker ones, 90th over 10th percentile) is a wood
      # grain or a dark stain, not a painted panel: laid in a light color, the
      # grain's contrast is multiplied with it and the color streaks. Drawn
      # instead. Lewistown run 46 (2026-12-13): dark wood cabinets measured
      # 7.0 to 8.3 and all four tints over them streaked (Alabaster White
      # 2 of 5 twice, Evergreen 3 of 5 twice); painted cabinets and walls that
      # took a clean tint measured 1.5 to 3.7. Only for surfaces that can be
      # wood: siding in sun on one wall and shade on the next spreads as far
      # and tints well.
      SPREAD_MAX = 5.0
      GRAINED = ['cabinets', 'accent wall'].freeze
      # An outside wall mostly in shade with a part in full sun: laid from its
      # typical (shaded) brightness, the sunlit part runs out to plain white
      # with a hard line where the shade starts. Its brighter pixels over its
      # typical ones (90th percentile over the median). Clayton Buckeye
      # (2026-12-17): the two photos whose 16 siding tints all washed out
      # measured 3.05 (a long wall half under its eave) and 7.63 (Bryce's dark
      # green front); the 235 tints that passed on its other photos measured
      # 2.0 or less. Drawn by the image model, all 16 passed.
      #
      # Cavco Phoenix's Liberty 28604A (run 79, 2026-12-18): the accent lies
      # on a shaded porch and a sunny end wall, 2.78. Left to the image model,
      # 8 of its 20 colors were hidden (laps wiped flat or turned into vertical
      # boards, Log Cabin as round logs). Laid with the sunny part at the
      # sample's own brightness instead of the shaded part (sunny_exposure),
      # every color keeps the laps and none runs out to white. Westin Porch
      # 28603B's bottom band (4.59) came out as well, from white to near
      # black. Not past SUNLIT_LAID_MAX: Bryce's front (7.63) is still drawn.
      SUNLIT_MAX = 2.5
      SUNLIT_LAID_MAX = 5.0
      SUNLIT = ['siding', 'gable cladding'].freeze

      def enabled? = ActiveModel::Type::Boolean.new.cast(Setting.get('platform', nil, SETTING, false))

      # The color to lay, or nil when this drawing must be drawn: not a plain
      # color surface, no factory sample, or a sample that is a texture.
      def color_for(render)
        return nil unless enabled? && render.purpose == 'layer'
        return nil if render.usage['tint_failed'] # its tint failed the check: drawn instead

        hex_for(render.selection, Array(render.usage['swatch_ids']).first)
      end

      # selection: one finish; swatch_id: its factory sample.
      def hex_for(selection, swatch_id)
        return nil unless selection.size == 1 && swatch_id

        surface = selection.first['surface']
        category = Surfaces.category(surface)
        return nil unless SURFACES.include?(category)
        return nil if Surfaces.metal_roof?(surface) # over shingles, a color alone leaves shingles
        return nil if Surfaces.hardware?(surface) # a tint covers the cabinets' outline, not their pulls

        swatch = CatalogSwatch.find_by(id: swatch_id)
        return nil unless swatch&.hex.present?
        return nil if [surface, selection.first['value'], swatch.set_name].join(' ').match?(SHAKE)
        return nil if TEXTURE_ABOVE[category] && detail(swatch) > TEXTURE_ABOVE[category]

        swatch.hex
      end

      # A sample's fine detail, measured once per sample image.
      def detail(swatch)
        Rails.cache.fetch("truebuild:tint:detail:v1:#{swatch.id}:#{swatch.updated_at.to_i}", expires_in: 30.days) do
          detail_of(Vips::Image.new_from_buffer(Trueview.fetch_source(swatch.image_url)[:bytes], ''))
        end
      end

      # Mean fine detail (lightness against its own blur) in the middle of
      # the sample, away from a door's frame and the sheet's border: a wood
      # grain or a print counts, a painted panel's shading does not.
      def detail_of(img)
        img = Surfaces.rgb(img)
        img = img.resize(300.0 / img.width)
        x = (img.width * 0.3).round
        y = (img.height * 0.3).round
        middle = img.crop(x, y, img.width - 2 * x, img.height - 2 * y).colourspace(:lab).extract_band(0)
        (middle - middle.gaussblur(3)).abs.avg.round(2)
      end

      # The photo with the outlined surface in the new color. Light and shade
      # come from the photo: each pixel keeps its brightness relative to the
      # surface's typical brightness, so the color sits where the photo was
      # lit as the sample, darker in shadow and lighter in the sun.
      def paint(source_bytes, mask_image, hex, exposure: EXPOSURE, grain_check: false, sun_check: false)
        photo = Surfaces.rgb(Vips::Image.new_from_buffer(source_bytes, ''))
        mask = Layer.fit(mask_image.bands > 1 ? mask_image.extract_band(0) : mask_image, photo.width, photo.height) > 127
        linear = photo.colourspace(:scrgb)
        light = luminance(linear)
        inside = mask.ifthenelse(light, 0)
        typical = median(inside, mask)
        return nil unless typical&.positive?
        return nil if grain_check && grained?(inside, mask)
        target = target_linear(hex)
        if sun_check && (sun = sun_ratio(inside, mask, typical)) > SUNLIT_MAX
          return nil if sun > SUNLIT_LAID_MAX

          exposure = sunny_exposure(target, sun, exposure)
        end

        shade = (light * exposure / typical).cast(:float)
        shade = (shade < SHADE.min).ifthenelse(SHADE.min, shade)
        shade = (shade > SHADE.max).ifthenelse(SHADE.max, shade)
        painted = Vips::Image.bandjoin(target.map { |c| shade * c })
        painted = (painted > 1.0).ifthenelse(1.0, painted).copy(interpretation: :scrgb)
        out = mask.ifthenelse(painted, linear).colourspace(:srgb).cast(:uchar)
        { bytes: out.pngsave_buffer, mime: 'image/png' }
      end

      # Lays the color, cuts and checks it. => true when it passed and the row
      # is done; false when it failed or could not be laid, so the row is to
      # be drawn as usual (marked so it is not tinted again).
      def apply!(render, ctx, hex)
        return false unless ctx[:mask]&.present?

        bytes = ctx[:source][:bytes]
        mask = Trueview.mask_image(ctx[:mask])
        blocked = Trueview.blocked_image(ctx[:mask], bytes)
        if ctx[:mask].key == 'siding'
          accent = accent_area(render.source_url, bytes) or return false
          mask, blocked = without(accent, mask, blocked, bytes) if accent.is_a?(Vips::Image)
        end
        tinted = paint(bytes, mask, hex, grain_check: GRAINED.include?(ctx[:mask].key),
                                          sun_check: SUNLIT.include?(ctx[:mask].key)) or return false
        layer = Layer.build(bytes, tinted[:bytes], mask: mask, blocked: blocked)
        if SessionChecks.session?(render)
          SessionChecks.await!(render, kind: 'tint', layer: layer, image: tinted, usage: { 'tint_hex' => hex })
          return true
        end

        verdict = LayerCheck.judge(ctx[:source][:bytes], layer[:bytes], surface: render.selection.first['surface'],
                                                                         value: render.selection.first['value'], laid: true, **ctx[:check_with])
        spent = render.cost_usd.to_f + verdict['cost_usd'].to_f
        unless verdict['ok']
          render.update!(cost_usd: spent.round(4), usage: render.usage.merge('tint_failed' => true, 'tint_note' => verdict['note']).compact)
          return false
        end

        render.update!(status: 'done', image_url: Trueview.store(render, tinted[:bytes], tinted[:mime], suffix: 'tint'),
                       layer_url: Trueview.store(render, layer[:bytes], layer[:mime], suffix: 'tint-layer'),
                       mask_coverage: layer[:coverage], cost_usd: spent.round(4), latency_ms: 0, model: 'tint',
                       usage: render.usage.merge('tinted' => true, 'tint_hex' => hex, 'mask_version' => Layer::VERSION,
                                                 'check' => verdict.except('cost_usd'), 'outlined' => true))
        true
      end

      # The siding outline takes in every wall cladding, so a gable of brown
      # shakes over lap siding (Bay Port's front) was tinted with the siding,
      # where the image model rightly left it. The accent is outlined once
      # per photo and left as it was. => its mask, :none when the photo has
      # none, nil when that could not be settled (the siding is drawn instead).
      ACCENT = 'Gable cladding' # its own outline (Surfaces): "accent" alone is the accent wall's

      def accent_area(source_url, bytes)
        accent = Surfaces.mask_for(source_url, bytes, ACCENT)
        return nil unless accent&.status == 'done'
        return :none unless accent.present?

        image = Trueview.mask_image(accent)
        lines_only?(image) ? :none : image
      end

      # An accent outline that is only thin lines traced the trim, not a
      # cladding: KIT's Grand Manor 6013 (2026-12-04) had its white trim
      # outlined, and held back, grown a little, it left pale stripes down
      # every tinted siding color. Shrunk by LINES_ERODE (at the photo's 1920
      # width), that trim kept 18% of itself and the real navy panels 67%.
      LINES_ERODE = 8
      LINES_KEEP = 0.35

      def lines_only?(mask)
        on = (mask.bands > 1 ? mask.extract_band(0) : mask) > 127
        area = on.avg
        return false if area.zero?

        radius = [(LINES_ERODE * on.width / 1920.0).round, 2].max
        on.morph(Layer.disc(radius), :erode).avg / area < LINES_KEEP
      end

      def without(accent, mask, blocked, bytes)
        size = Vips::Image.new_from_buffer(bytes, '')
        fit = ->(img) { Layer.fit(img.bands > 1 ? img.extract_band(0) : img, size.width, size.height) }
        held = (fit.call(accent) > 127).morph(Layer.disc(Layer::OUTLINE_GROW + 2), :dilate)
        mask = held.ifthenelse(0, fit.call(mask)).cast(:uchar)
        blocked = (blocked ? (fit.call(blocked) > 127) | held : held).ifthenelse(255, 0).cast(:uchar)
        [mask, blocked]
      end

      def luminance(linear)
        r, g, b = linear.bandsplit
        (r * 0.2126) + (g * 0.7152) + (b * 0.0722)
      end

      # Median brightness of the surface, from its histogram.
      def median(inside, mask) = percentile(inside, mask, 0.5)

      # The surface's light and shade spread past SPREAD_MAX: a wood grain.
      def grained?(inside, mask)
        low = percentile(inside, mask, 0.1)
        high = percentile(inside, mask, 0.9)
        return false unless low && high

        high / [low, 0.001].max > SPREAD_MAX
      end

      # How much brighter the wall's sunny part is than most of it (SUNLIT_MAX).
      def sun_ratio(inside, mask, typical)
        high = percentile(inside, mask, 0.9)
        high ? high / typical : 1.0
      end

      # Low enough that the sunny part comes out as the sample, not past
      # white; the shaded part then falls below it as far as it does in the photo.
      def sunny_exposure(target, sun, exposure) = [exposure, 1.0 / (sun * [target.max, 0.001].max)].min

      # The brightness below which q of the surface lies, from its histogram.
      def percentile(inside, mask, q)
        count = (mask.cast(:uchar) / 255).avg * mask.width * mask.height
        return nil if count < 50

        scaled = (inside * 1000).cast(:ushort)
        hist = scaled.hist_find.hist_cum
        target = (count * q) + ((mask.width * mask.height) - count) # the zeros outside the mask come first
        (0...hist.width).bsearch { |i| hist.getpoint(i, 0).first >= target }.to_f / 1000
      end

      def target_linear(hex)
        rgb = hex.delete('#').scan(/../).map { |h| h.to_i(16) / 255.0 }
        rgb.map { |c| c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055)**2.4 }
      end
    end
  end
end

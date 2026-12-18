# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # What is done with a drawing that failed its check before anyone pays
    # for another drawing. Of the 244 drawings two factories held back that
    # were neither refrigerators nor colors with a sample, about 170 had part
    # of the surface left in its old finish. Where the drawing left part of its
    # outline as it was, the change it made on the rest is carried onto the
    # part it skipped (fill).
    #
    # Where it changed nearly all of its outline, the outline itself missed
    # part of the surface. Outlining again was tried on production
    # (2026-10-16): of 57 drawings cut again on 8 new outlines, 6 held ones
    # passed and 8 that had passed failed, for about $4. It is not done.
    #
    # Then, where the finish's color is known (ColorMatch), the surface is
    # moved to it. The touched drawing gets one check; nothing is drawn again.
    module Touchup
      module_function

      CHANGED_DE = 6      # a pixel the drawing changed, as the cut measures (Layer)
      PAINTED = 0.95      # share of the outline changed above which the drawing did its part
      LEARN_FROM = 0.2    # share changed below which there is too little to carry onto the rest
      # A fill carries a whole change of finish (grey to dark wood is a linear
      # gain near 0.05), not a correction of shade, so it may go far; past
      # this the photo's pixel is near black and holds no light to carry.
      FILL_GAIN = (0.01..60.0)

      # => [result, layer, verdict, cost]. The drawing as it was when nothing
      # could be touched or the touched one failed too.
      def settle(source_bytes, result, layer, verdict, mask, check_with, surface:, value:, pulls: nil, key: nil, photo: nil)
        as_was = [result, layer, verdict, 0.0]
        return as_was if verdict['ok'] || !mask&.present?
        # Filling and color matching work on the whole outline: the cabinets,
        # not their pulls, and would paint over new pulls drawn with them.
        return as_was if Surfaces.hardware?(surface) || pulls
        # Nor a wall style or a metal roof: painted in, the old pattern would stay under the new color.
        return as_was if WallStyles.style?(surface) || Surfaces.metal_roof?(surface)

        # The photo's own pixels are mixed into it below, so it has to lie on the photo.
        result = result.merge(bytes: LineUp.fix(result[:bytes], source_bytes))
        outline = Trueview.mask_image(mask)
        original = Surfaces.rgb(Vips::Image.new_from_buffer(source_bytes, ''))
        drawn = Layer.fit(Surfaces.rgb(Vips::Image.new_from_buffer(result[:bytes], '')), original.width, original.height)
        inside = Layer.fit(outline.bands > 1 ? outline.extract_band(0) : outline, original.width, original.height) > 127
        still = inside & (delta(original, drawn) <= CHANGED_DE)
        changed = 1.0 - (still.avg / [inside.avg, 1e-6].max)

        touched = drawn
        how = []
        if changed < PAINTED && changed >= LEARN_FROM && (filled = fill(original, drawn, inside, skipped(still)))
          touched = filled
          how << 'filled'
        end
        hex = check_with[:hex].presence || ColorMatch.learned_hex(key, photo, surface)
        if hex && (moved = ColorMatch.move(touched, inside, hex))
          touched = moved
          how << (check_with[:hex].present? ? 'color_matched' : 'color_learned')
        end
        return as_was if how.empty?

        bytes = touched.pngsave_buffer
        fixed = Trueview.cut(source_bytes, bytes, mask)
        again = LayerCheck.judge(source_bytes, fixed[:bytes], surface: surface, value: value, **check_with)
        cost = again['cost_usd'].to_f
        if !again['ok'] && how.include?('color_matched') && SHADE_SET.include?(Surfaces.category(surface))
          again, more = shade_set(again, source_bytes, fixed[:bytes], surface: surface, value: value, check_with: check_with)
          cost += more
        end
        return [result, layer, verdict, cost] unless again['ok']

        [result.merge(bytes: bytes, mime: 'image/png'), fixed, again.merge('touched' => how, 'touched_hex' => hex).compact, cost]
      rescue Vips::Error => e
        Rails.logger.warn("[TrueView] touch-up skipped: #{e.message.first(200)}")
        as_was
      end

      # Surfaces whose shade the check cannot settle once ColorMatch has set it
      # to the factory sample's measured color. On Jessup's floors (2026-11-12)
      # it called a Texas Oak drawing too warm and golden, then the same floor
      # moved to the sample's color too light and washed out; of 8 floors held
      # for color and moved to it, all 8 looked right and it passed 1. Asked
      # region by region, it found nothing else wrong on 6. So a floor set to
      # its sample's color passes when nothing of the old floor is left,
      # nothing spilled and nothing was added; the shade is not asked.
      SHADE_SET = ['flooring'].freeze

      # => [verdict, cost]
      def shade_set(verdict, source_bytes, layer_bytes, surface:, value:, check_with:)
        second = verdict['second'].presence
        cost = 0.0
        unless second
          second = LayerCheck.look_again(source_bytes, layer_bytes, surface: surface, value: value, **check_with)
          cost = second.delete('cost_usd').to_f
        end
        # A second look that could not run answers none of these: not clean.
        ran = second.key?('old_finish_left')
        clean = %w[old_finish_left spilled_onto added_or_changed].all? { |k| second[k].to_s.strip.match?(/\A(none\b|\z)/i) }
        return [verdict, cost] unless ran && clean

        passed = verdict.merge('ok' => true, 'shade_set' => true, 'second' => second.except('cost_usd'), 'held_note' => verdict['note'],
                               'note' => "Set to the sample's measured color; nothing of the old #{surface.to_s.downcase} left, nothing spilled or added.")
        # Lewistown's 20553 passed here with a second toilet drawn on the floor.
        photo, composite = LayerCheck.composed(source_bytes, layer_bytes)
        gated = LayerCheck.fixture_gate(passed.merge('cost_usd' => 0), photo, composite, surface)
        [gated.merge('cost_usd' => passed['cost_usd']).compact, cost + gated['cost_usd'].to_f]
      end

      # The parts of the outline the drawing skipped, as patches. A drawing that
      # barely changed a floor leaves single pixels within CHANGED_DE of the
      # photo all over it; filled one by one, each was brightened on its own
      # (a sunlit one most) and the floor came out flecked: Jade 40's kitchen
      # floor in CS025 (2026-12-14). A patch narrower than SKIP_PATCH pixels
      # keeps the drawing.
      SKIP_PATCH = 7

      def skipped(still)
        k = Vips::Image.new_from_array(Array.new(SKIP_PATCH) { Array.new(SKIP_PATCH, 255) })
        mask = still.ifthenelse(255, 0).cast(:uchar)
        mask.erode(k).dilate(k) > 127
      end

      def delta(original, drawn)
        original.gaussblur(1.5).colourspace(:lab).dE76(drawn.gaussblur(1.5).colourspace(:lab))
      end

      # The skipped part of the outline given the change the drawing made on
      # the rest: per channel, the typical ratio of drawn to photo where it
      # did change, applied to the photo where it did not.
      def fill(original, drawn, inside, still)
        changed = inside & ~still
        photo = original.colourspace(:scrgb)
        linear = drawn.colourspace(:scrgb)
        gains = photo.bandsplit.zip(linear.bandsplit).map do |was, now|
          before = Tint.median(changed.ifthenelse(was, 0), changed)
          after = Tint.median(changed.ifthenelse(now, 0), changed)
          return nil unless before&.positive? && after&.positive?

          gain = after / before
          return nil unless FILL_GAIN.cover?(gain)

          gain
        end
        carried = (photo * gains).cast(:float)
        carried = (carried > 1.0).ifthenelse(1.0, carried).copy(interpretation: :scrgb)
        still.ifthenelse(carried, linear).colourspace(:srgb).cast(:uchar)
      end
    end
  end
end

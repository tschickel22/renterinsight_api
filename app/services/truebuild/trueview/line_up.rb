# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # A model's drawing laid back on its photo. On a photo a little wider than
    # 3:2 (1000x665, 1279x850, 1280x850), the drawing fitted to the photo's size
    # looks right and lies a few rows off, by the same amount every time. Photos
    # of other shapes come back in place: of 252 Live Oak photos, the 60 at
    # 1000x665 were off and the other 192 were not (2,863 drawings measured
    # 2026-12-18). Rows on a 1000x665 photo:
    #
    #   the larger model   3 rows high at the top to 9 at the bottom
    #   Lite, top half     3 high at the top to 6 at the middle
    #   Lite, bottom half  6 low at the middle to 4 at the bottom: about 12
    #                      rows too many at the middle of every drawing
    #
    # Cut by the surface's outline, that put the old counter under the new
    # cabinets (CounterLip), stopped new counters short of their front edge and
    # doubled sink rims: Live Oak's Tremor bath, photo 12.
    #
    # The outlines those models paint (Surfaces.trace_once) are off the same way,
    # on the same photos.
    #
    # Each half is scaled and moved up or down a little until its edges lie on
    # the photo's. Edges, not colors: the finish is meant to differ.
    module LineUp
      module_function

      SEARCH_WIDTH = 1000 # measured at this width, whatever the photo's
      AS_IT_IS = [1.0, 0.0].freeze # [scale down the photo, shift down it as a share of the width]
      DOWN = [1.008, 0.006].freeze
      UP = [1.007, -0.0065].freeze
      # Where the search starts, top half and bottom: the moves above, too far
      # for it to find by itself past edges that repeat.
      STARTS = [[AS_IT_IS, AS_IT_IS], [DOWN, DOWN], [DOWN, UP]].freeze
      # Scale and shift tried around the best so far, finer each round; pixels at SEARCH_WIDTH.
      STEPS = [[0.002, 1.0], [0.001, 0.5]].freeze
      ROUNDS = 12
      MOST_SCALE = 0.02
      MOST_SHIFT = 14.0
      STRONG = 80  # an edge counts no more than this, so a new finish's do not drown the rest
      MARGIN = 12  # the photo's border, left out
      MATCH = 0.4  # moved only to where the edges agree this well (1 is the same picture) ...
      GAIN = 0.2   # ... and this much better than as it is
      DOWN_EDGES = [[-1, -2, -1], [0, 0, 0], [1, 2, 1]].freeze

      # => the drawing's bytes at the photo's size, or the bytes given when they lie right already.
      def fix(drawn_bytes, source_bytes)
        photo = Layer.rgb(Vips::Image.new_from_buffer(source_bytes, ''))
        drawn = Layer.fit(Layer.rgb(Vips::Image.new_from_buffer(drawn_bytes, '')), photo.width, photo.height).cast(:uchar)
        moves = find(drawn, photo) or return drawn_bytes
        halves(drawn, moves).pngsave_buffer(compression: 1)
      rescue Vips::Error => e
        Rails.logger.warn("[TrueView] not lined up: #{e.message.first(200)}")
        drawn_bytes
      end

      # The moves for the top and the bottom half; nil to leave the drawing.
      def find(drawn, photo)
        size = [SEARCH_WIDTH.to_f / photo.width, 1.0].min
        want, have = [photo, drawn].map { |i| i.resize(size).colourspace(:b_w).extract_band(0).cast(:uchar).copy_memory }
        return nil if [want.width, want.height].min <= MARGIN * 8

        want = edges(want)
        match = [:top, :bottom].map { |half| ->(move) { agreement(edges(put(have, move)), want, half) } }
        totals = STARTS.map { |pair| match.zip(pair).sum { |of, move| of.call(move) } }
        found = match.zip(STARTS[totals.index(totals.max)]).map { |of, start| settle(start, want.width, of) }
        after = found.sum(&:first)
        after / 2 >= MATCH && (after - totals.first) / 2 >= GAIN ? found.map(&:last) : nil
      end

      # The best place to be found from start. => [agreement, move]
      def settle(start, width, match)
        best = start
        high = match.call(best)
        STEPS.each do |scale, shift|
          s = shift / width
          ROUNDS.times do
            # Scale and shift together too: apart, each alone stops 2 pixels off.
            tries = [[scale, 0], [0, s], [scale, s], [scale, -s]].flat_map { |t| [t, t.map(&:-@)] }.map { |t| best.zip(t).map(&:sum) }
                                                                 .select { |k, d| (k - 1).abs <= MOST_SCALE && (d * width).abs <= MOST_SHIFT }
            score, move = tries.map { |m| [match.call(m), m] }.max_by(&:first)
            break if score.nil? || score <= high + 0.0005

            high = score
            best = move
          end
        end
        [high, best]
      end

      # How far the edges of one half agree: 1 the same, 0 nothing to do with each other.
      def agreement(have, want, half)
        middle = want.height / 2
        top, rows = half == :top ? [MARGIN, middle - MARGIN] : [middle, want.height - middle - MARGIN]
        a, b = [have, want].map { |i| i.crop(MARGIN, top, want.width - (2 * MARGIN), rows) }.map { |i| i - i.avg }
        spread = Math.sqrt((a * a).avg * (b * b).avg)
        spread.positive? ? (a * b).avg / spread : 0.0
      end

      # Light to dark going down the picture is one sign, dark to light the
      # other: an edge never matches the one beside it. Strength alone left one
      # drawing of the 90 (Vin Diesel 7, 17954) 10 rows off.
      def edges(image)
        e = image.cast(:float).gaussblur(1.0).conv(Vips::Image.new_from_array(DOWN_EDGES), precision: :float)
        e = (e > STRONG).ifthenelse(STRONG, e)
        (e < -STRONG).ifthenelse(-STRONG, e).copy_memory
      end

      def halves(image, moves)
        top, bottom = moves
        return put(image, top) if top == bottom

        middle = image.height / 2
        put(image, top).crop(0, 0, image.width, middle)
                       .join(put(image, bottom).crop(0, middle, image.width, image.height - middle), :vertical).copy_memory
      end

      # Scaled about the middle, then moved. The border is stretched out first:
      # scaled down, the drawing would end a few rows early in black.
      def put(image, move)
        scale, shift = move
        w = image.width
        h = image.height
        pad = (w * 0.04).ceil
        y = (shift * w) + ((1 - scale) * h / 2.0) - (pad * scale)
        image.embed(0, pad, w, h + (2 * pad), extend: :copy)
             .affine([1, 0, 0, scale], odx: 0, ody: y, oarea: [0, 0, w, h], interpolate: Vips::Interpolate.new('bicubic'))
             .cast(:uchar).copy_memory
      end
    end
  end
end

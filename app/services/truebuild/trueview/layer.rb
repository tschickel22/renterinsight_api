# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # Cuts a one-finish rendering down to the pixels that finish changed.
    #
    # A layer is drawn with only one surface changed, so comparing it with
    # the original photo finds that surface: pixels whose color moved by
    # more than the model's overall drift. What is left is the rendering
    # with a soft-edged alpha mask, saved as WebP at the photo's exact size,
    # so any set of layers stacks on the photo with plain image tags.
    module Layer
      module_function

      MIN_DELTA = 10   # CIE dE76; a change this size is certainly the surface
      WEAK_DELTA = 4   # a change this size counts when it joins a certain one
      DRIFT_MARGIN = 6 # above the median change, which is the model's drift
      REGION_PX = 400  # width the regions are worked out at
      MIN_REGION = 0.001 # share of the photo; smaller regions are noise
      MAX_HOLE = 0.02  # share of the photo; enclosed gaps up to this are filled
      FEATHER = 2.5
      VERSION = 21     # bump when the cut or its check changes, so old layers are re-cut (16: checked against the sample, 17: never cut without an outline, 18: edges by surface precedence, 19: outlines v13, 20: outlines v14, 21: second look at a 4, appliance looks)
      EDGE_FEATHER = 1.2
      OUTLINE_GROW = 2 # pixels at the photo's 1600 width
      PULL_GROW = 1    # pixels a pull's changed area is grown by, to take its edge

      # => { bytes:, mime:, coverage: } coverage is the share of the photo kept.
      #
      # A pixel-by-pixel threshold left a new floor in patches wherever the new
      # color sat close to the old one. The surface is treated as regions
      # instead: a change counts if it is certain, or if it is slight but joined
      # to a certain one, and small gaps enclosed by the surface are filled.
      # Inside a gap the rendering matches the photo anyway, so filling costs
      # nothing where the model left something alone.
      #
      # mask: the surface's outline in the original photo (Surfaces). When
      # given, the layer is the drawing inside it and nothing else; the
      # change-based cut is only for surfaces without an outline.
      # blocked: what surfaces that outrank this one hold (Surfaces::PRECEDENCE),
      # never part of the layer, however the outline was grown.
      #
      # surface: the finish's surface. Pulls and knobs are drawn inside the
      # cabinets' outline, but their layer is only what changed in it (the
      # pulls), so it stacks on any cabinet color: cut to the whole outline,
      # it put the photo's cabinets back over the buyer's cabinet color.
      def build(original_bytes, render_bytes, mask: nil, blocked: nil, surface: nil)
        orig = rgb(Vips::Image.new_from_buffer(original_bytes, ''))
        edit = rgb(Vips::Image.new_from_buffer(render_bytes, ''))
        edit = fit(edit, orig.width, orig.height)
        return pulls(orig, edit, mask, blocked: blocked) if mask && Surfaces.hardware?(surface)
        return outlined(edit, mask, orig.width, orig.height, blocked: blocked) if mask

        delta = orig.gaussblur(1.5).colourspace(:lab).dE76(edit.gaussblur(1.5).colourspace(:lab))
        drift = delta.percent(50)
        small = delta.resize(REGION_PX.to_f / delta.width)
        region = regions(small, strong: [MIN_DELTA, drift + DRIFT_MARGIN].max, weak: [WEAK_DELTA, drift + 3].max)

        mask = region.resize(orig.width.to_f / region.width, vscale: orig.height.to_f / region.height, kernel: :linear)
                     .crop(0, 0, orig.width, orig.height)
        mask = (mask > 127).ifthenelse(255, 0).cast(:uchar)
        alpha = mask.gaussblur(FEATHER).cast(:uchar)

        { bytes: edit.bandjoin(alpha).webpsave_buffer(Q: 82, alpha_q: 90), mime: 'image/webp',
          coverage: (mask.avg / 255.0).round(4) }
      end

      def outlined(edit, mask, width, height, blocked: nil)
        mask = mask.extract_band(0) if mask.bands > 1
        mask = fit(mask, width, height)
        mask = (mask > 127).ifthenelse(255, 0).cast(:uchar)
        # The painted outline runs a pixel or two inside the real edge; grow
        # it so no sliver of the old finish shows along cabinet edges.
        mask = mask.morph(disc(OUTLINE_GROW), :dilate) if OUTLINE_GROW.positive?
        # Grown and feathered, but never onto a surface that outranks it: the
        # growth carried white cabinet paint onto a white counter edge.
        held = blocked && (fit(blocked.bands > 1 ? blocked.extract_band(0) : blocked, width, height) > 127)
        mask = held.ifthenelse(0, mask).cast(:uchar) if held
        alpha = mask.gaussblur(EDGE_FEATHER).cast(:uchar)
        alpha = held.ifthenelse(0, alpha).cast(:uchar) if held
        { bytes: edit.bandjoin(alpha).webpsave_buffer(Q: 82, alpha_q: 90), mime: 'image/webp',
          coverage: (mask.avg / 255.0).round(4) }
      end

      # Inside the cabinets' outline, only the pixels the drawing changed by
      # more than its drift across the doors: the pulls and knobs. Specks of
      # drift are opened away; what is left grows a pixel to take the pull's edge.
      def pulls(orig, edit, mask, blocked: nil)
        width = orig.width
        height = orig.height
        mask = mask.extract_band(0) if mask.bands > 1
        inside = fit(mask, width, height) > 127
        inside = inside.morph(disc(OUTLINE_GROW), :dilate) if OUTLINE_GROW.positive?
        orig_lab = orig.gaussblur(0.8).colourspace(:lab).copy_memory
        edit_lab = edit.gaussblur(0.8).colourspace(:lab).copy_memory
        delta = orig_lab.dE76(edit_lab).copy_memory
        inside_avg = [inside.avg / 255.0, 1e-6].max
        drift = (inside.ifthenelse(delta, 0).avg / inside_avg) # mean change across the cabinets
        changed = inside & (delta > [MIN_DELTA * 2, drift + DRIFT_MARGIN * 2].max)
        # Each step is kept in memory: read again by the next, a lazy chain
        # is worked out again each time.
        changed = (changed & (shifted_delta(orig_lab, edit_lab) > SHIFT_MATCH)).copy_memory
        changed = (changed & (around(delta, changed) < AROUND_MAX)).copy_memory
        changed = (changed & no_edge_strips(changed, inside)).cast(:uchar).copy_memory
        changed = (changed & in_pull_color(changed, edit_lab)).cast(:uchar)
        changed = changed.morph(disc(PULL_GROW), :dilate) if PULL_GROW.positive?
        held = blocked && (fit(blocked.bands > 1 ? blocked.extract_band(0) : blocked, width, height) > 127)
        changed = held.ifthenelse(0, changed) if held
        changed = (inside & changed).cast(:uchar)
        alpha = changed.gaussblur(EDGE_FEATHER * 0.6).cast(:uchar)
        { bytes: edit.bandjoin(alpha).webpsave_buffer(Q: 82, alpha_q: 90), mime: 'image/webp',
          coverage: (changed.avg / 255.0).round(4) }
      end

      # A pull sits on a door the drawing left alone, so the change just
      # around it is the drawing's drift. A cabinet's edge or side redrawn
      # somewhere else has more change around it. Delilah's kitchen
      # (2026-12-04): its 17 pulls measured 2.9 to 8.5 around, the dark edge
      # pieces down the cabinets' sides 9.1 to 14.6.
      AROUND_MAX = 9
      AROUND_PX = 3 # sigma of the neighborhood, past a 2 px gap

      # Per pixel: the mean change nearby, leaving out the changed pieces.
      def around(delta, changed)
        away = (changed.morph(disc(2), :dilate) < 128).ifthenelse(1, 0).cast(:float)
        sum = (delta.cast(:float) * away).gaussblur(AROUND_PX)
        sum / (away.gaussblur(AROUND_PX) + 1e-3)
      end

      # A drawing's pulls are all one color. A piece far from the pieces'
      # usual color is something else the drawing left: the Delilah's gold
      # drawing kept a black bar beside a new gold one (L 13 against the gold
      # pulls' 37 to 62), which showed black on any cabinet color.
      PULL_COLOR_DE = 30

      # 255 where a piece is near the pieces' usual color (their median,
      # weighted by size), at the photo's size.
      def in_pull_color(changed, edit_lab)
        labels = changed.labelregions
        count = labels.max.to_i + 1
        return changed if count > 65_535

        on = (changed > 0).ifthenelse(1, 0).cast(:uint)
        sizes = on.hist_find_indexed(labels).to_a.flatten.map(&:to_f)
        means = (0..2).map do |b|
          sums = (changed > 0).ifthenelse(edit_lab.extract_band(b), 0).hist_find_indexed(labels).to_a.flatten
          sums.each_with_index.map { |v, i| sizes[i].positive? ? v / sizes[i] : 0 }
        end
        pieces = (0...count).select { |i| sizes[i].positive? }
        return changed if pieces.size < 3

        usual = (0..2).map { |b| weighted_median(pieces.map { |i| [means[b][i], sizes[i]] }) }
        keep = Array.new(count, 0)
        pieces.each do |i|
          de = Math.sqrt((0..2).sum { |b| (means[b][i] - usual[b])**2 })
          keep[i] = 255 if de <= PULL_COLOR_DE
        end
        lut = Vips::Image.new_from_memory(keep.pack('C*'), count, 1, 1, :uchar)
        labels.cast(:ushort).maplut(lut) > 127
      end

      def weighted_median(pairs)
        half = pairs.sum(&:last) / 2.0
        run = 0.0
        pairs.sort_by(&:first).each do |value, weight|
          run += weight
          return value if run >= half
        end
        pairs.last&.first.to_f
      end

      # A changed piece that is long, thin and mostly along the outline's
      # edge is a cabinet's side the drawing redrew, not a pull. Delilah
      # (2026-12-04): the kitchen's tall cabinet side ran 260 px of 1920 at
      # 5 px wide on the outline's edge; its pulls ran 60 px, the bath's bar
      # pulls 155 px, both well inside the doors.
      PULL_MAX = 0.06   # of the photo's width
      PULL_THIN = 12    # times as long as wide
      EDGE_BAND = 4     # pixels at STRIP_PX that count as the outline's edge
      ON_EDGE = 0.5     # share of a strip's pixels on that band
      STRIP_PX = 640    # width the pieces are measured at
      # A pull is small. The Delilah's largest, a bath bar pull, was 0.05% of
      # the photo; the Cedar Creek's drawing (2026-12-04) also repainted the
      # island's drawer fronts, pieces of 0.5% and more, which would lay that
      # wood over any cabinet color.
      PULL_AREA = 0.002 # of the photo

      # 255 where a pull may be, 0 on edge strips and pieces too big to be a pull, at the photo's size.
      def no_edge_strips(changed, inside)
        scale = [STRIP_PX.to_f / changed.width, 1.0].min
        small = (changed.resize(scale, kernel: :linear) > 0).cast(:uchar)
        w = small.width
        h = small.height
        on = small.write_to_memory.unpack('C*').map(&:positive?)
        shape = (fit(inside.resize(scale, kernel: :linear), w, h) > 127).cast(:uchar)
        band = (shape & (shape.morph(disc(EDGE_BAND), :erode) < 128)).cast(:uchar)
        edge = band.write_to_memory.unpack('C*').map(&:positive?)
        seen = Array.new(w * h, false)
        drop = Array.new(w * h, false)
        longest = PULL_MAX * w
        (w * h).times do |i|
          next if seen[i] || !on[i]

          seen[i] = true
          members = flood(i, w, h, seen) { |k| on[k] }
          xs = members.map { |k| k % w }
          ys = members.map { |k| k / w }
          long, short = [xs.max - xs.min + 1, ys.max - ys.min + 1].minmax.reverse
          strip = long > longest && long > PULL_THIN * short && members.count { |k| edge[k] }.to_f / members.size >= ON_EDGE
          members.each { |k| drop[k] = true } if strip || members.size > PULL_AREA * w * h
        end
        keep = Vips::Image.new_from_memory(drop.map { |d| d ? 0 : 255 }.pack('C*'), w, h, 1, :uchar)
        keep = keep.morph(disc(1), :erode) # a strip's edge pixels dropped too, once scaled up
        (fit(keep.resize(1.0 / scale, kernel: :nearest), changed.width, changed.height) > 127)
      end

      # How far each drawn pixel is from the nearest photo pixel within
      # SHIFT_PX: a cabinet edge the drawing moved a pixel or two matches a
      # neighbor almost exactly (under SHIFT_MATCH) and is no change. Compared
      # straight across, the Delilah's kitchen (2026-12-04) kept dark lines down
      # every cabinet edge and the island's corner. Not a threshold of its
      # own: gold is near a white door's color, and the Roxy's 3 px
      # gold pulls measured only 36 from their nearest neighbor.
      SHIFT_PX = 3
      SHIFT_MATCH = 10

      # The distance from each drawn pixel to the box of photo colors within
      # SHIFT_PX (each Lab channel's min and max nearby): no more than the
      # distance to the nearest neighbor, and six rank filters instead of
      # 49 shifted comparisons, which held 3.6 GB on one photo.
      def shifted_delta(orig_lab, edit_lab)
        size = 2 * SHIFT_PX + 1
        bands = (0..2).map do |b|
          o = orig_lab.extract_band(b)
          e = edit_lab.extract_band(b)
          lo = o.rank(size, size, 0)
          hi = o.rank(size, size, size * size - 1)
          below = (lo - e).then { |x| (x > 0).ifthenelse(x, 0) }
          above = (e - hi).then { |x| (x > 0).ifthenelse(x, 0) }
          (below + above)**2
        end
        (bands[0] + bands[1] + bands[2])**0.5
      end

      # Hysteresis on the change map, then hole filling. A 0/255 image the
      # size of small.
      def regions(small, strong:, weak:)
        w = small.width
        h = small.height
        n = w * h
        values = small.cast(:float).write_to_memory.unpack('e*')
        keep = Array.new(n, false)
        seen = Array.new(n, false)
        min_size = (n * MIN_REGION).ceil

        n.times do |i|
          next if seen[i] || values[i] <= weak

          members = flood(i, w, h, seen) { |k| values[k] > weak }
          next if members.size < min_size || members.none? { |k| values[k] > strong }

          members.each { |k| keep[k] = true }
        end

        # Gaps in the surface: unkept areas that do not reach the photo's edge.
        gap_seen = Array.new(n, false)
        max_hole = (n * MAX_HOLE).floor
        n.times do |i|
          next if gap_seen[i] || keep[i]

          members = flood(i, w, h, gap_seen) { |k| !keep[k] }
          next if members.size > max_hole
          next if members.any? { |k| (x = k % w).zero? || x == w - 1 || (y = k / w).zero? || y == h - 1 }

          members.each { |k| keep[k] = true }
        end

        bytes = keep.map { |k| k ? 255 : 0 }.pack('C*')
        Vips::Image.new_from_memory(bytes, w, h, 1, :uchar).morph(disc(1), :dilate).morph(disc(1), :erode)
      end

      def flood(start, w, h, seen)
        seen[start] = true
        stack = [start]
        members = []
        until stack.empty?
          j = stack.pop
          members << j
          x = j % w
          [(j - 1 if x.positive?), (j + 1 if x < w - 1), (j - w if j >= w), (j + w if j < w * (h - 1))].each do |k|
            next if k.nil? || seen[k] || !yield(k)

            seen[k] = true
            stack << k
          end
        end
        members
      end

      def rgb(image)
        image = image.colourspace(:srgb) unless image.interpretation == :srgb
        image = image.flatten(background: [255, 255, 255]) if image.has_alpha?
        image.bands > 3 ? image.extract_band(0, n: 3) : image
      end

      # Image models return their own size (Lite draws at 1K); stretch back
      # onto the photo so the layer lines up pixel for pixel.
      def fit(image, width, height)
        return image if image.width == width && image.height == height

        out = image.resize(width.to_f / image.width, vscale: height.to_f / image.height)
        out.crop(0, 0, [width, out.width].min, [height, out.height].min).embed(0, 0, width, height, extend: :copy)
      end

      def disc(radius)
        size = radius * 2 + 1
        Vips::Image.new_from_array(Array.new(size) { |y| Array.new(size) { |x| (x - radius)**2 + (y - radius)**2 <= radius**2 ? 255 : 128 } })
      end
    end
  end
end

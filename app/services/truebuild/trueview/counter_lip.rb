# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # The sliver of old counter a cabinet drawing brings along under the
    # counter's front edge. Asked only for new cabinets, the model draws the
    # counter again too, a few pixels lower than it is in the photo, so the top
    # rows of the cabinets' outline hold the old counter. Nobody sees it while
    # the counter is as built; with another counter chosen it is a pale line
    # between the two. Live Oak's Defender S-2503A bath (2026-12-18): on 3 of 5
    # cabinet colors, 7 rows on a photo 1000 wide, on every check passed,
    # because a check sees one color at a time.
    #
    # Those rows are taken from the cabinets just below them (cover).
    #
    # Where the old counter goes on past REACH, or the photo as built shows it
    # there too, nothing was drawn low: the counter's outline stops short of the
    # counter's front edge. Painting cabinet over that would shave the counter
    # down, so it is left for the outline to be put right (:outline).
    module CounterLip
      module_function

      SURFACE = 'cabinets'
      COUNTER = 'countertop'
      # Rows, at a photo 1000 wide.
      REACH = 12           # how far below the edge old counter is looked for
      COUNTER_ROWS = (3..8)  # above the edge: the counter's own color
      CABINET_ROWS = (13..20) # below it: the cabinets'
      START = 3            # it begins at the edge, or it is something else
      TALL = 3             # shorter than this hides under the new counter's soft edge
      # Counter and cabinets closer than this (dE76) cannot be told apart, nor
      # would a buyer see the line.
      APART = 18.0
      NEARER = 0.7         # old counter: this much nearer the counter's color than the cabinets'
      # Lighter than the cabinets by this much (L*). A darker sliver reads as the
      # shadow a counter throws, and mostly is one: of 12 drawings looked at on
      # 2026-12-18 with a lip along a third of the edge or more, the 5 with no
      # line to see were all shadow under the counter of white cabinets.
      LIGHTER = 10.0
      RUN = 15             # columns side by side; a lone few are a handle or a door gap
      GAP = 3              # columns missing inside a run
      # Share of the edge with a lip above which there is a line to see: of 1,839
      # live cabinet drawings measured 2026-12-18, 69 were over it, and all 13
      # looked at (one a photo) showed one; under it about 4 of 17 did.
      SHARE = 0.15

      # The drawing with its lip covered, the same image when there is none.
      # mask: the cabinets' outline on record.
      def cover(drawn_bytes, source_bytes, mask)
        return drawn_bytes unless mask&.present? && mask.key == SURFACE

        counter = TruebuildSurfaceMask.find_by(source_url: mask.source_url, version: Surfaces::VERSION, surface: COUNTER)
        return drawn_bytes unless counter&.present?

        photo = Layer.rgb(Vips::Image.new_from_buffer(source_bytes, ''))
        drawn = Layer.fit(Layer.rgb(Vips::Image.new_from_buffer(drawn_bytes, '')), photo.width, photo.height).cast(:uchar)
        seen = look(drawn, photo, Trueview.mask_image(counter), Trueview.mask_image(mask))
        return drawn_bytes unless seen[:verdict] == :low

        fill(drawn, seen[:lips]).pngsave_buffer(compression: 1)
      rescue Vips::Error, Trueview::Error => e
        Rails.logger.warn("[TrueView] counter lip not looked for: #{e.message.first(200)}")
        drawn_bytes
      end

      # find, with what it comes to: :none, :low (drawn low, to be covered) or :outline.
      def look(drawn, photo, counter, cabinets)
        seen = find(drawn, photo, counter, cabinets)
        lips = seen[:lips]
        return seen.merge(verdict: :none) if lips.size <= SHARE * seen[:columns]

        s = photo.width / 1000.0
        # Alike beside lips is old counter deeper still (Live Oak's High Country
        # bath), where covering the rest left a patch.
        deep = seen[:alike] + lips.values.count { |tall| tall >= (REACH * s).round - 1 }
        built = find(photo, photo, counter, cabinets)[:lips].size
        seen.merge(verdict: deep > lips.size / 2 || built > lips.size / 2 ? :outline : :low)
      end

      # Each lip's rows, and its soft edge, from the cabinets' first rows under
      # it. Filled to one height along the edge, and from the mean of the columns
      # beside it along the edge's slope: each column filled to its own height
      # from its own pixel left teeth, and a mean straight across left dots.
      def fill(drawn, lips)
        w = drawn.width
        h = drawn.height
        s = w / 1000.0
        soft = (3 * s).ceil
        from = drawn.write_to_memory
        out = from.dup
        wide = (6 * s).ceil
        even(lips, (RUN * s).round).each do |track|
          track.each_with_index do |(x, y, tall), i|
            rows = tall + soft
            along = track[[i - wide, 0].max..(i + wide)]
            (1..rows).each do |k|
              down = rows + 1 + ((rows - k) / 3)
              near = along.filter_map { |c, edge| from.byteslice((((edge + down) * w) + c) * 3, 3).bytes if edge + down < h }
              next if near.empty?

              color = [0, 1, 2].map { |band| near.sum { |px| px[band] } / near.size }
              out[(((y + k) * w) + x) * 3, 3] = color.pack('C3')
            end
          end
        end
        Vips::Image.new_from_memory_copy(out, w, h, 3, :uchar).copy(interpretation: :srgb)
      end

      # The lips with a run's missing columns put in and each as tall as the
      # tallest within reach columns of it on the same edge. => [[[x, y, rows], ...], ...]
      def even(lips, reach)
        tracks = []
        lips.sort.each do |(x, y), tall|
          track = tracks.find { |t| x > t.last[0] && x - t.last[0] <= reach && (y - t.last[1]).abs <= reach }
          next tracks << [[x, y, tall]] unless track

          x0, y0, t0 = track.last
          ((x0 + 1)...x).each { |c| track << [c, (y0 + ((y - y0) * (c - x0) / (x - x0).to_f)).round, [t0, tall].max] }
          track << [x, y, tall]
        end
        tracks.map do |track|
          track.each_with_index.map { |(x, y, _), i| [x, y, track[[i - reach, 0].max..(i + reach)].map(&:last).max] }
        end
      end

      # drawn, photo: Vips images the photo's size; counter, cabinets: their
      # outlines. => { columns: edge columns looked at, lips: { [x, y] => rows } },
      # y the counter's last row; alike: columns
      # with the counter's color even past REACH.
      def find(drawn, photo, counter, cabinets)
        w = photo.width
        h = photo.height
        s = w / 1000.0
        on = flat(counter, w, h).write_to_memory
        under = flat(cabinets, w, h).write_to_memory
        edges = edges(on, under, w, h, s)
        return { columns: 0, lips: {}, alike: 0 } if edges.empty?

        new_px = lab(drawn)
        old_px = lab(photo)
        alike = 0
        lips = edges.each_with_object({}) do |(x, y), found|
          top = mean(old_px, x, COUNTER_ROWS.map { |k| y - (k * s).round }, w)
          below = mean(new_px, x, CABINET_ROWS.map { |k| y + (k * s).round }, w)
          if distance(top, below) < APART
            alike += 1
            next
          end

          rows = (1..(REACH * s).round).select do |k|
            p = at(new_px, x, y + k, w)
            p[0] > below[0] + LIGHTER && distance(p, top) < distance(p, below) * NEARER
          end
          next if rows.empty? || rows.first > START * s

          tall = rows.each_cons(2).take_while { |a, b| b - a <= 2 }.map(&:last).last || rows.first
          found[[x, y]] = tall if tall >= TALL * s
        end
        { columns: edges.size, lips: runs(lips, s), alike: alike }
      end

      # Only lips that go on from column to column, the edge stepping a row or
      # two at a time.
      def runs(lips, s)
        open = []
        done = []
        lips.keys.sort.each do |x, y|
          run = open.find { |r| x > r.last[0] && x - r.last[0] <= GAP && (y - r.last[1]).abs <= 4 }
          run ? run << [x, y] : open << [[x, y]]
          ended, open = open.partition { |r| x - r.last[0] > GAP }
          done.concat(ended)
        end
        (done + open).select { |r| r.size >= RUN * s }.flatten(1).to_h { |k| [k, lips[k]] }
      end

      # [x, y] where the counter's outline ends over cabinets.
      def edges(on, under, w, h, s)
        deep = (CABINET_ROWS.last * s).round
        found = []
        w.times do |x|
          i = x
          (0...(h - deep - 1)).each do |y|
            if on.getbyte(i) > 127 && on.getbyte(i + w) <= 127 && y >= (COUNTER_ROWS.last * s).round &&
               [4, 8, deep].all? { |k| under.getbyte(i + (k * w)) > 127 }
              found << [x, y]
            end
            i += w
          end
        end
        found
      end

      def flat(image, w, h)
        image = image.extract_band(0) if image.bands > 1
        Layer.fit(image, w, h).cast(:uchar)
      end

      # Six bytes a pixel, read where needed: as Ruby numbers a 2560 wide photo would take 100 MB.
      def lab(image) = image.colourspace(:labs).write_to_memory

      def at(px, x, y, w)
        l, a, b = px.unpack('s3', offset: ((y * w) + x) * 6)
        [l / 327.67, a / 256.0, b / 256.0]
      end

      def mean(px, x, ys, w)
        points = ys.map { |y| at(px, x, y, w) }
        [0, 1, 2].map { |b| points.sum { |p| p[b] } / points.size }
      end

      def distance(a, b) = Math.sqrt(a.zip(b).sum { |p, q| (p - q)**2 })
    end
  end
end

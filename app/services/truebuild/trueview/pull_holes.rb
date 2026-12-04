# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # Takes the photo's own pulls away wherever a pull is picked.
    #
    # A cabinet color is drawn keeping the photo's pulls, and a pulls layer
    # is only the new pulls (Layer.pulls). Stacked, the new pulls never sat
    # exactly on the old ones: on the Delilah (2026-12-04) Brushed Gold Bar
    # over Eastern White showed black round every gold pull, and at the size
    # of the picture the pulls read as black.
    #
    # So, per photo, the hole is where any of its pulls layers drew a pull,
    # grown by GROW to take in the old pull beside it. Each cabinet layer on
    # the photo gets a copy with the hole filled from the door around it
    # (usage 'no_pulls'), and the photo gets a patch doing the same to its
    # own cabinets (usage 'pull_patch' on each pulls layer). With a pull
    # picked, the designer lays the patch on the photo, the cabinets without
    # pulls on that, and the pulls on top. Nothing is drawn: it is free.
    module PullHoles
      module_function

      VERSION = 1
      GROW = 6 # px at the photo's size: most of the Delilah's gold pulls sat up to 4 px off the black ones
      # One sat 12 px off. Near a drawn pull (within NEAR), wherever the
      # drawing differs from the photo by more than OLD_PULL_DE the old pull
      # was there and the drawing put door over it: that is hole too.
      NEAR = 18
      OLD_PULL_DE = 20
      # A cabinet drawing redraws the pulls itself, not always where the
      # photo has them (the Delilah's Eastern White put one 10 px over). In a
      # cabinet layer, near a drawn pull, a mark that stands out from the door
      # around it by more than OWN_PULL_DE is its own pull: hole too.
      OWN_PULL_DE = 25
      SCALES = [3, 8, 20].freeze # sigmas the hole is filled at, smallest first

      # Every photo with a pulls layer, brought up to date. Cheap when nothing changed.
      def sweep
        pulls_rows.distinct.pluck(:source_url).each do |url|
          call(url)
        rescue StandardError => e
          raise if Credits.error?(e)

          Rails.logger.warn("[TrueView] pull holes #{url.to_s.first(120)}: #{e.message.first(200)}")
        end
      end

      def pulls_rows
        TruebuildRender.where(purpose: 'layer', status: 'done').where.not(layer_url: nil)
                       .where("selection->0->>'surface' ~* ?", '(\\mpulls?\\M|\\mknobs?\\M|hardware)')
      end

      # => number of layers made
      def call(source_url)
        pulls = pulls_rows.where(source_url: source_url).order(:id).to_a.select { |r| Surfaces.hardware?(surface_of(r)) }
        return 0 if pulls.empty?

        key = digest(pulls)
        cabinets = TruebuildRender.where(purpose: 'layer', status: 'done', source_url: source_url).where.not(layer_url: nil).to_a
                                  .select { |r| Surfaces.category(surface_of(r)) == 'cabinets' && !Surfaces.hardware?(surface_of(r)) }
        stale_cabinets = cabinets.reject { |r| current?(r.usage['no_pulls'], key, r.layer_url) }
        stale_pulls = pulls.reject { |r| current?(r.usage['pull_patch'], key) }
        return 0 if stale_cabinets.empty? && stale_pulls.empty?

        photo = Layer.rgb(Vips::Image.new_from_buffer(Trueview.fetch_source(source_url)[:bytes], ''))
        hole, near = hole(pulls, photo, photo.width, photo.height)
        made = 0
        if stale_pulls.any?
          url = Trueview.store(pulls.first, patch(photo, hole), 'image/webp', suffix: "pull-patch-#{key[0, 10]}")
          stale_pulls.each { |r| r.update!(usage: r.usage.merge('pull_patch' => { 'hole' => key, 'url' => url })) }
          made += 1
        end
        stale_cabinets.each do |r|
          GC.start # the last layer's images, freed before the next is opened
          layer = Vips::Image.new_from_buffer(Trueview.fetch_source(r.layer_url)[:bytes], '')
          url = Trueview.store(r, without(layer, hole, near), 'image/webp', suffix: "no-pulls-#{key[0, 10]}")
          r.update!(usage: r.usage.merge('no_pulls' => { 'hole' => key, 'for' => r.layer_url, 'url' => url }))
          made += 1
        end
        made
      end

      def surface_of(render)
        render.selection.first&.dig('surface')
      end

      def digest(pulls)
        Digest::SHA256.hexdigest([VERSION, *pulls.map(&:layer_url).sort].join("\n"))
      end

      def current?(entry, key, layer_url = nil)
        entry.is_a?(Hash) && entry['hole'] == key && (layer_url.nil? || entry['for'] == layer_url)
      end

      # [hole, near]: 255 where any pulls layer drew a pull, grown by GROW,
      # and where near it the drawing covered the photo's own pull; and the
      # area within NEAR of a drawn pull.
      def hole(pulls, photo, width, height)
        photo_lab = photo.gaussblur(0.8).colourspace(:lab).copy_memory
        nears = []
        parts = pulls.map do |r|
          img = Layer.fit(Vips::Image.new_from_buffer(Trueview.fetch_source(r.layer_url)[:bytes], ''), width, height)
          next Vips::Image.black(width, height) unless img.bands == 4

          drawn = (img.extract_band(3) > 64).copy_memory
          nears << drawn.morph(Layer.disc(NEAR), :dilate).copy_memory
          part = drawn.morph(Layer.disc(GROW), :dilate)
          if r.image_url.present?
            drawing = Layer.fit(Layer.rgb(Vips::Image.new_from_buffer(Trueview.fetch_source(r.image_url)[:bytes], '')), width, height)
            covered = photo_lab.dE76(drawing.gaussblur(0.8).colourspace(:lab)) > OLD_PULL_DE
            part |= (covered & nears.last).morph(Layer.disc(2), :dilate)
          end
          part.cast(:uchar).copy_memory
        end
        near = nears.reduce { |a, b| a | b } || Vips::Image.black(width, height)
        [parts.reduce { |a, b| a | b }.cast(:uchar).copy_memory, near.cast(:uchar).copy_memory]
      end

      # The photo with the hole filled, shown only in the hole.
      def patch(photo, hole)
        filled = fill(photo, hole < 128, hole)
        alpha = hole.gaussblur(1).cast(:uchar)
        filled.bandjoin(alpha).webpsave_buffer(Q: 85, alpha_q: 90)
      end

      # A cabinet layer with the hole filled from its own doors.
      def without(layer, hole, near)
        layer = Layer.fit(layer, hole.width, hole.height)
        rgb = layer.extract_band(0, n: 3)
        lab = rgb.colourspace(:lab)
        own = near & (lab.dE76(rgb.gaussblur(5).colourspace(:lab)) > OWN_PULL_DE)
        hole = (hole | own.morph(Layer.disc(2), :dilate)).cast(:uchar).copy_memory
        alpha = layer.bands == 4 ? layer.extract_band(3) : Vips::Image.black(hole.width, hole.height) + 255
        known = (alpha > 200) & (hole < 128)
        filled = fill(rgb, known, hole)
        soft = hole.gaussblur(1) / 255.0
        mixed = (filled.cast(:float) * soft + rgb.cast(:float) * (soft * -1 + 1)).cast(:uchar)
        mixed.bandjoin(alpha.cast(:uchar)).webpsave_buffer(Q: 82, alpha_q: 90)
      end

      # Fills where known is 0 from the known pixels nearby, widening the
      # neighborhood until every gap is reached (normalized blur). With hole,
      # only the box round it is worked on: on the whole photo, in floats, one
      # photo's patch and three cabinet copies held 1.3 GB.
      def fill(rgb, known, hole = nil)
        if hole
          left, top, width, height = hole.find_trim(threshold: 1, background: [0])
          return rgb if width.zero? || height.zero?

          pad = SCALES.max * 3
          left = [left - pad, 0].max
          top = [top - pad, 0].max
          width = [width + 2 * pad, rgb.width - left].min
          height = [height + 2 * pad, rgb.height - top].min
          part = fill(rgb.crop(left, top, width, height), known.crop(left, top, width, height))
          return rgb.insert(part, left, top).copy_memory
        end
        img = rgb.cast(:float).copy_memory
        have = (known > 0).ifthenelse(1, 0).cast(:float).copy_memory
        SCALES.each do |sigma|
          weight = have.gaussblur(sigma)
          estimate = (img * have).gaussblur(sigma) / (weight + 1e-6)
          reached = (have < 0.5) & (weight > 0.02)
          img = reached.ifthenelse(estimate, img).copy_memory
          have = reached.ifthenelse(1, have).cast(:float).copy_memory
        end
        (img + 0.5).cast(:uchar) # rounded, not cut down
      end
    end
  end
end

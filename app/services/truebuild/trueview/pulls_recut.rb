# frozen_string_literal: true

module Truebuild
  module Trueview
    # Cuts pull and knob layers drawn before they were cut to the pulls alone
    # (Layer.pulls) again, from the drawing already paid for. Cut to the whole
    # cabinets outline, a pulls layer put the photo's cabinets back over the
    # buyer's cabinet color, so the designer showed one or the other. The
    # drawing passed its check already and the new layer is part of it, so
    # nothing is checked again: this costs nothing.
    module PullsRecut
      module_function

      CUT = 3 # bump with the cut, so a browser holding the old layer gets the new one

      # => { 'recut' => n, 'skipped' => n }
      # again: cut those already cut again too, after the cut itself changed.
      def call(renders = TruebuildRender.all, again: false)
        tally = Hash.new(0)
        renders.where(purpose: 'layer', status: 'done').where.not(image_url: nil).find_each do |render|
          next unless Surfaces.hardware?(render.selection.first&.dig('surface'))
          next if render.usage['pulls_cut'] && !again

          tally[one(render)] += 1
        rescue StandardError => e
          Rails.logger.warn("[TrueView] pulls recut #{render.id}: #{e.message.first(200)}")
          tally['skipped'] += 1
        end
        tally
      end

      def one(render)
        surface = render.selection.first&.dig('surface')
        mask = TruebuildSurfaceMask.find_by(source_url: render.source_url, surface: Surfaces.category(surface), version: Surfaces::VERSION)
        return 'skipped' unless mask&.present?

        source = Trueview.fetch_source(render.source_url)
        drawn = Trueview.fetch_source(render.image_url)
        layer = Layer.build(source[:bytes], drawn[:bytes], mask: Trueview.mask_image(mask),
                                                           blocked: Trueview.blocked_image(mask, source[:bytes]), surface: surface)
        render.update!(layer_url: Trueview.store(render, layer[:bytes], layer[:mime], suffix: "pulls-layer-v#{CUT}"),
                       mask_coverage: layer[:coverage], usage: render.usage.merge('pulls_cut' => true))
        'recut'
      end
    end
  end
end

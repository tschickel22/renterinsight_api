# frozen_string_literal: true

module Truebuild
  module Trueview
    # Each cabinet color drawn with each pull, on every photo that has both
    # drawn on their own. Laid over another cabinet color, a pulls drawing
    # never lined up with the photo's pulls: on the Delilah, Brushed Gold Bar
    # over Eastern White showed black round the gold. Drawn together, the
    # four Delilah kitchen trials (2026-12-04) had every pull whole, in the
    # right finish and in its place. The buyer API sends them as combos.
    #
    # A row keeps the cabinets first (Trueview.pulls_of), and is checked
    # against the cabinet color's sample (usage check_swatch_id).
    module Combos
      module_function

      # Statuses that mean a combination is drawn, being drawn, or was looked at.
      HAVE = %w[queued running done rejected].freeze

      # => [{ variant_id:, photo:, room:, cabinets:, pulls: }], the ones not drawn yet.
      def missing(variant_ids = nil)
        singles = TruebuildRender.where(purpose: 'layer', status: 'done').where.not(layer_url: nil)
                                 .where('jsonb_array_length(selection) = 1')
        singles = singles.where(catalog_plan_variant_id: variant_ids) if variant_ids
        have = TruebuildRender.where(purpose: 'layer', status: HAVE).where('jsonb_array_length(selection) = 2')
                              .pluck(:source_url, :selection_key).to_set
        singles.to_a.group_by { |r| [r.catalog_plan_variant_id, r.source_url, r.room] }.flat_map do |(variant_id, photo, room), rows|
          finishes = rows.map { |r| r.selection.first }.uniq
          pulls = finishes.select { |f| Surfaces.hardware?(f['surface']) }
          cabinets = finishes.select { |f| !Surfaces.hardware?(f['surface']) && Surfaces.category(f['surface']) == 'cabinets' }
          cabinets.product(pulls).filter_map do |cab, pull|
            next if have.include?([photo, TruebuildRender.key_for([cab, pull])])

            { variant_id: variant_id, photo: photo, room: room, cabinets: cab, pulls: pull }
          end
        end
      end

      # Queues the missing drawings (limit: at most this many). => how many.
      def queue!(variant_ids = nil, limit: nil)
        return 0 if Credits.out? # each would fail at once

        todo = missing(variant_ids)
        todo = todo.first(limit) if limit
        spec = MODELS.fetch(Buyer::MODEL)
        variants = CatalogPlanVariant.where(id: todo.map { |c| c[:variant_id] }.uniq).index_by(&:id)
        todo.each do |c|
          variant = variants[c[:variant_id]]
          finishes = [c[:cabinets], c[:pulls]].map { |f| { 'surface' => f['surface'], 'value' => f['value'] } }
          normalized = TruebuildRender.normalize(finishes)
          swatches = Trueview.swatches_for(variant, normalized)
          cabinet_swatch = swatches[normalized.index { |f| !Surfaces.hardware?(f['surface']) }]
          row = TruebuildRender.create!(
            catalog_plan_variant_id: variant.id, room: c[:room], source_url: c[:photo], selection: finishes,
            selection_key: TruebuildRender.key_for(finishes), model_key: Buyer::MODEL, provider: spec[:provider],
            model: spec[:model], purpose: 'layer', prompt: Trueview.prompt(room: c[:room], selection: normalized, swatches: swatches),
            usage: { 'swatch_ids' => swatches.compact.map(&:id), 'check_swatch_id' => cabinet_swatch&.id, 'combo' => true }.compact
          )
          TruebuildRenderJob.set(queue: :low, priority: 0).perform_later(row.id)
        end
        todo.size
      end
    end
  end
end

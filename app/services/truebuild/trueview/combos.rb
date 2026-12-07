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

      # Queues the missing drawings (limit: at most this many), drawn now. => how many.
      def queue!(variant_ids = nil, limit: nil)
        return 0 if Credits.out? # each would fail at once

        todo = missing(variant_ids)
        todo = todo.first(limit) if limit
        create_rows(todo).each { |row| TruebuildRenderJob.set(queue: :low, priority: 0).perform_later(row.id) }
        todo.size
      end

      # A factory run draws its models' combinations once their single
      # finishes are drawn, in the run's own mode: a batch run at Google's
      # batch price (run 38 drew Timber Creek's 202 this way, 2026-12-06),
      # within what is left of its budget. Once per run. => how many.
      def queue_for_run!(run)
        return 0 if run.progress['combos_queued'] || Credits.out?

        todo = missing(run.variant_ids)
        rate = FactoryRun.rates(batch: run.batch?)[:layer].to_f
        left = run.budget_usd.to_f - [run.committed_usd, run.spent_usd].max
        todo = todo.first(rate.positive? ? [(left / rate).floor, 0].max : todo.size)
        run.reload.update!(progress: run.progress.merge('combos_queued' => todo.size,
                                                        'committed_usd' => (run.committed_usd + todo.size * rate).round(2)))
        rows = create_rows(todo, usage: { 'factory_run_id' => run.id }.merge(run.batch? ? { 'batch' => true } : {}),
                                 status: run.batch? ? 'queued' : nil)
        rows.each { |row| TruebuildRenderJob.set(queue: :low).perform_later(row.id) } unless run.batch? # a batch run's tick sends them
        rows.size
      end

      def create_rows(todo, usage: {}, status: nil)
        spec = MODELS.fetch(Buyer::MODEL)
        variants = CatalogPlanVariant.where(id: todo.map { |c| c[:variant_id] }.uniq).index_by(&:id)
        todo.map do |c|
          variant = variants[c[:variant_id]]
          finishes = [c[:cabinets], c[:pulls]].map { |f| { 'surface' => f['surface'], 'value' => f['value'] } }
          normalized = TruebuildRender.normalize(finishes)
          swatches = Trueview.swatches_for(variant, normalized)
          cabinet_swatch = swatches[normalized.index { |f| !Surfaces.hardware?(f['surface']) }]
          TruebuildRender.create!(
            { catalog_plan_variant_id: variant.id, room: c[:room], source_url: c[:photo], selection: finishes,
              selection_key: TruebuildRender.key_for(finishes), model_key: Buyer::MODEL, provider: spec[:provider],
              model: spec[:model], purpose: 'layer', prompt: Trueview.prompt(room: c[:room], selection: normalized, swatches: swatches),
              usage: { 'swatch_ids' => swatches.compact.map(&:id), 'check_swatch_id' => cabinet_swatch&.id, 'combo' => true }
                       .compact.merge(usage) }.merge(status ? { status: status } : {})
          )
        end
      end
    end
  end
end

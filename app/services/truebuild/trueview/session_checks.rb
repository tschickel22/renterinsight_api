# frozen_string_literal: true

module Truebuild
  module Trueview
    # A factory run's checks done in a Claude Code session instead of through
    # Anthropic's API (backlog E80). Claude checks were 35 to 40% of TrueView's
    # drawing spend (2026-10-18); a session already paid for on Tom's plan can
    # look at the same images and judge them on the same rubric.
    #
    # A run started with checks: 'session' draws as usual. Where it would call
    # LayerCheck, the drawing (or a plain color laid on, Tint) is cut and saved
    # waiting for a verdict: still "running", so the run does not finish, and
    # marked awaiting_check. A session lists them (pending), judges each on the
    # photo, and hands back verdicts (apply!), which do what the API's verdict
    # would have: pass, draw again, or hold back for the run's end.
    #
    # Outline checks wait for the session too, while one is there
    # (OutlineChecks). Photo picks still go through the API.
    #
    # A run drawing right away (not batched) does the same since 2026-12-17:
    # each drawing job draws once (draw_once!) and leaves the verdict to the
    # session; a failed one is queued as a new job with the note, as a batch
    # run's next batch would draw it. A verdict nobody gives within
    # UNATTENDED is given by the API instead (fallback!), so a run nobody
    # is watching still finishes, as it did before.
    module SessionChecks
      module_function

      UNATTENDED = 20.minutes

      def session?(render)
        id = render.usage['factory_run_id'] or return false
        TruebuildFactoryRun.where(id: id).where("progress->>'checks' = 'session'").exists?
      end

      # A recut waits for the session only while its run is drawing: the run's
      # tick is what hands a forgotten verdict to the API (fallback!), so a
      # recut of a finished run's drawing (an outline accepted later) is
      # checked by the API as before.
      def recut?(render)
        render.purpose == 'layer' && session?(render) &&
          TruebuildFactoryRun.where(id: render.usage['factory_run_id'], status: 'running').exists?
      end

      # kind: 'batch' (a drawing Google returned), 'tint' (a color laid on), 'recolor' (the photo's finish recolored)
      # 'style' (a paint color laid on a wall style, judged on the styled picture: shown or hidden, WallStyles)
      # or 'recut' (an earlier drawing cut to a new outline: passed or hidden, never drawn again).
      def await!(render, kind:, layer:, image: nil, usage: {})
        color = LayerCheck.laid_color(layer[:bytes]) if LAID.include?(kind)
        attrs = { status: 'running', layer_url: Trueview.store(render, layer[:bytes], layer[:mime], suffix: "#{kind}-layer"),
                  mask_coverage: layer[:coverage],
                  usage: render.usage.except('batch_drawn').merge(usage).merge('awaiting_check' => { 'kind' => kind, 'at' => Time.current.iso8601, 'laid_color' => color }.compact) }
        attrs[:image_url] = Trueview.store(render, image[:bytes], image[:mime], suffix: kind) if image
        render.update!(attrs)
      end

      # One drawing for a run that draws right away, the model and notes
      # chosen as a batch run's next batch would choose them (Batch), cut and
      # left for the session. => the row.
      def draw_once!(render, ctx, aspect)
        key = Batch.next_model(render)
        result, cost = Trueview.draw(MODELS.fetch(key), ctx[:source], Batch.asked(render, ctx[:prompt], key), ctx[:samples], aspect)
        spent = (render.cost_usd.to_f + cost).round(4)
        unless result
          return render.update!(status: 'failed', cost_usd: spent,
                                error: "The model changed the photo's framing #{Trueview::DRAW_ATTEMPTS} times")
        end

        layer = Layer.build(ctx[:source][:bytes], result[:bytes], mask: Trueview.mask_image(ctx[:mask]),
                                                                  blocked: Trueview.blocked_image(ctx[:mask], ctx[:source][:bytes]))
        render.update!(cost_usd: spent, model: result[:model] || render.model,
                       usage: render.usage.merge(result[:usage]).merge('batch_model' => key))
        await!(render, kind: 'drawing', layer: layer, image: result)
        render
      end

      def waiting(run = nil)
        rows = run ? run.renders : TruebuildRender.where(purpose: 'layer')
        rows.where(status: 'running').where("usage ? 'awaiting_check'")
            .where("usage->'awaiting_check'->>'via' IS DISTINCT FROM 'claude_batch'") # Anthropic's batch has those (ClaudeCheckBatch)
      end

      # What a session needs to judge each one: the photo, the layer to lay
      # over it, the factory sample, and the rubric the API check is given.
      def pending(run = nil, limit: 200)
        waiting(run).order(:id).limit(limit).map do |r|
          surface = r.selection.first&.dig('surface')
          value = r.selection.first&.dig('value')
          swatch = CatalogSwatch.find_by(id: Array(r.usage['swatch_ids']).first)
          { id: r.id, run_id: r.usage['factory_run_id'], kind: r.usage.dig('awaiting_check', 'kind'), photo_url: r.usage['check_photo'] || r.source_url, layer_url: r.layer_url,
            surface: surface, value: value, sample_url: swatch&.image_url, hex: swatch&.hex,
            rubric: rubric(surface, value, swatch, Trueview.pulls_of(r.selection), laid: laid_as(r),
                                                                         photo_url: r.source_url) }
        end
      end

      # Whose color came from the sample by arithmetic: the color as measured
      # (LayerCheck.laid_color), true when it was not, false for a drawing.
      LAID = %w[tint style].freeze

      def laid_as(render)
        asked = render.usage['awaiting_check'].to_h
        LAID.include?(asked['kind']) && (asked['laid_color'] || true)
      end

      def rubric(surface, value, swatch, pulls = nil, laid: false, photo_url: nil)
        "The photo with the #{surface} changed to #{value}. Is all of the visible #{surface} in the new finish, evenly, " \
          "with nothing else changed or added?#{LayerCheck.scope(surface, value, pulls, photo_url: photo_url)}#{LayerCheck.match_rule(swatch, swatch&.hex, laid: laid)} " \
          "Score #{LayerCheck::TOOL[:input_schema][:properties][:score][:description]}. Passes at #{LayerCheck::MIN_SCORE} or more."
      end

      # A session's verdicts: { id => { score, note } } with the run they are
      # for under 'run'. Another run's drawings, and any judged since the list
      # was made, are left alone and counted. Two sessions working one shared
      # list on 2026-12-17 had Cavco's pass two Clayton Buckeye drawings that
      # Buckeye's had failed (a doubled fascia, a sage green siding).
      # => { 'done' => 3, 'other_run' => 1, ... }
      def apply_all!(verdicts)
        verdicts = verdicts.to_h.stringify_keys
        run_id = verdicts.delete('run').to_i
        raise ArgumentError, 'Say which run the verdicts are for' unless run_id.positive?

        outlines, verdicts = verdicts.partition { |id, _| id.start_with?('o') }.map(&:to_h)
        verdicts.each_with_object(OutlineChecks.apply_all!(run_id, outlines)) do |(id, verdict), tally|
          row = TruebuildRender.find_by(id: id)
          left = if row.nil? then 'missing'
                 elsif row.usage['factory_run_id'].to_i != run_id then 'other_run'
                 elsif row.status != 'running' || row.usage['awaiting_check'].blank? then 'already_judged'
                 end
          next tally[left] += 1 if left

          apply!(row, verdict)
          tally[row.reload.status] += 1
        end
      end

      # verdict: { 'score' => 1..5, 'note' => '...' }. => the row.
      def apply!(render, verdict)
        return render unless render.status == 'running' && render.usage['awaiting_check']

        score = verdict['score'].to_i
        check = { 'score' => score, 'note' => verdict['note'].to_s.strip.presence, 'ok' => score >= LayerCheck::MIN_SCORE, 'by' => verdict['by'].presence || 'session' }
        kind = render.usage.dig('awaiting_check', 'kind')
        usage = render.usage.except('awaiting_check')
        if %w[tint recolor].include?(kind) then laid_verdict(render, check, usage, kind)
        elsif %w[recut style].include?(kind) then recut_verdict(render, check, usage)
        else drawing_verdict(render, check, usage)
        end
        run = TruebuildFactoryRun.find_by(id: render.usage['factory_run_id'])
        FactoryRun.drawing_finished!(run) if run
        render
      end

      # A tint or a recolor (laid on the photo, no image model).
      def laid_verdict(render, check, usage, kind)
        done_flag = kind == 'tint' ? 'tinted' : 'recolored'
        if check['ok']
          render.update!(status: 'done', model: kind, latency_ms: 0,
                         usage: usage.merge(done_flag => true, 'mask_version' => Layer::VERSION, 'check' => check, 'outlined' => true))
        else
          # Drawn instead, in the run's next batch or right away, as a failed API check would.
          render.update!(status: 'queued', layer_url: nil, image_url: nil,
                         usage: usage.merge("#{kind}_failed" => true, "#{kind}_note" => check['note']).compact)
          draw_now(render)
        end
      end

      # As Trueview.recut! does with the API's verdict: shown or hidden.
      def recut_verdict(render, check, usage)
        render.update!(status: check['ok'] ? 'done' : 'rejected', latency_ms: 0,
                       error: (check['ok'] ? nil : "Hidden: #{check['note'] || 'failed its check'}"),
                       usage: usage.merge('mask_version' => Layer::VERSION, 'check' => check, 'outlined' => true))
      end

      def drawing_verdict(render, check, usage)
        tries = usage['tries'].to_i + 1
        notes = Array(usage['notes']) + [check['note']].compact
        render.usage = usage
        if !check['ok'] && tries < Batch.limit(render) && !HeldSummary.shown_anyway?(render, check)
          Batch.again(render, tries, notes, nil)
          return draw_now(render)
        end

        attrs = { status: check['ok'] ? 'done' : 'rejected', error: (check['ok'] ? nil : "Hidden: #{check['note'] || 'failed its check'}"),
                  usage: usage.merge('mask_version' => Layer::VERSION, 'check' => check, 'outlined' => true, 'tries' => tries, 'notes' => notes) }
        attrs[:usage]['escalated'] = true if usage['batch_model'] == ESCALATE_TO
        render.update!(attrs)
      end

      # A run drawing right away has no next batch: the drawing is queued as
      # its own job. A batch run's next batch picks it up as before.
      def draw_now(render)
        run = TruebuildFactoryRun.find_by(id: render.usage['factory_run_id'])
        TruebuildRenderJob.perform_later(render.id) if run && !run.batch?
        render
      end

      # Verdicts nobody gave within UNATTENDED, given by the API check as an
      # API run would have: the same rubric on the same images, so a run
      # left overnight finishes. => how many.
      def fallback!(run = nil, older_than: UNATTENDED, limit: 50)
        rows = waiting(run).where(updated_at: ...older_than.ago).where("usage->'awaiting_check'->>'fallback' IS NULL")
                           .order(:id).limit(limit).to_a
        rows.each do |r|
          # Marked, so the next tick does not queue it again while it waits its turn.
          r.update_columns(usage: r.usage.merge('awaiting_check' => r.usage['awaiting_check'].merge('fallback' => Time.current.iso8601)))
          TruebuildSessionFallbackJob.perform_later(r.id)
        end
        rows.size
      end

      # One verdict from the API. => the row.
      def api_verdict!(render)
        return render unless render.status == 'running' && render.usage['awaiting_check'] && render.layer_url.present?

        kind = render.usage.dig('awaiting_check', 'kind')
        source = Trueview.fetch_source(render.usage['check_photo'] || render.source_url)
        layer = Trueview.fetch_source(render.layer_url)
        verdict = LayerCheck.judge(source[:bytes], layer[:bytes], surface: render.selection.first&.dig('surface'),
                                                                 value: render.selection.first&.dig('value'),
                                                                 pulls: Trueview.pulls_of(render.selection),
                                                                 laid: %w[tint recolor style].include?(kind), **Batch.check_with(render))
        render.update_columns(cost_usd: (render.cost_usd.to_f + verdict['cost_usd'].to_f).round(4))
        apply!(render, { 'score' => verdict['score'], 'note' => verdict['note'], 'by' => 'api' })
      end
    end
  end
end

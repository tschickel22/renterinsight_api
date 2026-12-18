# frozen_string_literal: true

module Truebuild
  module Trueview
    # A factory run's outline checks done in a Claude Code session instead of
    # through Anthropic's API (backlog E80 phase 2, Tom 2026-12-18: "outline
    # checks in terminal when possible").
    #
    # Surfaces.find! paints an outline, asks whether it is right and may try
    # again, all in one job; a session cannot answer in the middle of a job. So
    # each try is kept here (trace), and where the API would be asked (check)
    # the question is kept too and Waiting is raised: the drawing goes back in
    # line, marked, at no cost. With the verdict in, the drawing is prepared
    # again and find! runs from the top: the kept tries are read back rather
    # than painted and paid for again, and the verdict is there.
    #
    # One waiting outline holds up every color of its surface, so a run waits
    # only while a session is there (attend!, renewed by every list and every
    # verdict), and for TAKEOVER at most: then the API is asked, as before. A
    # run nobody watches is never slower than it was.
    #
    # Only a run's own drawings wait. Buyers' drawings, lab trials, Outline
    # review's and the repair's "outline again" (Surfaces.redo!) ask the API.
    module OutlineChecks
      module_function

      class Waiting < StandardError
        attr_reader :row

        def initialize(row)
          @row = row
          super("Waiting on an outline check (#{row.surface})")
        end
      end

      TAKEOVER = 10.minutes # half a drawing's: one outline holds up many drawings
      ATTENDED_FOR = 10.minutes
      # 'session' or 'api', apart from the drawing checks' setting. 'api' until
      # the first run's verdicts have been compared with the API's on 20 outlines.
      MODE = 'trueview_outline_check_mode'
      DEFAULT_MODE = 'api'

      # Prepares a drawing with its run known, so its outlines may wait.
      def for_render(render, &)
        id = render.usage['factory_run_id']
        run = TruebuildFactoryRun.find_by(id: id) if id
        run = nil unless run && run.status == 'running' && run.progress['checks'] == 'session'
        with_run(run, &)
      end

      # Work that must finish in one go: checked by the API.
      def straight_through(&) = with_run(nil, &)

      def with_run(run)
        before = current
        ActiveSupport::IsolatedExecutionState[:trueview_outline_run] = run
        yield
      ensure
        ActiveSupport::IsolatedExecutionState[:trueview_outline_run] = before
      end

      def current = ActiveSupport::IsolatedExecutionState[:trueview_outline_run]

      def attend!(run, minutes: nil)
        till = (minutes ? minutes.to_i.clamp(1, 240).minutes : ATTENDED_FOR).from_now
        known = attended_until(run)
        till = [till, known].compact.max unless minutes
        Setting.set('platform', nil, "outline_checks:attended:#{run.id}", till.iso8601)
      end

      def attended_until(run)
        Time.zone.parse(Setting.get('platform', nil, "outline_checks:attended:#{run.id}", '').to_s)
      rescue ArgumentError
        nil
      end

      def ask?(run)
        return false unless run && Setting.get('platform', nil, MODE, DEFAULT_MODE).to_s == 'session'

        attended_until(run)&.future? || false
      end

      # One try at an outline: the block paints it and returns
      # { mask:, model:, cost_usd: } or { attempt:, cost_usd: } for a try that
      # gave nothing to check. A kept try is read back, not painted again.
      def trace(source_url, key, step)
        run = current or return yield
        row = find(source_url, key, step, 'first')
        return kept(row) if row

        made = yield
        return made unless ask?(run)

        attrs = { truebuild_factory_run_id: run.id, model: made[:model], cost_usd: made[:cost_usd].to_f, attempt: made[:attempt] }
        attrs[:mask_url] = store_mask(source_url, key, made[:mask]) if made[:mask]
        row = create(source_url, key, step, 'first', attrs)
        # Another drawing's try was kept first: that is the one asked about.
        row.mask_url == attrs[:mask_url] ? made : kept(row)
      end

      # The check of one try. sheet: the photo with the outline laid on, a Vips
      # image. The block asks the API. judged turns a session's answer into
      # what the API's would have become (Surfaces.judged).
      def check(source_url, key, step, stage, question:, sheet:, judged:)
        run = current or return yield
        row = find(source_url, key, step, stage)
        return judged.call(row.verdict).merge('cost_usd' => 0.0, 'checked_by' => 'session') if row&.status == 'answered'
        return yield if row&.status == 'api' || !ask?(run)

        # A session that came while the outline was being painted: the try was
        # not kept, and there would be nothing to go on with after the answer.
        return yield unless find(source_url, key, step, 'first')

        row ||= create(source_url, key, step, stage, truebuild_factory_run_id: run.id)
        # Another run left it unanswered: it is this one's now.
        if row.status == 'traced' || row.truebuild_factory_run_id != run.id
          row.update!(status: 'waiting', truebuild_factory_run_id: run.id, asked_at: Time.current, question: question,
                      sheet_url: store_sheet(source_url, key, sheet))
        end
        raise Waiting, row
      end

      # The outline is settled: its tries are in the mask's own record.
      def settled!(source_url, key)
        TruebuildOutlineCheck.where(source_url: source_url, surface: key).delete_all
      end

      # The drawing waits, unpaid, until a verdict on this photo lets it go on.
      def hold!(render, waiting)
        render.update!(status: 'queued', error: nil,
                       usage: render.usage.except('batch_claim', 'job_id')
                                    .merge('waiting_outline' => { 'check' => waiting.row.id, 'surface' => waiting.row.surface,
                                                                  'at' => Time.current.iso8601 }))
        # Answered while this was being written: nothing would come to free it.
        release!(waiting.row) unless TruebuildOutlineCheck.exists?(id: waiting.row.id, status: 'waiting')
        nil
      end

      def waiting(run)
        TruebuildOutlineCheck.where(truebuild_factory_run_id: run.id, status: 'waiting')
      end

      def held(run)
        run.renders.where(status: 'queued').where("usage ? 'waiting_outline'")
      end

      # Drawings held by this outline, back in line: a batch run's go in its
      # next batch, a run drawing right away gets a job for each.
      def release!(row)
        run = row.factory_run
        held(run).where("usage->'waiting_outline'->>'check' = ?", row.id.to_s).find_each do |r|
          freed = TruebuildRender.where(id: r.id, status: 'queued').where("usage ? 'waiting_outline'")
                                 .update_all([ "usage = usage - 'waiting_outline', updated_at = ?", Time.current ])
          TruebuildRenderJob.perform_later(r.id) if freed == 1 && run.status == 'running' && !run.batch?
        end
      end

      # What a session needs to judge each one.
      def pending(run, limit: 200)
        waiting(run).order(:asked_at, :id).limit(limit).map do |c|
          { id: "o#{c.id}", run_id: run.id, surface: c.surface, photo_url: c.source_url, sheet_url: c.sheet_url, question: c.question,
            holds: held(run).where("usage->'waiting_outline'->>'check' = ?", c.id.to_s).count }
        end
      end

      FIELDS = %w[present fit note spills_onto spill_size misses miss_size walls].freeze

      # { 'o12' => { present, fit, spills_onto, ... } }, beside the drawings'
      # verdicts. => a tally, as SessionChecks.apply_all!'s.
      def apply_all!(run_id, verdicts)
        verdicts.each_with_object(Hash.new(0)) do |(id, verdict), tally|
          tally[apply!(run_id, id.to_s.delete_prefix('o'), verdict)] += 1
        end
      end

      def apply!(run_id, id, verdict)
        answer = verdict.to_h.stringify_keys.slice(*FIELDS)
        return 'outline_incomplete' unless complete?(answer)

        row = TruebuildOutlineCheck.find_by(id: id) or return 'outline_missing'
        return 'other_run' if row.truebuild_factory_run_id != run_id.to_i

        # One verdict wins: the session's or the takeover's, never both.
        taken = TruebuildOutlineCheck.where(id: row.id, status: 'waiting')
                                     .update_all(status: 'answered', verdict: answer, updated_at: Time.current)
        return 'outline_already_judged' unless taken == 1

        release!(row)
        'outline_judged'
      end

      # An answer that leaves out where the outline spills or what it misses
      # would pass by silence (Surfaces.strict_fit reads blank as none).
      def complete?(answer)
        return false unless [ true, false ].include?(answer['present'])
        return true unless answer['present']

        sizes = %w[none slight clear]
        answer['fit'].to_i.between?(1, 5) && Surfaces::SPILL_TARGETS.include?(answer['spills_onto']) &&
          sizes.include?(answer['spill_size']) && answer['misses'].present? && sizes.include?(answer['miss_size'])
      end

      # Nobody answered within TAKEOVER, or the session left: the API is asked
      # when the drawing is prepared again. => how many.
      def fallback!(run)
        rows = waiting(run)
        rows = rows.where(asked_at: ...TAKEOVER.ago) if run.status == 'running' && ask?(run)
        rows.to_a.count do |row|
          next false unless TruebuildOutlineCheck.where(id: row.id, status: 'waiting').update_all(status: 'api', updated_at: Time.current) == 1

          release!(row)
          true
        end.tap { free_strays!(run) }
      end

      # Held by an outline no longer waiting (settled by another drawing).
      def free_strays!(run)
        ids = waiting(run).pluck(:id).map(&:to_s)
        held(run).find_each do |r|
          id = r.usage.dig('waiting_outline', 'check')
          release!(TruebuildOutlineCheck.new(id: id, truebuild_factory_run_id: run.id)) unless ids.include?(id.to_s)
        end
      end

      def find(source_url, key, step, stage)
        TruebuildOutlineCheck.find_by(source_url: source_url, surface: key, step: step, stage: stage)
      end

      # Two drawings tracing one surface at once: the first kept is the one.
      def create(source_url, key, step, stage, attrs)
        TruebuildOutlineCheck.create!(attrs.merge(source_url: source_url, surface: key, step: step, stage: stage))
      rescue ActiveRecord::RecordNotUnique
        find(source_url, key, step, stage)
      end

      def kept(row)
        return { attempt: row.attempt, cost_usd: row.cost_usd.to_f } if row.mask_url.blank?

        mask = Vips::Image.new_from_buffer(Trueview.fetch_source(row.mask_url)[:bytes], '')
        { mask: mask.bands > 1 ? mask.extract_band(0) : mask, model: row.model, cost_usd: row.cost_usd.to_f }
      end

      def store_mask(source_url, key, mask)
        Trueview.store_bytes(mask.pngsave_buffer(compression: 9), 'image/png', path(source_url, key, 'png'))
      end

      def store_sheet(source_url, key, sheet)
        Trueview.store_bytes(sheet.thumbnail_image(1400).jpegsave_buffer(Q: 85), 'image/jpeg', path(source_url, key, 'jpg'))
      end

      def path(source_url, key, ext)
        Surfaces.mask_key(source_url, key).sub(/\.png\z/, "-try-#{SecureRandom.hex(4)}.#{ext}")
      end
    end
  end
end

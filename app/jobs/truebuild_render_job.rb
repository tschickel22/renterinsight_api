class TruebuildRenderJob < ApplicationJob
  queue_as :default

  # How many drawings are under way at once. Most of a drawing is waiting on
  # Gemini and Claude; the part that holds full-size photos in libvips is
  # bounded on its own (Truebuild::Trueview::ImageWork, which keeps the old
  # memory limits: one inside the web server on staging, where three took it
  # past 2 GB on 2026-11-11, and TRUEVIEW_DRAW_CONCURRENCY on production).
  # Under way at once, they wait together: at one at a time the 242 drawings
  # of Clayton's Epic took about four hours (2026-12-17). Each waiting
  # drawing holds its photo and the model's answer as bytes, a few MB.
  # Four at once (2026-12-17 23:08) had Render kill the whole jobs container
  # three times in 20 minutes: one drawing alone swings it between about 700
  # and 1,950 MB, and four together left no room. So two.
  # TRUEVIEW_DRAW_IN_FLIGHT overrides.
  DRAW_CONCURRENCY = Integer(ENV.fetch('TRUEVIEW_DRAW_IN_FLIGHT') { ENV['SOLID_QUEUE_IN_PUMA'].present? ? 1 : 2 })

  # Others wait their turn (blocked, not dropped). The semaphore lapses after
  # duration in case a worker dies holding it; a drawing takes about a minute.
  # TruebuildBatchDrawingJob (a batch run's drawings, cut and checked when
  # Gemini returns them) shares this group and key, so the two together never
  # pass DRAW_CONCURRENCY. It had no limit until Live Oak run 21 (2026-12-02)
  # took the worker to 88% and restarted it twice, three at a time.
  DRAW_GROUP = 'truebuild-drawing'
  DRAW_KEY = 'truebuild-render'
  limits_concurrency to: DRAW_CONCURRENCY, key: DRAW_KEY, group: DRAW_GROUP, duration: 15.minutes

  # The worker process keeps the memory a drawing used; restart it cleanly
  # before it runs out (Ops::WorkerRecycle).
  around_perform do |_job, block|
    block.call
  ensure
    Ops::WorkerRecycle.check!
  end

  # A row younger than this may not have its job enqueued yet.
  GRACE = 2.minutes

  def perform(render_id)
    render = TruebuildRender.find_by(id: render_id)
    return unless render
    # A job the queue re-runs after its worker died finds its own row still
    # "running"; it carries on. Any other job for a running row is a duplicate.
    return unless render.status == 'queued' || (render.status == 'running' && render.usage['job_id'] == job_id)

    return if Truebuild::Trueview::FactoryRun.over_budget!(render)

    render.update_columns(usage: render.usage.merge('job_id' => job_id))
    Truebuild::Trueview::ImageWork.hold { Truebuild::Trueview.perform!(render) }
    run_finished(render)
  end

  # The last drawing of a factory run starts its repair round.
  def run_finished(render)
    run = TruebuildFactoryRun.find_by(id: render.reload.usage['factory_run_id']) or return
    Truebuild::Trueview::FactoryRun.drawing_finished!(run)
  rescue StandardError => e
    Rails.logger.warn("TruebuildRenderJob run_finished #{render.id}: #{e.message}")
  end

  # Queued or running rows that no job will ever finish (a deploy restarted
  # the worker, or the enqueue was lost). Under Solid Queue that is any row
  # without an unfinished job; elsewhere it falls back to age.
  def self.orphaned(scope, stale_after:)
    # A batch run's drawings have no job: Batch submits and collects them.
    # A drawing waiting on a Claude Code session's verdict (SessionChecks)
    # has no job either, by design: drawn again it would be paid twice.
    rows = scope.where(status: %w[queued running]).where(updated_at: ...GRACE.ago).where("usage->>'batch' IS NULL")
                .where.not("usage ? 'awaiting_check'").where.not("usage ? 'waiting_outline'").to_a
    live = live_render_ids
    return rows.select { |r| r.updated_at < stale_after.ago } if live.nil?

    # A drawing under way is never taken for lost on the queue's word alone:
    # requeuing it starts a second, paid drawing of the same layer.
    rows.reject { |r| live.include?(r.id) || (r.status == 'running' && r.updated_at > stale_after.ago) }
  end

  def self.requeue(row, queue: :default)
    row.update!(status: 'queued', usage: row.usage.except('job_id'))
    set(queue: queue).perform_later(row.id)
  end

  def self.live_render_ids
    return nil unless ActiveJob::Base.queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)

    # The queue hands arguments back already decoded (serialize coder: JSON).
    # Parsed again they always failed, so no drawing had a live job and every
    # one waiting over two minutes was queued again, on every page refresh.
    # A failed job is never finished either, and a worker that dies mid
    # drawing leaves exactly that (ProcessPrunedError): counted as live, its
    # row stayed "running" for good and Live Oak run 20 never ended
    # (2026-12-02). Failed jobs are not live; their rows are requeued.
    SolidQueue::Job.where(class_name: name, finished_at: nil).where.not(id: SolidQueue::FailedExecution.select(:job_id))
                   .pluck(:arguments).filter_map do |args|
      args = JSON.parse(args) if args.is_a?(String)
      args.is_a?(Hash) ? Array(args['arguments']).first.to_i : nil
    rescue JSON::ParserError
      nil
    end.to_set
  rescue StandardError => e
    Rails.logger.warn("TruebuildRenderJob.live_render_ids: #{e.message}")
    nil
  end
end

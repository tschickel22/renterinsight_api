# frozen_string_literal: true

# Cuts and checks one drawing a Gemini batch returned (Truebuild::Trueview::Batch.check!).
class TruebuildBatchDrawingJob < ApplicationJob
  queue_as :low

  # Cutting holds full-size photos in libvips like a drawing made right away,
  # so these count against the same limit (TruebuildRenderJob::DRAW_GROUP).
  limits_concurrency to: TruebuildRenderJob::DRAW_CONCURRENCY, key: TruebuildRenderJob::DRAW_KEY,
                     group: TruebuildRenderJob::DRAW_GROUP, duration: 15.minutes

  # The worker process keeps the memory a drawing used; restart it cleanly
  # before it runs out (Ops::WorkerRecycle).
  around_perform do |_job, block|
    block.call
  ensure
    Ops::WorkerRecycle.check!
  end

  def perform(render_id)
    render = TruebuildRender.find_by(id: render_id)
    return unless render&.status == 'running' && render.usage['batch_drawn']

    Truebuild::Trueview::ImageWork.hold { Truebuild::Trueview::Batch.check!(render) }
  rescue Truebuild::Trueview::Credits::Out, Catalog::PriceBooks::ClaudeClient::OutOfCredits
    # Left waiting: Batch.recover! checks it again once credits are back.
    nil
  rescue StandardError => e
    render&.update!(status: 'failed', error: e.message.to_s.first(1000))
  ensure
    run = render && TruebuildFactoryRun.find_by(id: render.reload.usage['factory_run_id'])
    Truebuild::Trueview::FactoryRun.drawing_finished!(run) if run
  end
end

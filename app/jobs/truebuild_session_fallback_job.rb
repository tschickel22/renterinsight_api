# frozen_string_literal: true

# A drawing that waited past SessionChecks::UNATTENDED for a Claude Code
# session's verdict, checked by the API instead so its run finishes.
class TruebuildSessionFallbackJob < ApplicationJob
  queue_as :default

  # Judging composites full-size images: it counts with the drawings.
  limits_concurrency to: TruebuildRenderJob::DRAW_CONCURRENCY, key: TruebuildRenderJob::DRAW_KEY,
                     group: TruebuildRenderJob::DRAW_GROUP, duration: 15.minutes

  def perform(render_id)
    render = TruebuildRender.find_by(id: render_id) or return
    Truebuild::Trueview::ImageWork.hold { Truebuild::Trueview::SessionChecks.api_verdict!(render) }
  rescue Truebuild::Trueview::Credits::Out, Catalog::PriceBooks::ClaudeClient::OutOfCredits
    nil # left waiting: a session or the next fallback gives it
  end
end

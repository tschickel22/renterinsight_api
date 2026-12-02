# frozen_string_literal: true

require 'rails_helper'

RSpec.describe TruebuildBatchDrawingJob do
  # Three batch drawings cut at once ran the production worker out of memory
  # (Live Oak run 21, 2026-12-02). They share the drawing limit.
  it 'counts against the same limit as drawings made right away' do
    batch = described_class.new(1)
    now = TruebuildRenderJob.new(2)

    expect(batch.concurrency_key).to eq(now.concurrency_key)
    expect(batch.concurrency_limit).to eq(TruebuildRenderJob::DRAW_CONCURRENCY)
  end
end

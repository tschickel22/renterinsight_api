# frozen_string_literal: true

require 'rails_helper'

# Clayton's Epic (2026-12-17): 242 drawings at one at a time took about four
# hours, and Tom asked for Claude Code to do as much of the checking as it
# can on every run, drawn right away or in batches.
RSpec.describe 'TrueView session checks on a run drawn right away' do
  include ActiveJob::TestHelper

  let(:checks) { Truebuild::Trueview::SessionChecks }
  let(:mfr) { Manufacturer.create!(name: "Clayton #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:run) do
    TruebuildFactoryRun.create!(manufacturer_id: mfr.id, budget_usd: 5, variant_ids: [], status: 'running', mode: 'now',
                                progress: { 'checks' => 'session' })
  end
  let(:layer) { { bytes: 'png', mime: 'image/png', coverage: 0.3 } }

  before { allow(Truebuild::Trueview).to receive(:store) { |_, _, _, suffix:| "https://b/#{suffix}.png" } }

  def row(usage = {})
    TruebuildRender.create!(source_url: 'https://p/kitchen.jpg', room: 'kitchen', purpose: 'layer', status: 'running',
                            selection: [{ 'surface' => 'Kitchen Accent Wall', 'value' => 'Charwood' }], selection_key: "k#{SecureRandom.hex(2)}",
                            model_key: 'nb2-lite', provider: 'gemini', model: 'lite', prompt: 'p',
                            usage: { 'factory_run_id' => run.id }.merge(usage))
  end

  it "Clayton's Epic: a drawing that fails the session's check is drawn again as its own job, with the note" do
    r = row.tap { |x| checks.await!(x, kind: 'drawing', layer: layer, image: { bytes: 'i', mime: 'image/png' }) }
    expect { checks.apply!(r, 'score' => 2, 'note' => 'Left the top corners black.') }
      .to have_enqueued_job(TruebuildRenderJob).with(r.id)
    expect(r.reload).to have_attributes(status: 'queued')
    expect(r.usage['notes']).to eq(['Left the top corners black.'])
  end

  it "Clayton's Epic: drawn right away, a drawing is drawn once and left for the session, not checked through the API" do
    r = row
    r.update_columns(status: 'queued')
    ctx = { spec: {}, source: { bytes: 's', mime: 'image/jpeg' }, mask: nil, samples: [], prompt: 'p', check_with: {} }
    allow(Truebuild::Trueview).to receive(:prepare).and_return(ctx)
    allow(Truebuild::Trueview::Tint).to receive(:color_for).and_return(nil)
    allow(Truebuild::Trueview::Recolor).to receive(:swatch_for).and_return(nil)
    allow(Truebuild::Trueview).to receive(:source_aspect).and_return(1.5)
    allow(Truebuild::Trueview).to receive(:draw).and_return([{ bytes: 'd', mime: 'image/png', model: 'lite', usage: {} }, 0.04])
    allow(Truebuild::Trueview::Layer).to receive(:build).and_return(layer)
    expect(Truebuild::Trueview::LayerCheck).not_to receive(:judge)
    Truebuild::Trueview.perform!(r)
    expect(r.reload).to have_attributes(status: 'running', cost_usd: 0.04)
    expect(r.usage.dig('awaiting_check', 'kind')).to eq('drawing')
    expect(checks.pending(run).map { |x| x[:id] }).to eq([r.id])
  end

  it "Clayton's Epic run 71: a recut waits for the session instead of the API, and a failed one is hidden, not drawn again" do
    r = row('recut_from' => 1)
    r.update_columns(status: 'queued', image_url: 'https://b/old.png')
    allow(Truebuild::Trueview).to receive(:fetch_source).and_return({ bytes: 'd', mime: 'image/png' })
    allow(Truebuild::Trueview).to receive(:reframed_by).and_return(0)
    allow(Truebuild::Trueview).to receive(:source_aspect).and_return(1.5)
    allow(Truebuild::Trueview::Layer).to receive(:build).and_return(layer)
    expect(Truebuild::Trueview::LayerCheck).not_to receive(:judge)
    Truebuild::Trueview.recut!(r, { bytes: 's', mime: 'image/jpeg' })
    expect(r.reload.usage.dig('awaiting_check', 'kind')).to eq('recut')

    expect { checks.apply!(r, 'score' => 2, 'note' => 'Painted the mirror frame.') }.not_to have_enqueued_job(TruebuildRenderJob)
    expect(r.reload).to have_attributes(status: 'rejected', error: 'Hidden: Painted the mirror frame.')
    expect(r.usage['check']).to include('by' => 'session', 'score' => 2)
  end

  it "a recut of a finished run's drawing is still checked by the API: nothing would hand it over if no session came" do
    run.update!(status: 'finished')
    expect(checks.recut?(row('recut_from' => 1))).to be(false)
  end

  it 'a drawing waiting on a verdict is not taken for lost and drawn again (paid twice)' do
    r = row.tap { |x| checks.await!(x, kind: 'drawing', layer: layer, image: { bytes: 'i', mime: 'image/png' }) }
    r.update_columns(updated_at: 2.hours.ago)
    expect(TruebuildRenderJob.orphaned(run.renders, stale_after: 1.minute)).not_to include(r)
  end

  it 'a verdict nobody gives within 20 minutes goes to the API, once' do
    r = row.tap { |x| checks.await!(x, kind: 'drawing', layer: layer, image: { bytes: 'i', mime: 'image/png' }) }
    expect(checks.fallback!(run)).to eq(0)
    r.update_columns(updated_at: 21.minutes.ago)
    expect { checks.fallback!(run) }.to have_enqueued_job(TruebuildSessionFallbackJob).with(r.id)
    expect(checks.fallback!(run)).to eq(0)
  end

  it "the API's fallback verdict is applied as the session's would be, and says so" do
    r = row.tap { |x| checks.await!(x, kind: 'drawing', layer: layer, image: { bytes: 'i', mime: 'image/png' }) }
    allow(Truebuild::Trueview).to receive(:fetch_source).and_return({ bytes: 'b', mime: 'image/jpeg' })
    allow(Truebuild::Trueview::Batch).to receive(:check_with).and_return({})
    allow(Truebuild::Trueview::LayerCheck).to receive(:judge).and_return({ 'score' => 5, 'ok' => true, 'note' => 'Good.', 'cost_usd' => 0.03 })
    checks.api_verdict!(r)
    expect(r.reload).to have_attributes(status: 'done')
    expect(r.usage['check']).to include('by' => 'api', 'score' => 5)
  end

  it 'runs take session checks by default and no longer have to draw in batches for them' do
    allow(TruebuildFactoryRunJob).to receive(:perform_later)
    allow(Truebuild::Trueview::FactoryRun).to receive(:estimate).and_return({ totals: {} })
    now = Truebuild::Trueview::FactoryRun.start!([], budget_usd: 1, scope: { manufacturer_id: mfr.id })
    expect(now).to have_attributes(mode: 'now')
    expect(now.progress['checks']).to eq('session')
    api = Truebuild::Trueview::FactoryRun.start!([], budget_usd: 1, scope: { manufacturer_id: mfr.id }, checks: 'api')
    expect(api.progress['checks']).to be_nil
  end
end

RSpec.describe Truebuild::Trueview::ImageWork do
  it "Clayton's Epic: a drawing waiting on a model gives its image slot to another" do
    stub_const('Truebuild::Trueview::ImageWork::SLOTS', Concurrent::Semaphore.new(1))
    inside = Queue.new
    go_on = Queue.new
    waiter = Thread.new { described_class.hold { described_class.waiting { inside << :waiting; go_on.pop } } }
    inside.pop
    cut = Thread.new { described_class.hold { :cut } }
    expect(cut.join(2)&.value).to eq(:cut) # got the slot while the other waited
    go_on << :done
    waiter.join(2)
    expect(described_class::SLOTS.available_permits).to eq(1)
  end

  it 'outside a drawing, waiting only runs the call' do
    expect(described_class.waiting { 42 }).to eq(42)
    expect(described_class.held?).to be(false)
  end
end

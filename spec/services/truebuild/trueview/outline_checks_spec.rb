# frozen_string_literal: true

require 'rails_helper'

# E80 phase 2 (Tom, 2026-12-18): outline checks in the terminal when a session is there.
RSpec.describe Truebuild::Trueview::OutlineChecks do
  let(:surfaces) { Truebuild::Trueview::Surfaces }
  let(:photo) { 'https://p/kitchen.jpg' }
  let(:mfr) { Manufacturer.create!(name: "Cavco #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:run) { make_run }
  let(:bytes) { Vips::Image.black(200, 100).new_from_image([150, 150, 150]).cast(:uchar).copy(interpretation: :srgb).jpegsave_buffer }
  let(:stored) { {} }
  # The larger model's painting: the top half in magenta.
  let(:painted) do
    Vips::Image.black(200, 100).new_from_image([150, 150, 150]).cast(:uchar)
               .draw_rect([255, 0, 255], 0, 0, 200, 50, fill: true).copy(interpretation: :srgb).pngsave_buffer
  end
  let(:pass) do
    { 'present' => true, 'fit' => 5, 'spills_onto' => 'none', 'spill_size' => 'none', 'misses' => 'none', 'miss_size' => 'none', 'note' => 'Right.' }
  end

  def make_run(mode: 'batch', checks: 'session')
    TruebuildFactoryRun.create!(manufacturer_id: mfr.id, budget_usd: 5, variant_ids: [], status: 'running', mode: mode, progress: { 'checks' => checks })
  end

  def row(for_run = run, surface: 'Countertops', usage: {})
    TruebuildRender.create!(source_url: photo, room: 'kitchen', purpose: 'layer', status: 'running', selection: [{ 'surface' => surface, 'value' => 'Lisola' }],
                            selection_key: "k#{SecureRandom.hex(2)}", model_key: 'nb2-lite', provider: 'gemini', model: 'lite', prompt: 'p',
                            usage: { 'factory_run_id' => for_run.id, 'batch' => (true if for_run.batch?), 'batch_claim' => 'c' }.compact.merge(usage))
  end

  before do
    Setting.set('platform', nil, described_class::MODE, 'session')
    allow(Truebuild::Trueview).to receive(:store_bytes) { |b, _, key| "https://b/#{key}".tap { |url| stored[url] = b } }
    allow(Truebuild::Trueview).to receive(:fetch_source) { |url| { bytes: stored.fetch(url, bytes), mime: 'image/jpeg' } }
    allow(Truebuild::Trueview::Segment).to receive(:enabled?).and_return(false)
    allow(Truebuild::Trueview).to receive_messages(reframed_by: 0.0, cost: 0.1)
    allow(Truebuild::Trueview::Screening).to receive(:skip_reason)
    allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit).and_return({ bytes: painted, mime: 'image/png', model: 'painter', usage: {} })
    allow(Catalog::PriceBooks::ClaudeClient).to receive(:call).and_raise('the API was asked')
  end

  def api_passes!
    allow(Catalog::PriceBooks::ClaudeClient).to receive(:call).and_return(input: pass, input_tokens: 1, output_tokens: 1)
  end

  it 'a watched run: the outline waits, its drawings go back in line unpaid, and the verdict lets them on without painting again' do
    described_class.attend!(run)
    first = row
    second = row
    expect(Truebuild::Trueview.prepare(first)).to be_nil
    expect(Truebuild::Trueview.prepare(second)).to be_nil
    expect(first.reload).to have_attributes(status: 'queued')
    expect(first.usage).not_to have_key('batch_claim')
    expect(Truebuild::Trueview::Batch.waiting(run)).to be_empty
    expect(TruebuildSurfaceMask.count).to eq(0)

    item = described_class.pending(run).sole
    expect(item).to include(surface: 'countertop', photo_url: photo, holds: 2)
    expect(item[:question]).to include('part of the countertop in this photo', 'It should be countertop', 'spill_size (none, slight, clear)')
    expect(Truebuild::Trueview::FactoryRun.progress(run)).to include(phase: 'waiting_on_claude_code', awaiting_outlines: 1, held_by_outlines: 2)
    expect(run.spent_usd).to eq(0.1) # painted, and counted before it is on a mask

    tally = Truebuild::Trueview::SessionChecks.apply_all!('run' => run.id, item[:id] => pass)
    expect(tally).to eq('outline_judged' => 1)
    expect(Truebuild::Trueview::Batch.waiting(run)).to contain_exactly(first, second)

    expect(Truebuild::Trueview.prepare(first.reload)[:mask]).to have_attributes(surface: 'countertop', coverage: be_within(0.02).of(0.5))
    expect(Truebuild::Trueview::Providers::Gemini).to have_received(:edit).once
    expect(TruebuildSurfaceMask.sole.usage['attempts'].last).to include('fit' => 5, 'checked_by' => 'session')
    expect(TruebuildOutlineCheck.count).to eq(0)
    expect(run.spent_usd).to eq(0.1)
  end

  it "holds a session's answer to the API's rules: a clear spill onto a neighbor is turned down" do
    described_class.attend!(run)
    r = row
    Truebuild::Trueview.prepare(r)
    id = described_class.pending(run).sole[:id]
    described_class.apply_all!(run.id, id => pass.merge('fit' => 4, 'spills_onto' => 'accent wall', 'spill_size' => 'clear', 'note' => 'Runs up the wall.'))
    Truebuild::Trueview.prepare(r.reload)
    expect(surfaces.rejected?(TruebuildSurfaceMask.sole)).to be(true)
    expect(r.reload).to have_attributes(status: 'failed', error: include('outline waiting for review', 'Runs up the wall.'))
  end

  it 'takes "not in this photo" from the session' do
    described_class.attend!(run)
    r = row
    Truebuild::Trueview.prepare(r)
    described_class.apply_all!(run.id, described_class.pending(run).sole[:id] => { 'present' => false, 'note' => 'No counter.' })
    Truebuild::Trueview.prepare(r.reload)
    expect(r.reload).to have_attributes(status: 'skipped', error: 'Not in this photo')
  end

  it 'asks the API at once when nobody is watching, when the run checks by API, when switched off, and for a buyer' do
    api_passes!
    unwatched = row
    expect(Truebuild::Trueview.prepare(unwatched)[:mask]).to be_present
    TruebuildSurfaceMask.delete_all
    by_api = make_run(checks: 'api')
    described_class.attend!(by_api)
    expect(Truebuild::Trueview.prepare(row(by_api))[:mask]).to be_present
    TruebuildSurfaceMask.delete_all
    described_class.attend!(run)
    expect(surfaces.mask_for(photo, bytes, 'Countertops')).to be_present
    TruebuildSurfaceMask.delete_all
    Setting.find_by(key: described_class::MODE).destroy! # the API, until it is switched on
    expect(Truebuild::Trueview.prepare(row)[:mask]).to be_present
    expect(TruebuildOutlineCheck.count).to eq(0)
  end

  it 'hands an outline nobody answered to the API after ten minutes, on the try already painted' do
    described_class.attend!(run, minutes: 60)
    r = row
    Truebuild::Trueview.prepare(r)
    expect(described_class.fallback!(run)).to eq(0)
    TruebuildOutlineCheck.update_all(asked_at: 11.minutes.ago)
    expect(described_class.fallback!(run)).to eq(1)
    expect(described_class.apply!(run.id, TruebuildOutlineCheck.sole.id, pass)).to eq('outline_already_judged')
    api_passes!
    expect(Truebuild::Trueview.prepare(r.reload)[:mask]).to be_present
    expect(Truebuild::Trueview::Providers::Gemini).to have_received(:edit).once
  end

  it 'hands them over at once when the session has left' do
    described_class.attend!(run)
    r = row
    Truebuild::Trueview.prepare(r)
    travel_to(described_class::ATTENDED_FOR.from_now + 1.minute) { expect(described_class.fallback!(run)).to eq(1) }
    expect(r.reload.usage).not_to have_key('waiting_outline')
  end

  it 'gives a run that draws right away a job for each drawing let on, and never takes a held one for lost' do
    now = make_run(mode: 'now')
    described_class.attend!(now)
    r = row(now)
    Truebuild::Trueview.prepare(r)
    r.update_columns(updated_at: 2.hours.ago)
    expect(TruebuildRenderJob.orphaned(now.renders, stale_after: 15.minutes)).to be_empty
    expect { described_class.apply_all!(now.id, described_class.pending(now).sole[:id] => pass) }.to have_enqueued_job(TruebuildRenderJob).with(r.id)
  end

  it "leaves another run's outline alone, and refuses an answer that leaves out the spill or the miss" do
    described_class.attend!(run)
    Truebuild::Trueview.prepare(row)
    id = described_class.pending(run).sole[:id]
    expect(described_class.apply_all!(run.id + 1, id => pass)).to eq('other_run' => 1)
    expect(described_class.apply_all!(run.id, id => { 'present' => true, 'fit' => 5 })).to eq('outline_incomplete' => 1)
    expect(described_class.waiting(run).count).to eq(1)
  end

  it 'asks the API about a try that was not kept, the session having come just after it was painted' do
    described_class.attend!(run)
    verdict = described_class.for_render(row) do
      described_class.check(photo, 'countertop', 1, 'first', question: 'q', sheet: nil, judged: nil) { pass }
    end
    expect(verdict).to eq(pass)
    expect(TruebuildOutlineCheck.count).to eq(0)
  end

  it 'tries a turned down outline again in one go, its count kept' do
    api_passes!
    described_class.attend!(run)
    old = TruebuildSurfaceMask.create!(source_url: photo, surface: 'countertop', version: surfaces::VERSION, mask_url: 'https://b/old.png',
                                       coverage: 0, error: 'Wrong.', usage: { 'tries' => 1 })
    allow(surfaces).to receive_messages(retry_due?: true, rejected?: true, claim: true)
    surfaces_mask = described_class.for_render(row) { surfaces.mask_for(photo, bytes, 'Countertops') }
    expect(surfaces_mask.usage).to include('tries' => 2)
    expect(TruebuildSurfaceMask.exists?(old.id)).to be(false)
  end

  it 'asks about the try that was kept when two drawings traced the surface at once' do
    described_class.attend!(run)
    other = Vips::Image.black(200, 100).draw_rect(255, 0, 0, 20, 20, fill: true)
    made = described_class.for_render(row) do
      described_class.trace(photo, 'countertop', 1) do
        described_class.create(photo, 'countertop', 1, 'first', truebuild_factory_run_id: run.id, model: 'first',
                                                                mask_url: described_class.store_mask(photo, 'countertop', other))
        { mask: Vips::Image.black(200, 100) + 255, model: 'second', cost_usd: 0.1 }
      end
    end
    expect(made[:model]).to eq('first')
    expect(made[:mask].avg).to eq(other.avg)
  end

  it 'takes over an outline an ended run left unanswered, without painting it again' do
    described_class.attend!(run)
    Truebuild::Trueview.prepare(row)
    run.update!(status: 'stopped')
    later = make_run
    described_class.attend!(later)
    Truebuild::Trueview.prepare(row(later))
    expect(described_class.pending(later).size).to eq(1)
    expect(Truebuild::Trueview::Providers::Gemini).to have_received(:edit).once
  end
end

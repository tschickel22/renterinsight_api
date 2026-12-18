# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::SessionChecks do
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:run) do
    TruebuildFactoryRun.create!(manufacturer_id: mfr.id, budget_usd: 5, variant_ids: [], status: 'running', mode: 'batch',
                                progress: { 'checks' => 'session' })
  end
  let(:layer) { { bytes: 'png', mime: 'image/png', coverage: 0.3 } }

  before { allow(Truebuild::Trueview).to receive(:store) { |_, _, _, suffix:| "https://b/#{suffix}.png" } }

  def row(value = 'Clay', usage = {})
    TruebuildRender.create!(source_url: 'https://p/kitchen.jpg', room: 'kitchen', purpose: 'layer', status: 'running',
                            selection: [{ 'surface' => 'Siding', 'value' => value }], selection_key: "k#{SecureRandom.hex(2)}",
                            model_key: 'nb2-lite', provider: 'gemini', model: 'lite', prompt: 'p',
                            usage: { 'factory_run_id' => run.id, 'batch' => true, 'batch_drawn' => 'https://b/d.png' }.merge(usage))
  end

  it 'holds a drawing for the session instead of the API, and lists it with the rubric the API is given' do
    expect(Truebuild::Trueview::LayerCheck).not_to receive(:judge)
    r = row
    described_class.await!(r, kind: 'batch', layer: layer)
    expect(r.reload).to have_attributes(status: 'running', layer_url: 'https://b/batch-layer.png')
    expect(r.usage).not_to have_key('batch_drawn')
    item = described_class.pending(run).first
    expect(item).to include(id: r.id, kind: 'batch', surface: 'Siding', value: 'Clay', layer_url: 'https://b/batch-layer.png')
    expect(item[:rubric]).to include('Is all of the visible Siding in the new finish', 'Passes at 4')
    expect(Truebuild::Trueview::FactoryRun.progress(run)).to include(phase: 'waiting_on_claude_code', awaiting_checks: 1, checks: 'session')
  end

  # Lewistown run 46 (2026-12-13): Grey shutters tinted on sage green siding
  # measured neutral grey, and every check called them brown.
  it 'Lewistown run 46: does not judge the hue of a tint, only of a drawing' do
    swatch = instance_double(CatalogSwatch, hex: '#515056')
    drawn = described_class.rubric('Shutters', 'Grey', swatch)
    tinted = described_class.rubric('Shutters', 'Grey', swatch, laid: true)
    expect(drawn).to include("must match the sample's color (#515056)")
    expect(tinted).not_to include('must match')
    expect(tinted).to include('Do not judge its hue')
  end

  # 16 tints turned down for a hue the pixels did not have (2026-12-18).
  it 'Cavco Phoenix run 79: says what color a tint measured, so greige beside pink light is not called green' do
    greige = Vips::Image.black(20, 10).new_from_image([ 173, 170, 160, 255 ]).cast(:uchar)
    part = greige.draw_rect([ 0, 0, 0, 0 ], 0, 0, 10, 10, fill: true).copy(interpretation: :srgb).pngsave_buffer
    swatch = CatalogSwatch.new(hex: '#bab6ab', image_url: 'https://b/s.jpg')
    allow(CatalogSwatch).to receive(:find_by).and_return(swatch)
    r = row('Reclaimed Wood')
    described_class.await!(r, kind: 'tint', layer: { bytes: part, mime: 'image/png', coverage: 0.5 })
    expect(described_class.pending(run).sole[:rubric]).to include('averages #adaaa0 and the sample is #bab6ab', 'Do not judge its hue')
    drawn = row('Reclaimed Wood').tap { |x| described_class.await!(x, kind: 'batch', layer: { bytes: part, mime: 'image/png', coverage: 0.5 }) }
    expect(described_class.pending(run).find { |i| i[:id] == drawn.id }[:rubric]).not_to include('averages')
  end

  it 'passes, draws again, or holds back as the API verdict would' do
    passed = row.tap { |r| described_class.await!(r, kind: 'batch', layer: layer) }
    again = row.tap { |r| described_class.await!(r, kind: 'batch', layer: layer) }
    held = row('Clay', 'tries' => 2).tap { |r| described_class.await!(r, kind: 'batch', layer: layer) }
    described_class.apply!(passed, 'score' => 5)
    described_class.apply!(again, 'score' => 2, 'note' => 'Wrong color.')
    described_class.apply!(held, 'score' => 2, 'note' => 'Wrong color.')
    expect(passed.reload).to have_attributes(status: 'done')
    expect(passed.usage['check']).to include('ok' => true, 'by' => 'session')
    expect(again.reload).to have_attributes(status: 'queued')
    expect(again.usage['notes']).to eq(['Wrong color.'])
    expect(held.reload).to have_attributes(status: 'rejected', error: 'Hidden: Wrong color.')
  end

  it 'draws a plain color whose tint failed, in the next batch' do
    r = row.tap { |x| described_class.await!(x, kind: 'tint', layer: layer, image: { bytes: 'i', mime: 'image/png' }, usage: { 'tint_hex' => '#aabbcc' }) }
    described_class.apply!(r, 'score' => 3, 'note' => 'Too blue.')
    expect(r.reload).to have_attributes(status: 'queued', image_url: nil)
    expect(r.usage).to include('tint_failed' => true, 'tint_note' => 'Too blue.')
  end

  # 2026-12-17: Cavco's session and Clayton Buckeye's read one shared list, and
  # Cavco's passed two Buckeye drawings that Buckeye's had failed.
  it "Cavco and Clayton Buckeye: a session judges only its own run's drawings, and none twice" do
    mine = row.tap { |r| described_class.await!(r, kind: 'batch', layer: layer) }
    other = row('Sage', 'factory_run_id' => run.id + 1).tap { |r| described_class.await!(r, kind: 'batch', layer: layer) }
    expect(described_class.pending(run).map { |i| i.values_at(:id, :run_id) }).to eq([[mine.id, run.id]])

    verdicts = { 'run' => run.id, mine.id.to_s => { 'score' => 5 }, other.id.to_s => { 'score' => 5 } }
    expect(described_class.apply_all!(verdicts)).to eq('done' => 1, 'other_run' => 1)
    expect(other.reload).to have_attributes(status: 'running')
    expect(described_class.apply_all!('run' => run.id, mine.id.to_s => { 'score' => 1 })).to eq('already_judged' => 1)
    expect(mine.reload).to have_attributes(status: 'done')
  end

  it 'takes no verdicts that do not say which run they are for' do
    expect { described_class.apply_all!('1' => { 'score' => 5 }) }.to raise_error(ArgumentError, /which run/)
  end
end

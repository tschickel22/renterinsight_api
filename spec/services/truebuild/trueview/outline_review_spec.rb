# frozen_string_literal: true

require 'rails_helper'

# The South Fork kitchen (2026-12-04): the check turned a good cabinet
# outline down, and its retries took the dining chairs and the two tone
# island. Outlined once, a turned down outline waits for a person.
RSpec.describe Truebuild::Trueview::OutlineReview do
  let(:photo_url) { 'https://x/south-fork-kit-01.jpg' }
  let(:photo) { (Vips::Image.black(100, 50, bands: 3) + 90).cast(:uchar) }
  # The outline the check turned down: the left half of the photo.
  let(:outline) { (Vips::Image.black(100, 50) + 0).draw_rect(255, 0, 0, 50, 50, fill: true).cast(:uchar) }
  let!(:mask) do
    TruebuildSurfaceMask.create!(source_url: photo_url, surface: 'cabinets', version: Truebuild::Trueview::Surfaces::VERSION, status: 'done',
                                 coverage: 0, mask_url: 'https://b/auto.png', error: 'It took the island, a different finish.',
                                 usage: { 'attempts' => [{ 'present' => true, 'fit' => 3 }] })
  end

  before do
    allow(Truebuild::Trueview).to receive(:fetch_source) do |url|
      { bytes: url == photo_url ? photo.jpegsave_buffer : outline.pngsave_buffer, mime: 'image/png' }
    end
    allow(Truebuild::Trueview).to receive(:store_bytes).and_return('https://b/hand.png')
  end

  def skipped(value, drawn: true)
    selection = [{ 'surface' => 'Cabinets', 'value' => value }]
    TruebuildRender.create!(room: 'kitchen', source_url: photo_url, purpose: 'layer', selection: selection,
                            selection_key: TruebuildRender.key_for(selection), model_key: 'nb2-lite', provider: 'gemini', model: 'm',
                            prompt: 'p', status: 'skipped', error: 'Not in this photo', image_url: (drawn ? "https://b/#{value}.png" : nil))
  end

  it 'lists the turned down outline with why, until it is reviewed' do
    expect(described_class.pending.map { |p| p.values_at(:id, :surface, :note) })
      .to eq([[mask.id, 'cabinets', 'It took the island, a different finish.']])
    described_class.apply!(mask, 'action' => 'none', 'by' => 'Tom')
    expect(described_class.pending).to be_empty
    expect(mask.reload.usage.dig('review', 'by')).to eq('Tom')
  end

  it 'cuts the boxes given away, keeps the rest, and cuts the drawings already made again for free' do
    drawn = skipped('Eastern White')
    never = skipped('Canyon Creek', drawn: false)
    expect { described_class.apply!(mask, 'action' => 'cut', 'cuts' => [[0, 0, 0.25, 1]]) }
      .to have_enqueued_job(TruebuildRenderJob).exactly(1).times
    expect(mask.reload).to have_attributes(mask_url: 'https://b/hand.png', error: nil)
    expect(mask.coverage.to_f).to be_within(0.01).of(0.25)
    expect(mask.usage).to include('hand_made', 'auto_mask_url' => 'https://b/auto.png')
    expect(Truebuild::Trueview::Surfaces.by_hand?(mask)).to be(true)
    expect(drawn.reload.status).to eq('queued')
    expect(never.reload.status).to eq('superseded') # never drawn: given back for a factory run to draw
  end

  # Clayton's Epic Voyage kitchen (2026-12-17): the outliner found only
  # patches of the cabinets three times, so they were outlined by hand.
  it "Clayton's Epic Voyage kitchen: cabinets the outliner never found are outlined by hand, the fridge left out" do
    drawn = skipped('Eastern White')
    result = described_class.apply!(mask, 'action' => 'draw', 'by' => 'session',
                                          'parts' => [[[0.5, 0], [1, 0], [1, 1], [0.5, 1]]],
                                          'holes' => [[[0.5, 0], [0.75, 0], [0.75, 1], [0.5, 1]]])
    expect(result).to start_with('outlined by hand (0.25)')
    expect(mask.reload).to have_attributes(mask_url: 'https://b/hand.png', error: nil)
    expect(mask.usage).to include('hand_made', 'hand_fixed', 'auto_mask_url' => 'https://b/auto.png')
    expect(mask.usage.dig('review', 'action')).to eq('draw')
    expect(Truebuild::Trueview::Surfaces.by_hand?(mask)).to be(true)
    expect(drawn.reload.status).to eq('queued')
  end

  it 'fills a slanted polygon by its edges, not its box, and refuses an empty hand outline' do
    image = described_class.fill_polygons(100, 50, [[[0, 0], [1, 0], [0, 1]]], 255)
    expect(image.avg / 255.0).to be_within(0.02).of(0.5)
    expect(image.getpoint(90, 45).first).to eq(0)
    expect(image.getpoint(5, 5).first).to eq(255)

    expect { described_class.apply!(mask, 'action' => 'draw', 'parts' => []) }.to raise_error(ArgumentError, /parts/)
    expect { described_class.apply!(mask, 'action' => 'draw', 'parts' => [[[0, 0], [1, 0], [1, 1]]], 'cuts' => [[0, 0, 1, 1]]) }
      .to raise_error(ArgumentError, /cover part/)
  end

  # Northern Mobile Homes (2026-12-16): 111 outlines accepted or redone in
  # review, and 713 drawings behind them stayed "Not in this photo", because
  # a factory run never offers a skipped drawing again.
  it "Northern's Gem kitchens: an accepted outline gives its never drawn drawings back to the factory run" do
    never = skipped('Canyon Creek', drawn: false)
    other = TruebuildRender.create!(room: 'kitchen', source_url: photo_url, purpose: 'layer', selection: [{ 'surface' => 'Countertop', 'value' => 'Sand' }],
                                    selection_key: 'countertop-sand', model_key: 'nb2-lite', provider: 'gemini', model: 'm',
                                    prompt: 'p', status: 'skipped', error: 'Not in this photo')
    expect(described_class.apply!(mask, 'action' => 'accept')).to include('1 waiting for a factory run')
    expect(never.reload.status).to eq('superseded')
    expect(other.reload.status).to eq('skipped') # another surface's outline is not this one
  end

  it 'gives the drawings back when a redo passes, and keeps them skipped when it is turned down' do
    never = skipped('Canyon Creek', drawn: false)
    passed = TruebuildSurfaceMask.new(source_url: photo_url, surface: 'cabinets', coverage: 0.4)
    allow(passed).to receive(:present?).and_return(true)
    allow(Truebuild::Trueview::Surfaces).to receive(:redo!).and_return(passed)
    expect(described_class.apply!(mask, 'action' => 'retry', 'note' => 'whole doors')).to include('passed; 1 drawings waiting')
    expect(never.reload.status).to eq('superseded')

    again = skipped('Eastern White', drawn: false)
    allow(passed).to receive(:present?).and_return(false)
    expect(described_class.apply!(mask, 'action' => 'retry', 'note' => 'whole doors')).to eq('outlined again: turned down')
    expect(again.reload.status).to eq('skipped')
  end

  it 'accepts an outline as it is' do
    described_class.apply!(mask, 'action' => 'accept')
    expect(mask.reload.coverage.to_f).to be_within(0.01).of(0.5)
    expect(mask.mask_url).to eq('https://b/auto.png')
    expect(mask.usage).to include('hand_accepted')
  end

  it 'refuses a verdict it does not know' do
    expect { described_class.apply!(mask, 'action' => 'maybe') }.to raise_error(ArgumentError)
  end
end

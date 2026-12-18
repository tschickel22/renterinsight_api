# frozen_string_literal: true

require 'rails_helper'

# Live Oak's Defender S-2503A bath on Coastal Breeze's site (2026-12-18): dark
# cabinets under a new counter showed a pale line of the old marble, because the
# cabinet drawings held the counter a few pixels lower than the photo does.
RSpec.describe Truebuild::Trueview::CounterLip do
  let(:tv) { Truebuild::Trueview }
  let(:photo) { 'https://x/defender-bath.jpg' }
  let(:files) { {} }
  let(:marble) { [235, 236, 240] }
  let(:greige) { [150, 148, 138] }
  let(:cherry) { [80, 45, 40] }
  let(:shadow) { [20, 12, 10] }

  # A wall, the counter down to row 199, then the cabinets.
  def bath(cabinets, lip: 0, of: marble)
    image = (Vips::Image.black(1000, 400, bands: 3) + [120, 130, 140]).cast(:uchar).copy(interpretation: :srgb)
    image = image.draw_rect(marble, 0, 150, 1000, 50, fill: true).draw_rect(cabinets, 0, 200, 1000, 200, fill: true)
    lip.positive? ? image.draw_rect(of, 0, 200, 1000, lip, fill: true) : image
  end

  def box(top, rows) = Vips::Image.black(1000, 400).draw_rect(255, 0, top, 1000, rows, fill: true).cast(:uchar)

  def mask!(surface, image)
    url = "https://b/#{surface}.png"
    files[url] = image.pngsave_buffer
    TruebuildSurfaceMask.create!(source_url: photo, surface: surface, version: tv::Surfaces::VERSION, status: 'done', mask_url: url,
                                 coverage: 0.3, usage: {})
  end

  def shown(cabinets, drawn, as_built: bath(greige))
    layer = Vips::Image.new_from_buffer(tv.cut(as_built.pngsave_buffer, drawn.pngsave_buffer, cabinets)[:bytes], '')
    (201..212).map { |y| layer.getpoint(500, y).first(3).map(&:round) }
  end

  before do
    allow(tv).to receive(:fetch_source) { |url| { bytes: files.fetch(url), mime: 'image/png' } }
    mask!('countertop', box(150, 50))
  end

  let(:cabinets) { mask!('cabinets', box(200, 200)) }

  it 'Defender S-2503A: covers 7 rows of old marble under the counter with the cabinets just below' do
    expect(shown(cabinets, bath(cherry, lip: 7))).to all(satisfy { |px| px.zip(cherry).all? { |a, b| (a - b).abs < 12 } })
  end

  it 'leaves the shadow a counter throws on its cabinets' do
    expect(shown(cabinets, bath(greige, lip: 7, of: shadow), as_built: bath(cherry)).first.sum).to be < 80
  end

  it 'leaves a counter outlined short of its front edge for the outline to be put right' do
    built = bath(greige, lip: 9)
    drawn = bath(cherry, lip: 9)
    expect(shown(cabinets, drawn, as_built: built).first.sum).to be > 650
    seen = described_class.look(drawn, built, box(150, 50), box(200, 200))
    expect(seen[:verdict]).to eq(:outline)
  end

  it 'gives back the same drawing when there is no lip, no counter outline, or another surface' do
    clean = bath(cherry).pngsave_buffer
    source = bath(greige).pngsave_buffer
    lip = bath(cherry, lip: 7).pngsave_buffer
    expect(described_class.cover(clean, source, cabinets)).to equal(clean)
    expect(described_class.cover(lip, source, mask!('flooring', box(200, 200)))).to equal(lip)
    TruebuildSurfaceMask.where(surface: 'countertop').delete_all
    expect(described_class.cover(lip, source, cabinets)).to equal(lip)
  end
end

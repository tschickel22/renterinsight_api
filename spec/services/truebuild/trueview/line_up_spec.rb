# frozen_string_literal: true

require 'rails_helper'

# Live Oak's Tremor bath, photo 12 (2026-12-18): the larger model's drawings lay
# 3 pixels low at the top of the photo and 9 at the bottom once fitted to it, so
# a dark counter stopped short and the old marble showed under its front edge.
RSpec.describe Truebuild::Trueview::LineUp do
  let(:marble) { [235, 236, 240] }
  let(:dark) { [60, 55, 52] }

  # A bath 1000 wide: wall seams, a mirror, the counter to row 399, cabinet doors, a floor of planks.
  def bath(counter)
    image = (Vips::Image.black(1000, 665, bands: 3) + [120, 140, 135]).cast(:uchar).copy(interpretation: :srgb)
    [90, 240, 610, 880].each { |x| image = image.draw_rect([70, 85, 80], x, 0, 4, 360, fill: true) }
    image = image.draw_rect([245, 245, 245], 300, 60, 260, 180, fill: true).draw_rect([90, 90, 95], 320, 80, 220, 140, fill: true)
    image = image.draw_rect(counter, 0, 360, 1000, 40, fill: true).draw_rect([170, 130, 90], 0, 400, 1000, 160, fill: true)
    5.times { |i| image = image.draw_rect([60, 40, 30], 60 + (i * 190), 420, 130, 110).draw_rect([20, 20, 20], 160 + (i * 190), 450, 8, 40, fill: true) }
    image = image.draw_rect([200, 198, 196], 0, 560, 1000, 105, fill: true)
    6.times { |i| image = image.draw_rect([150, 148, 146], 0, 575 + (i * 16), 1000, 2, fill: true) }
    image
  end

  # As the larger model returns it: the photo's width kept, 22 rows more, the photo slid up 3 in them.
  def returned(image)
    image.embed(0, 8, 1000, 687, extend: :copy).crop(0, 11, 1000, 671).resize(2.528, vscale: 1696 / 671.0)
  end

  def rows(bytes) = Vips::Image.new_from_buffer(bytes, '').then { |i| [i, (300..480).select { |y| i.getpoint(30, y).sum < 260 }] }

  let(:photo) { bath(marble).pngsave_buffer }

  it 'Tremor bath: lays the new counter back on the photo, down to its front edge' do
    drawing = returned(bath(dark)).pngsave_buffer
    plain = Truebuild::Trueview::Layer.fit(Vips::Image.new_from_buffer(drawing, ''), 1000, 665)
    expect((300..480).select { |y| plain.getpoint(30, y).sum < 260 }.max).to be < 397

    image, counter = rows(described_class.fix(drawing, photo))
    expect([image.width, image.height]).to eq([1000, 665])
    expect(counter.min).to be_within(1).of(360)
    expect(counter.max).to be_within(1).of(399)
  end

  # Lite: the same at the top, 6 rows low at the middle to 4 at the bottom.
  it 'lays each half of a Lite drawing back by its own move' do
    whole = bath(dark)
    top = described_class.put(whole, [1 / 1.008, -0.006]).crop(0, 0, 1000, 332)
    low = described_class.put(whole, [1 / 1.007, 0.0065]).crop(0, 332, 1000, 333)
    _, counter = rows(described_class.fix(top.join(low, :vertical).pngsave_buffer, photo))
    expect(counter.min).to be_within(1).of(360)
    expect(counter.max).to be_within(1).of(399)
  end

  it 'lays back an outline painted flat magenta' do
    painted = returned(bath(marble).draw_rect([255, 0, 255], 0, 360, 1000, 40, fill: true)).pngsave_buffer
    mask = Truebuild::Trueview::Surfaces.magenta(Vips::Image.new_from_buffer(described_class.fix(painted, photo), ''), 1000, 665)
    on = (300..480).select { |y| mask.getpoint(30, y).first > 127 }
    expect(on.min).to be_within(1).of(360)
    expect(on.max).to be_within(1).of(399)
  end

  it 'leaves a drawing that lies right as it is, whatever its colors' do
    drawing = bath(dark).pngsave_buffer
    expect(described_class.fix(drawing, photo)).to equal(drawing)
  end

  it 'leaves a drawing of something else as it is' do
    drawing = Vips::Image.gaussnoise(1000, 665, sigma: 40, mean: 128, seed: 3).cast(:uchar).pngsave_buffer
    expect(described_class.fix(drawing, photo)).to equal(drawing)
  end

  it 'fills the rows a drawing scaled down would leave black at the bottom' do
    moved = described_class.put(bath(dark), [0.985, 0.0])
    expect(moved.getpoint(500, 664).min).to be > 100
    expect(moved.getpoint(500, 0).min).to be > 60
  end
end

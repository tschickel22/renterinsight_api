# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::Recolor do
  let(:mfr) { Manufacturer.create!(name: "Live Oak #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  # A light grey "plank floor" with grain on the bottom half; a plain dark wall above.
  let(:grain) { Vips::Image.gaussnoise(200, 50, sigma: 18, mean: 170) }
  let(:photo) do
    floor = Vips::Image.bandjoin([grain, grain, grain]).cast(:uchar)
    wall = (Vips::Image.black(200, 50, bands: 3) + [60, 60, 60]).cast(:uchar)
    wall.join(floor, :vertical).copy(interpretation: :srgb)
  end
  let(:mask) { (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 50, 200, 50, fill: true).cast(:uchar) }
  # A warm brown grained sample.
  let(:brown_grain) do
    n = Vips::Image.gaussnoise(100, 100, sigma: 15, mean: 0)
    Vips::Image.bandjoin([n + 140, n + 95, n + 60]).cast(:uchar).copy(interpretation: :srgb)
  end
  let(:white_door) { (Vips::Image.black(100, 100, bands: 3) + [240, 240, 236]).cast(:uchar).copy(interpretation: :srgb) }

  def swatch(set, name, url) = CatalogSwatch.create!(manufacturer: mfr, set_name: set, name: name, hex: '#8c5f3c', image_url: url)
  def finish(surface, value) = [{ 'surface' => surface, 'value' => value }]
  def enable! = Setting.set('platform', nil, described_class::SETTING, true)

  before do
    allow(Truebuild::Trueview).to receive(:fetch_source) do |url|
      bytes = if url.include?('mask') then mask.pngsave_buffer
              elsif url.include?('grain') then brown_grain.jpegsave_buffer(Q: 95)
              elsif url.include?('white') then white_door.jpegsave_buffer
              else photo.jpegsave_buffer(Q: 95)
              end
      { bytes: bytes, mime: 'image/jpeg' }
    end
    allow(Truebuild::Trueview).to receive(:store) { |_r, _b, _m, **o| "https://b/#{o[:suffix]}" }
  end

  it "moves the outlined finish to the sample's color, keeping its grain and leaving the rest alone" do
    inside = mask > 127
    out = Vips::Image.new_from_buffer(described_class.paint(photo, inside, brown_grain)[:bytes], '')
    floor = out.crop(10, 60, 180, 35)
    r, g, b = (0..2).map { |i| floor.extract_band(i).avg }
    expect(r).to be > b + 40                            # brown now, not grey
    expect(floor.extract_band(0).deviate).to be > 5     # grain kept
    expect(out.crop(10, 5, 180, 35).extract_band(0).avg).to be_within(3).of(60) # wall untouched
  end

  it 'recolors floors, cabinets and counters only, and only when turned on' do
    oak = swatch('Flooring', 'Sandbar', 'https://b/grain-sandbar.jpg')
    render = TruebuildRender.new(purpose: 'layer', selection: finish('Flooring', 'Sandbar'), usage: { 'swatch_ids' => [oak.id] })
    expect(described_class.swatch_for(render)).to be_nil
    enable!
    expect(described_class.swatch_for(render)).to eq(oak)
    expect(described_class.candidate(finish('Siding', 'Clay'), oak.id)).to be_nil
    render.usage['recolor_failed'] = true
    expect(described_class.swatch_for(render)).to be_nil
  end

  it 'only recolors a finish of the same kind: never a plain white door to a grained oak' do
    inside = mask > 127
    expect(described_class.same_kind?(photo, inside, brown_grain, 'cabinets')).to be(true)
    flat_photo = (photo * 0 + 230).cast(:uchar).copy(interpretation: :srgb)
    expect(described_class.same_kind?(flat_photo, inside, brown_grain, 'cabinets')).to be(false)
    expect(described_class.same_kind?(flat_photo, inside, brown_grain, 'flooring')).to be(true) # floors are always planks
  end

  describe 'drawing a layer' do
    let(:sandbar) { swatch('Flooring', 'Sandbar', 'https://b/grain-sandbar.jpg') }
    let(:render) do
      TruebuildRender.create!(source_url: 'https://x/kitchen.jpg', selection: finish('Flooring', 'Sandbar'), selection_key: 'k',
                              model_key: 'nb2-lite', provider: 'gemini', model: 'gemini-3.1-flash-lite-image', purpose: 'layer',
                              prompt: 'p', usage: { 'swatch_ids' => [sandbar.id] })
    end
    let(:score) { 5 }

    before do
      enable!
      TruebuildSurfaceMask.create!(source_url: 'https://x/kitchen.jpg', surface: 'flooring', version: Truebuild::Trueview::Surfaces::VERSION,
                                   mask_url: 'https://b/mask.png', coverage: 0.5, status: 'done')
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) { { input: { 'score' => score, 'note' => 'too orange' }, input_tokens: 1000, output_tokens: 50 } }
    end

    it 'recolors the floor with no image model, paying only for its check' do
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'done', model: 'recolor', layer_url: 'https://b/recolor-layer')
      expect(render.usage).to include('recolored' => true, 'recolor_swatch' => sandbar.id)
      expect(render.cost_usd.to_f).to be < 0.02
    end

    context 'when the recolor fails its check' do
      let(:score) { 2 }

      it 'draws it instead' do
        expect(Truebuild::Trueview::Providers::Gemini).to receive(:edit).at_least(:once)
          .and_return(bytes: (photo + 30).cast(:uchar).pngsave_buffer, mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
        Truebuild::Trueview.perform!(render)
        expect(render.reload.usage).to include('recolor_failed' => true, 'recolor_note' => 'too orange')
        expect(render.model).not_to eq('recolor')
      end
    end
  end
end

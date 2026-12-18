# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::Tint do
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  # Grey siding on the left half, lit on top and in shade below; a dark right half that is not siding.
  let(:photo) do
    img = (Vips::Image.black(200, 100, bands: 3) + [40, 40, 40]).cast(:uchar)
    img = img.draw_rect([150, 150, 150], 0, 0, 100, 50, fill: true)
    img.draw_rect([105, 105, 105], 0, 50, 100, 50, fill: true).cast(:uchar) # under Tint::SUNLIT_MAX, as real walls that tint well are
  end
  let(:mask) { (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 0, 100, 100, fill: true).cast(:uchar) }
  let(:flat_sample) { ((Vips::Image.black(100, 100, bands: 3) + [120, 30, 30])).cast(:uchar) }
  let(:grain_sample) { ((Vips::Image.gaussnoise(100, 100, sigma: 25, mean: 128)).bandjoin([Vips::Image.gaussnoise(100, 100, sigma: 25, mean: 110)] * 2)).cast(:uchar) }

  def swatch(set, name, hex, url: "https://b/#{SecureRandom.hex(3)}.jpg")
    CatalogSwatch.create!(manufacturer: mfr, set_name: set, name: name, hex: hex, image_url: url)
  end

  def finish(surface, value) = [{ 'surface' => surface, 'value' => value }]

  def enable! = Setting.set('platform', nil, described_class::SETTING, true)

  before do
    allow(Truebuild::Trueview).to receive(:fetch_source) do |url|
      bytes = if url.include?('grain') then grain_sample.jpegsave_buffer
              elsif url.include?('mask') then mask.pngsave_buffer
              elsif url.include?('/b/') then flat_sample.jpegsave_buffer
              else photo.jpegsave_buffer
              end
      { bytes: bytes, mime: 'image/jpeg' }
    end
    allow(Truebuild::Trueview).to receive(:store) { |_r, _b, _m, **o| "https://b/#{o[:suffix]}" }
  end

  # Bryce's dark green front and the long wall half under its eave: sixteen
  # siding tints ran out to plain white where the sun hit.
  it "leaves a wall half in shade and half in full sun to the image model (Clayton Buckeye's Bryce)" do
    wall = ->(sun) { (Vips::Image.black(200, 100, bands: 3) + [60, 60, 60]).cast(:uchar).draw_rect([sun] * 3, 0, 70, 200, 30, fill: true) }
    all = (Vips::Image.black(200, 100) + 255).cast(:uchar)

    expect(described_class.paint(wall.call(170).jpegsave_buffer, all, '#e7e3d7', sun_check: true)).to be_nil
    expect(described_class.paint(wall.call(80).jpegsave_buffer, all, '#e7e3d7', sun_check: true)).to be_present
    expect(described_class.paint(wall.call(170).jpegsave_buffer, all, '#e7e3d7')).to be_present # other surfaces are not measured
  end

  # Cavco Phoenix run 79 (2026-12-18): a shaded porch and a sunny end wall,
  # 2.78 apart. Refused a tint, 8 of its 20 accents were drawn wrong and hidden.
  it "lays every color on a wall part in sun, the sunny part as bright as the sample (Liberty 28604A's accent)" do
    wall = (Vips::Image.black(200, 100, bands: 3) + [100, 100, 100]).cast(:uchar).draw_rect([163] * 3, 0, 70, 200, 30, fill: true)
    all = (Vips::Image.black(200, 100) + 255).cast(:uchar)

    ['#f0efeb', '#47423c'].each do |hex|
      out = Vips::Image.new_from_buffer(described_class.paint(wall.jpegsave_buffer, all, hex, sun_check: true)[:bytes], '')
      sunny = out.crop(10, 80, 100, 10).avg
      shaded = out.crop(10, 10, 100, 40).avg
      expect(sunny).to be < 254.5 # never run out to plain white
      expect(shaded).to be < sunny - 15
    end
  end

  it 'lays the sample color inside the outline, keeping light and shade, and leaves the rest of the photo alone' do
    out = Vips::Image.new_from_buffer(described_class.paint(photo.jpegsave_buffer, mask, '#8c3a2e')[:bytes], '')
    means = ->(x, y, w, h) { region = out.crop(x, y, w, h); (0..2).map { |i| region.extract_band(i).avg } }
    lit = means.call(10, 10, 80, 30)
    shade = means.call(10, 60, 80, 30)
    rest = means.call(110, 10, 80, 80)

    expect(lit[0]).to be > lit[1] + 40 # red, not grey
    expect(shade.sum).to be < lit.sum  # still in shade
    rest.each { |v| expect(v).to be_within(3).of(40) }
  end

  # Lewistown run 46 (2026-12-13): Alabaster White laid over dark stained
  # cabinets came out in streaks, the grain's contrast multiplied with the
  # color. Their light and shade spread 7 to 8 times; painted ones under 4.
  it "draws instead of tinting cabinets of dark wood grain (Lewistown Gem's Alabaster White over a stained kitchen)" do
    grain = (Vips::Image.black(200, 100, bands: 3) + [40, 40, 40]).cast(:uchar)
    10.times { |i| grain = grain.draw_rect([i.even? ? 90 : 12] * 3, i * 10, 0, 10, 100, fill: true) } # dark and darker boards
    painted = (Vips::Image.black(200, 100, bands: 3) + [180, 180, 180]).cast(:uchar)

    expect(described_class.paint(grain.jpegsave_buffer, mask, '#c7c6c2', grain_check: true)).to be_nil
    expect(described_class.paint(painted.jpegsave_buffer, mask, '#c7c6c2', grain_check: true)).to be_present
    # Siding in sun on one wall and shade on the next is not grain: tinted.
    expect(described_class.paint(grain.jpegsave_buffer, mask, '#c7c6c2')).to be_present
  end

  it 'tints only plain colors from a factory sample: never a texture, a shake, a guess from the name, or when turned off' do
    plain = swatch('Standard Vinyl Siding', 'Clay', '#8c887d')
    painted = swatch('Shaker Style Cabinets', 'Destin White', '#eff0e5')
    oak = swatch('Shaker Style Cabinets', 'Urban Oak', '#a7947b', url: 'https://b/grain-oak.jpg')
    shake = swatch('Optional Shake Accent', 'Pewter', '#7a7b79')

    expect(described_class.hex_for(finish('Siding', 'Clay'), plain.id)).to eq('#8c887d')
    # Lewistown run 46: the band drawn by the image model read beige and gained blue bars.
    expect(described_class.hex_for(finish('Gable Board and Batten', 'Clay'), plain.id)).to eq('#8c887d')
    expect(described_class.hex_for(finish('Cabinets', 'Destin White'), painted.id)).to eq('#eff0e5')
    expect(described_class.hex_for(finish('Cabinets', 'Urban Oak'), oak.id)).to be_nil
    expect(described_class.hex_for(finish('Siding', 'Pewter'), shake.id)).to be_nil
    expect(described_class.hex_for(finish('Countertop', 'Clay'), plain.id)).to be_nil
    expect(described_class.hex_for(finish('Siding', 'Clay'), nil)).to be_nil

    render = TruebuildRender.new(purpose: 'layer', selection: finish('Siding', 'Clay'), usage: { 'swatch_ids' => [plain.id] })
    expect(described_class.color_for(render)).to be_nil
    enable!
    expect(described_class.color_for(render)).to eq('#8c887d')
    render.usage['tint_failed'] = true
    expect(described_class.color_for(render)).to be_nil
  end

  describe 'drawing a layer' do
    let(:clay) { swatch('Standard Vinyl Siding', 'Clay', '#8c887d') }
    let(:render) do
      TruebuildRender.create!(source_url: 'https://x/front.jpg', selection: finish('Siding', 'Clay'), selection_key: 'k', model_key: 'nb2-lite',
                              provider: 'gemini', model: 'gemini-3.1-flash-lite-image', purpose: 'layer', prompt: 'p',
                              usage: { 'swatch_ids' => [clay.id] })
    end
    let(:score) { 5 }

    before do
      enable!
      TruebuildSurfaceMask.create!(source_url: 'https://x/front.jpg', surface: 'siding', version: Truebuild::Trueview::Surfaces::VERSION,
                                   mask_url: 'https://b/mask.png', coverage: 0.5, status: 'done')
      TruebuildSurfaceMask.create!(source_url: 'https://x/front.jpg', surface: 'gable cladding', version: Truebuild::Trueview::Surfaces::VERSION,
                                   coverage: 0, status: 'done') # this front has none
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) { { input: { 'score' => score, 'note' => 'off' }, input_tokens: 1000, output_tokens: 50 } }
    end

    it 'lays a plain color with no image model, paying only for its check' do
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'done', model: 'tint', layer_url: 'https://b/tint-layer')
      expect(render.usage).to include('tinted' => true, 'tint_hex' => '#8c887d')
      expect(render.cost_usd.to_f).to be < 0.02
    end

    it 'only tints in a lab trial of the tint alone, never paying for a drawing' do
      render.update!(usage: render.usage.merge('tint_only' => true))
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) { { input: { 'score' => 2, 'note' => 'too light' }, input_tokens: 1000, output_tokens: 50 } }
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'failed', error: 'Tint only: too light')
    end

    it 'can lay the color on a trial outline by another image model, leaving the real outline alone' do
      render.update!(usage: render.usage.merge('tint_only' => true, 'outline_with' => 'nb2'))
      trial = TruebuildSurfaceMask.create!(source_url: 'https://x/front.jpg', surface: 'siding@nb2', version: Truebuild::Trueview::Surfaces::VERSION,
                                           mask_url: 'https://b/mask-trial.png', coverage: 0.5, status: 'done')
      expect(trial.key).to eq('siding')
      expect(Truebuild::Trueview::Surfaces.trial_mask('https://x/front.jpg', '', 'Siding', 'nb2')).to eq(trial)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'done', model: 'tint')
      expect(TruebuildSurfaceMask.where(surface: 'siding').count).to eq(1)
    end

    context 'when the tint fails its check' do
      let(:score) { 2 }

      it 'draws it instead, and counts what the check cost' do
        expect(Truebuild::Trueview::Providers::Gemini).to receive(:edit).at_least(:once)
          .and_return(bytes: (photo + 30).cast(:uchar).pngsave_buffer, mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
        Truebuild::Trueview.perform!(render)
        expect(render.reload.usage).to include('tint_failed' => true)
        expect(render.model).not_to eq('tint')
      end
    end
  end

  describe 'siding with a gable accent' do
    let(:clay) { swatch('Standard Vinyl Siding', 'Clay', '#8c887d') }
    let(:render) do
      TruebuildRender.create!(source_url: 'https://x/front.jpg', selection: finish('Siding', 'Clay'), selection_key: 'k', model_key: 'nb2-lite',
                              provider: 'gemini', model: 'gemini-3.1-flash-lite-image', purpose: 'layer', prompt: 'p',
                              usage: { 'swatch_ids' => [clay.id] })
    end
    let(:siding) do
      TruebuildSurfaceMask.create!(source_url: 'https://x/front.jpg', surface: 'siding', version: Truebuild::Trueview::Surfaces::VERSION,
                                   mask_url: 'https://b/mask.png', coverage: 0.5, status: 'done')
    end
    let(:ctx) { { source: { bytes: photo.jpegsave_buffer }, mask: siding, check_with: {} } }

    before do
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) { { input: { 'score' => 5 }, input_tokens: 1000, output_tokens: 50 } }
    end

    it 'leaves the accent as it was' do
      accent = TruebuildSurfaceMask.new(surface: 'gable cladding', status: 'done', mask_url: 'https://b/accent.png', coverage: 0.25)
      allow(accent).to receive(:present?).and_return(true)
      allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(accent)
      allow(Truebuild::Trueview).to receive(:mask_image) do |m|
        m.surface == 'gable cladding' ? (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 0, 100, 50, fill: true).cast(:uchar) : mask
      end
      painted = nil
      allow(described_class).to receive(:paint).and_wrap_original { |orig, b, m, h| painted = m; orig.call(b, m, h) }

      expect(described_class.apply!(render, ctx, '#8c887d')).to be(true)
      expect(painted.crop(10, 10, 80, 30).avg).to eq(0)      # the accent (top) left out
      expect(painted.crop(10, 60, 80, 30).avg).to eq(255)    # the lap siding below tinted
    end

    # KIT's Grand Manor 6013: the accent outline traced the white trim, and
    # held back, it striped every tinted siding color (2026-12-04).
    it 'tints right over an accent outline that is only thin lines (trim)' do
      accent = TruebuildSurfaceMask.new(surface: 'gable cladding', status: 'done', mask_url: 'https://b/accent.png', coverage: 0.05)
      allow(accent).to receive(:present?).and_return(true)
      allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(accent)
      trim = (Vips::Image.black(200, 100) + 0).draw_rect(255, 20, 0, 3, 100, fill: true).draw_rect(255, 60, 0, 3, 100, fill: true).cast(:uchar)
      allow(Truebuild::Trueview).to receive(:mask_image) { |m| m.surface == 'gable cladding' ? trim : mask }
      painted = nil
      allow(described_class).to receive(:paint).and_wrap_original { |orig, b, m, h| painted = m; orig.call(b, m, h) }

      expect(described_class.apply!(render, ctx, '#8c887d')).to be(true)
      expect(painted.crop(15, 0, 55, 100).avg).to eq(255) # nothing held back around the trim lines
    end

    it 'tells trim lines from a panel of cladding' do
      lines = (Vips::Image.black(1920, 1280) + 0).draw_rect(255, 300, 100, 12, 900, fill: true).draw_rect(255, 300, 100, 600, 12, fill: true).cast(:uchar)
      panel = (Vips::Image.black(1920, 1280) + 0).draw_rect(255, 300, 100, 160, 300, fill: true).cast(:uchar)
      expect(described_class.lines_only?(lines)).to be(true)
      expect(described_class.lines_only?(panel)).to be(false)
    end

    it 'draws the siding instead when it could not be settled whether the photo has an accent' do
      allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(TruebuildSurfaceMask.new(surface: 'gable cladding', status: 'failed'))
      expect(described_class.apply!(render, ctx, '#8c887d')).to be(false)
    end
  end
end

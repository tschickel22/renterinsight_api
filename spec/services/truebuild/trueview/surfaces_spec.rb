# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::Surfaces do
  describe '.category' do
    it 'reads a gable accent as the outside gable, not a wall inside' do
      expect(described_class.category('Gable accent')).to eq('gable cladding')
      expect(described_class.category('Gable cladding')).to eq('gable cladding')
      expect(described_class.category('Accent wall')).to eq('accent wall')
    end

    it "Clayton's Epic: a bath vanity countertop is a countertop, not the vanity cabinets" do
      expect(described_class.category('Bath Vanity Countertop')).to eq('countertop')
      expect(described_class.category('Bath Vanity Cabinets')).to eq('cabinets')
      expect(described_class.category('Vanity')).to eq('cabinets')
      expect(described_class.category('080- 67" furniture style lav')).to eq('cabinets')
    end

    it 'outlines cabinet pulls with the cabinets' do
      expect(described_class.category('Cabinet pulls')).to eq('cabinets')
    end
  end

  describe '.settle_spill' do
    let(:photo) { Vips::Image.black(200, 100).new_from_image([150, 150, 150]).cast(:uchar).copy(interpretation: :srgb) }
    let(:floor_and_island) do
      Vips::Image.black(200, 100).draw_rect(255, 0, 60, 200, 40, fill: true).draw_rect(255, 80, 20, 60, 40, fill: true)
    end
    let(:floor) { Vips::Image.black(200, 100).draw_rect(255, 0, 60, 200, 40, fill: true) }
    # What the check said of mask 5020, which passed at 4.
    let(:said) do
      { 'present' => true, 'fit' => 4, 'spills_onto' => 'countertop', 'spill_size' => 'clear',
        'note' => 'The magenta covers the island countertop and the island itself instead of the floor' }
    end

    before { allow(described_class).to receive(:mask_for) }

    def settle(mask, verdict, key = 'flooring')
      described_class.settle_spill(mask, photo, 'https://p/kitchen.jpg', 'jpg', key, 'the floor', verdict)
    end

    it "Clayton Buckeye's green kitchen (5020): outlines the island's counter and cabinets, cuts them out and looks again" do
      allow(described_class).to receive_messages(without_others: floor, check: { 'present' => true, 'fit' => 5, 'spills_onto' => 'none',
                                                                                 'spill_size' => 'none', 'cost_usd' => 0.01 })
      cut, verdict, cost = settle(floor_and_island, said)
      expect(described_class).to have_received(:mask_for).with(anything, anything, 'countertop')
      expect(described_class).to have_received(:mask_for).with(anything, anything, 'cabinets')
      expect(cut.extract_area(80, 20, 60, 39).max).to eq(0)
      expect(verdict).to include('fit' => 5, 'cut_from' => 'countertop')
      expect(cost).to eq(0.01)
    end

    it 'turns the floor down when the island is still in it after the cut' do
      counter_only = floor_and_island.draw_rect(0, 80, 20, 60, 10, fill: true)
      allow(described_class).to receive_messages(without_others: counter_only, check: said.merge('spills_onto' => 'cabinets', 'cost_usd' => 0.01))
      expect(settle(floor_and_island, said)[1]['fit']).to eq(described_class::MIN_FIT - 1)
    end

    it 'turns the floor down, with no second look, when there is nothing to cut the island out with' do
      allow(described_class).to receive(:without_others) { |mask, *| mask }
      expect(described_class).not_to receive(:check)
      expect(settle(floor_and_island, said)[1]).to include('fit' => 3, 'note' => said['note'])
    end

    it 'leaves a floor with a slight spill, or none, as it was' do
      expect(described_class).not_to receive(:check)
      slight = said.merge('spill_size' => 'slight')
      expect(settle(floor, slight)).to eq([floor, slight, 0.0])
      none = said.merge('spills_onto' => 'none', 'spill_size' => 'none')
      expect(settle(floor, none)).to eq([floor, none, 0.0])
    end
  end

  describe '.onto_edges' do
    # A dark roof over a light wall, on a 1400 pixel photo as 5062's was.
    let(:photo) do
      Vips::Image.black(1400, 600).new_from_image([120, 150, 190]).cast(:uchar).copy(interpretation: :srgb)
                 .draw_rect([45, 45, 48], 200, 200, 1000, 60, fill: true).draw_rect([215, 212, 205], 200, 260, 1000, 200, fill: true)
    end

    def outline(top, left = 200)
      Vips::Image.black(1400, 600).draw_rect(255, left, top, 1000, 60, fill: true)
    end

    it "Clayton Buckeye's 5062: moves a roof outline that sits 8 pixels up in the trees down onto the roof" do
      moved = described_class.onto_edges(outline(192, 203), photo)
      off = (moved.cast(:int) - outline(200).cast(:int)).abs.avg / 255.0 * 1400 * 600
      before = (outline(192, 203).cast(:int) - outline(200).cast(:int)).abs.avg / 255.0 * 1400 * 600
      expect(off).to be < before * 0.25
    end

    it 'leaves an outline already on the roof alone' do
      on_roof = outline(200)
      expect(described_class.onto_edges(on_roof, photo)).to equal(on_roof)
    end

    it 'leaves an outline alone when no nearby place fits it much better' do
      nowhere = outline(400)
      expect(described_class.onto_edges(nowhere, photo)).to equal(nowhere)
    end
  end

  describe '.fill_same_holes' do
    # Lewistown's rendered single-wide (/ext/31d07f82, run 46): the outline
    # left window-shaped slots on a blank wall, and every siding color drew
    # grey bars there.
    it "Lewistown's single-wide: fills a slot that shows the same wall and keeps a window cut out" do
      wall = Vips::Image.black(200, 100).new_from_image([150, 150, 150]).cast(:uchar).copy(interpretation: :srgb)
      photo = wall.draw_rect([20, 20, 20], 120, 30, 30, 40, fill: true) # a dark window
      mask = Vips::Image.black(200, 100).new_from_image(255).cast(:uchar)
      mask = mask.draw_rect(0, 40, 30, 12, 40, fill: true)  # a slot on plain wall
      mask = mask.draw_rect(0, 120, 30, 30, 40, fill: true) # the window

      filled = described_class.fill_same_holes(mask, photo)
      expect(filled.extract_area(40, 30, 12, 40).min).to eq(255)
      expect(filled.extract_area(120, 30, 30, 40).max).to eq(0)
    end
  end

  describe '.grow_same_color' do
    # Clayton's Epic Boone and Expedition kitchens (2026-12-17): the outliner
    # painted the dark panel behind the hood but left its top corners beside
    # the chimney, twice each, so a light finish drew black corners.
    it "Clayton's Epic Boone: the accent wall outline takes in the panel's top corners it left out" do
      photo = Vips::Image.black(300, 200).new_from_image([235, 230, 220]).cast(:uchar).copy(interpretation: :srgb)
      photo = photo.draw_rect([45, 42, 40], 100, 20, 100, 140, fill: true)  # the dark panel
      photo = photo.draw_rect([200, 200, 205], 140, 20, 20, 60, fill: true) # the chimney
      photo = photo.draw_rect([50, 48, 46], 0, 180, 300, 20, fill: true)    # a dark counter below
      mask = Vips::Image.black(300, 200).cast(:uchar)
      mask = mask.draw_rect(255, 100, 60, 100, 100, fill: true)             # outlined from below the corners

      grown = described_class.grow_same_color(mask, photo)
      expect(grown.extract_area(102, 22, 30, 30).min).to eq(255) # top left corner
      expect(grown.extract_area(168, 22, 30, 30).min).to eq(255) # top right corner
      expect(grown.extract_area(144, 22, 12, 30).max).to eq(0)   # not the chimney
      expect(grown.extract_area(0, 0, 90, 170).max).to eq(0)     # not the light wall
      expect(grown.extract_area(0, 184, 300, 16).max).to eq(0)   # not the dark counter across the light wall
    end
  end

  describe '.without_lap' do
    # Lewistown run 46 (/ext/fb39a6ce): the band's outline took the brown lap
    # siding below it, and every band color turned the lap into board and batten.
    def striped(vertical)
      Vips::Image.new_from_array(Array.new(120) { |y| Array.new(200) { |x| ((vertical ? x : y) / 6).even? ? 200 : 90 } })
                 .cast(:uchar).bandjoin([Vips::Image.black(200, 120) + 0] * 2).copy(interpretation: :srgb)
    end

    it 'Lewistown run 46: cuts the lap siding below a board and batten band out of its outline' do
      band = striped(true).extract_area(0, 0, 200, 60)
      lap = striped(false).extract_area(0, 60, 200, 60)
      photo = band.join(lap, :vertical)
      mask = Vips::Image.black(200, 120).new_from_image(255).cast(:uchar)

      cut = described_class.without_lap(mask, photo)
      expect(cut.extract_area(0, 0, 200, 50).min).to eq(255)
      expect(cut.extract_area(0, 75, 200, 45).max).to eq(0)
    end

    # fc4e6c0d: the lap reaches up beside a window, and rows half window
    # stopped the cut below it.
    it 'Lewistown run 46: cuts lap that sits beside a window, not only below it' do
      band = striped(true).extract_area(0, 0, 200, 60)
      lap = striped(false).extract_area(0, 60, 80, 60)
      window = Vips::Image.black(120, 60).new_from_image([30, 30, 30]).cast(:uchar).copy(interpretation: :srgb)
      photo = band.join(lap.join(window, :horizontal), :vertical)
      mask = Vips::Image.black(200, 120).new_from_image(255).cast(:uchar)

      cut = described_class.without_lap(mask, photo)
      expect(cut.extract_area(0, 0, 200, 50).min).to eq(255)
      expect(cut.extract_area(0, 75, 80, 45).max).to eq(0)
    end

    it 'leaves a band with no lap below it as it is' do
      mask = Vips::Image.black(200, 120).new_from_image(255).cast(:uchar)
      expect(described_class.without_lap(mask, striped(true)).avg).to eq(255)
    end
  end

  describe '.strict_fit' do
    let(:slight_miss) { { 'fit' => 3, 'spills_onto' => 'none', 'spill_size' => 'none', 'misses' => 'a sliver by the dining table', 'miss_size' => 'slight' } }

    it 'passes a floor outline that leaves out only a slight, distant part' do
      expect(described_class.strict_fit('flooring', slight_miss)).to eq(described_class::MIN_FIT)
    end

    it 'does not turn a floor down for what Claude says it misses' do
      expect(described_class.strict_fit('flooring', slight_miss.merge('miss_size' => 'clear'))).to eq(described_class::MIN_FIT)
      expect(described_class.strict_fit('flooring', slight_miss.merge('fit' => 2, 'miss_size' => 'clear'))).to eq(described_class::MIN_FIT)
      expect(described_class.strict_fit('flooring', slight_miss.merge('fit' => 5))).to eq(5)
    end

    it 'turns a floor down for a clear spill, furniture included, or for the wrong thing' do
      expect(described_class.strict_fit('flooring', slight_miss.merge('spills_onto' => 'tub or shower surround', 'spill_size' => 'clear'))).to eq(3)
      expect(described_class.strict_fit('flooring', slight_miss.merge('spills_onto' => 'furniture or decor', 'spill_size' => 'clear'))).to eq(3)
      expect(described_class.strict_fit('flooring', slight_miss.merge('spills_onto' => 'another wall', 'spill_size' => 'slight'))).to eq(described_class::MIN_FIT)
      # The cabinets outrank the floor: the cut keeps an island's side theirs.
      expect(described_class.strict_fit('flooring', slight_miss.merge('spills_onto' => 'cabinets', 'spill_size' => 'clear'))).to eq(described_class::MIN_FIT)
      expect(described_class.strict_fit('flooring', slight_miss.merge('fit' => 1))).to eq(1)
    end

    it 'takes a floor outline under 2% of the photo as not there' do
      expect(described_class.min_present('flooring')).to eq(0.02)
    end

    describe "Here Comes The Sun's bath (Best Buy home 3156): the floor over the toilet's base" do
      it 'turns a floor outline down for taking in the toilet, and asks the check about it' do
        expect(described_class.strict_fit('flooring', slight_miss.merge('fit' => 4, 'spills_onto' => 'toilet', 'spill_size' => 'clear'))).to eq(3)
        expect(described_class::SPILL_TARGETS).to include('toilet')
        expect(described_class.bath_fixtures('flooring')).to match(/base down to the floor.*curb/)
        expect(described_class.bath_fixtures('cabinets')).to eq('')
      end

      it 'keeps a floor outlined by hand however little shows, so the cut never goes without it' do
        mask = TruebuildSurfaceMask.new(surface: 'flooring', status: 'done', mask_url: 'https://x/m.png', coverage: 0.0014, usage: {})
        expect(mask).not_to be_present
        mask.usage = { 'hand_made' => '2026-12-18' }
        expect(mask).to be_present
        mask.coverage = 0
        expect(mask).not_to be_present
      end
    end

    it 'lets a slight miss through on every surface, and turns a clear one down' do
      expect(described_class.strict_fit('cabinets', slight_miss.merge('fit' => 4))).to eq(4)
      # Murphy's counters: a slight spill on the sink and the island's front lip slightly short.
      murphy = { 'fit' => 3, 'spills_onto' => 'sink or faucet', 'spill_size' => 'slight',
                 'misses' => "the narrow front edge of the island countertop", 'miss_size' => 'slight' }
      expect(described_class.strict_fit('countertop', murphy)).to eq(described_class::MIN_FIT)
      expect(described_class.strict_fit('countertop', murphy.merge('miss_size' => 'clear'))).to eq(3)
      expect(described_class.strict_fit('countertop', murphy.merge('spill_size' => 'clear'))).to eq(3)
      expect(described_class.strict_fit('cabinets', slight_miss.merge('fit' => 4, 'miss_size' => nil))).to eq(3)
    end
  end

  describe 'siding on a two-tone house' do
    it "Lewistown 01f0cf3c: takes in lap siding below a board and batten section, and the check counts it as missed" do
      siding = described_class::CATEGORIES.find { |k, _, _| k == 'siding' }.last
      expect(siding).to include('Leave out only the accent itself')
      expect(siding).to include('below, above or beside it')
      expect(described_class::ACCENT_SHOWN).to include('lap siding in the main color below or beside the accent')
    end

    it "shows the check the accent in cyan and says it is not siding (KIT's Grand Manor 6013)" do
      image = Vips::Image.black(200, 100, bands: 3) + 128
      mask = (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 60, 200, 40, fill: true).cast(:uchar)
      accent = (Vips::Image.black(200, 100) + 0).draw_rect(255, 120, 10, 60, 40, fill: true).cast(:uchar)
      allow(described_class).to receive(:presence).and_return({ 'present' => true, 'cost_usd' => 0 })
      sent = nil
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) { |**a| sent = a; { input: { 'fit' => 4 }, input_tokens: 1, output_tokens: 1 } }
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:cost_usd).and_return(0.0)
      shown = nil
      allow(described_class).to receive(:look).and_wrap_original { |m, img| shown = img; m.call(img) }
      described_class.check(image, mask, 'siding', 'the siding', accent: accent)
      expect(sent[:content].map { |c| c[:text] }.join).to include('cyan area is a second cladding')
      expect(shown.getpoint(150, 30)).to eq([51, 204, 204])
      expect(shown.getpoint(20, 80)).to eq([204, 51, 204])
      described_class.check(image, mask, 'siding', 'the siding')
      expect(sent[:content].map { |c| c[:text] }.join).not_to include('cyan')
    end

    it "Clayton Buckeye run 61 (Denali, Grand, Melody, Reprise, Rhythm Nation): with the accent's outline turned down, the check is told an accent is there" do
      image = Vips::Image.black(200, 100, bands: 3) + 128
      mask = (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 60, 200, 40, fill: true).cast(:uchar)
      allow(described_class).to receive(:presence).and_return({ 'present' => true, 'cost_usd' => 0 })
      sent = nil
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) { |**a| sent = a; { input: { 'fit' => 4 }, input_tokens: 1, output_tokens: 1 } }
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:cost_usd).and_return(0.0)
      text = -> { sent[:content].map { |c| c[:text] }.join }
      described_class.check(image, mask, 'siding', 'the siding', accent_unshown: true)
      expect(text.call).to include('second cladding in another color or pattern')
      expect(text.call).not_to include('cyan')
      # Shown in cyan, the accent needs no words; with none, nothing is said.
      accent = (Vips::Image.black(200, 100) + 0).draw_rect(255, 120, 10, 60, 40, fill: true).cast(:uchar)
      described_class.check(image, mask, 'siding', 'the siding', accent: accent, accent_unshown: true)
      expect(text.call).to include('cyan area is a second cladding')
      expect(text.call).not_to include('not outlined here')
      described_class.check(image, mask, 'siding', 'the siding')
      expect(text.call).not_to include('second cladding')
    end

    it 'is two-tone only with a real accent outline, not trim lines or none' do
      src = 'https://x/front.jpg'
      panel = (Vips::Image.black(200, 100) + 0).draw_rect(255, 120, 10, 60, 60, fill: true).cast(:uchar)
      trim = (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 40, 200, 2, fill: true).cast(:uchar)
      accent = TruebuildSurfaceMask.new(surface: 'gable cladding', status: 'done', mask_url: 'https://b/a.png', coverage: 0.2)
      allow(described_class).to receive(:mask_for).and_return(accent)
      allow(Truebuild::Trueview).to receive(:mask_image).and_return(panel)
      expect(described_class.two_tone?(src, 'bytes')).to be(true)
      allow(Truebuild::Trueview).to receive(:mask_image).and_return(trim)
      expect(described_class.two_tone?(src, 'bytes')).to be(false)
      allow(described_class).to receive(:mask_for).and_return(TruebuildSurfaceMask.new(surface: 'gable cladding', status: 'done', coverage: 0))
      expect(described_class.two_tone?(src, 'bytes')).to be(false)
    end
  end

  describe '.main_parts' do
    it 'drops a patch painted apart from the floor, and keeps the floor' do
      mask = Vips::Image.black(100, 100).draw_rect(255, 0, 60, 100, 40, fill: true).draw_rect(255, 45, 10, 6, 10, fill: true)
      kept = described_class.main_parts(mask)
      expect(kept.getpoint(50, 80).first).to eq(255)
      expect(kept.getpoint(47, 14).first).to eq(0)
    end

    # KIT's Grand Manor 6013 (2026-12-04): the floor beside the sink, cut off
    # from the rest by the island and chairs, was dropped as a patch.
    describe 'a piece of the same floor cut off by furniture' do
      let(:photo) do
        img = (Vips::Image.black(200, 200, bands: 3) + [200, 200, 200]).cast(:uchar)
        img = img.draw_rect([120, 90, 70], 0, 120, 200, 80, fill: true)   # the floor
        img.draw_rect([60, 70, 140], 150, 20, 12, 60, fill: true).cast(:uchar) # a blue door
      end
      let(:floor) { Vips::Image.black(200, 200).draw_rect(255, 0, 150, 120, 50, fill: true) }

      it 'keeps a flat piece of floor in the floor color' do
        mask = floor.draw_rect(255, 140, 125, 50, 15, fill: true)
        expect(described_class.main_parts(mask, photo).getpoint(160, 130).first).to eq(255)
      end

      it 'still drops a piece in another color, or one standing upright like a door' do
        other = floor.draw_rect(255, 150, 30, 30, 12, fill: true) # flat, but the wall's color
        expect(described_class.main_parts(other, photo).getpoint(160, 35).first).to eq(0)
        door = floor.draw_rect(255, 150, 20, 12, 60, fill: true)  # the door
        expect(described_class.main_parts(door, photo).getpoint(155, 40).first).to eq(0)
        upright = floor.draw_rect(255, 185, 122, 8, 28, fill: true) # floor colored, but tall and narrow
        expect(described_class.main_parts(upright, photo).getpoint(188, 130).first).to eq(0)
      end
    end
  end

  # A color laid on the photo covers only the outline it was laid on: cut
  # again on a fixed outline, KIT's right wall stayed blue (2026-12-04).
  describe '.redo!' do
    let(:url) { 'https://x/front.jpg' }
    let!(:mask) do
      TruebuildSurfaceMask.create!(source_url: url, surface: 'siding', version: described_class::VERSION,
                                   mask_url: 'https://b/old.png', coverage: 0.3, status: 'done')
    end

    def layer(model, usage)
      TruebuildRender.create!(source_url: url, purpose: 'layer', status: 'done', selection_key: SecureRandom.hex(4), model_key: 'nb2-lite',
                              provider: 'gemini', model: model, prompt: 'p', selection: [{ 'surface' => 'Siding', 'value' => 'Clay' }],
                              image_url: 'https://b/drawn.png', layer_url: 'https://b/l.webp', cost_usd: 0.05, usage: usage)
    end

    it 'lays a tint again and cuts a drawing again' do
      tint = layer('tint', 'tinted' => true, 'tint_hex' => '#8c887d', 'swatch_ids' => [7], 'check' => { 'score' => 5 }, 'mask_version' => 21)
      drawn = layer('gemini-3.1-flash-image', 'swatch_ids' => [8], 'mask_version' => 21)
      allow(Truebuild::Trueview).to receive(:fetch_source).and_return(bytes: 'x')
      allow(described_class).to receive(:find!) { TruebuildSurfaceMask.create!(source_url: url, surface: 'siding', version: described_class::VERSION, mask_url: 'https://b/new.png', coverage: 0.4, status: 'done') }
      allow(TruebuildRenderJob).to receive(:set).and_return(double(perform_later: true))

      described_class.redo!(mask, 'leave out the navy panels')

      expect([tint.reload.status, drawn.reload.status]).to eq(%w[superseded superseded])
      again = TruebuildRender.find_by("usage->>'laid_again_from' = ?", tint.id.to_s)
      expect(again.image_url).to be_nil
      expect(again.usage).to include('swatch_ids' => [7])
      expect(again.usage.keys).not_to include('tinted', 'tint_hex', 'check', 'recut_from')
      recut = TruebuildRender.find_by("usage->>'recut_from' = ?", drawn.id.to_s)
      expect(recut.image_url).to eq('https://b/drawn.png')
    end

    # Lewistown (2026-12-14): the retired "Board and Batten Siding" set was
    # cut again with the siding, work no buyer can see.
    it 'Lewistown: leaves a finish the model no longer offers as it is' do
      mfr = Manufacturer.create!(name: "Clayton #{SecureRandom.hex(3)}", industry_type: 'manufactured_home')
      plan = CatalogPlan.create!(manufacturer: mfr, series: 'Gem', name: 'Lewistown', slug: "l-#{SecureRandom.hex(2)}")
      variant = CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32392', width_ft: 28, length_ft: 56)
      offered = layer('gemini-3.1-flash-image', 'swatch_ids' => [8])
      retired = layer('gemini-3.1-flash-image', 'swatch_ids' => [9])
      [offered, retired].each { |r| r.update_columns(catalog_plan_variant_id: variant.id) }
      allow(described_class).to receive(:offered_keys).with(variant.id).and_return(Set[offered.selection_key])
      allow(Truebuild::Trueview).to receive(:fetch_source).and_return(bytes: 'x')
      allow(described_class).to receive(:find!) { TruebuildSurfaceMask.create!(source_url: url, surface: 'siding', version: described_class::VERSION, mask_url: 'https://b/new.png', coverage: 0.4, status: 'done') }
      allow(TruebuildRenderJob).to receive(:set).and_return(double(perform_later: true))

      described_class.redo!(mask, 'leave out the navy panels')

      expect([offered.reload.status, retired.reload.status]).to eq(%w[superseded done])
    end

    it 'keeps the old outline, and its drawings, when the new one is turned down' do
      drawn = layer('gemini-3.1-flash-image', 'swatch_ids' => [8], 'mask_version' => 21)
      mask.update_columns(usage: { 'pattern_redo' => true, 'redo_pending' => true })
      allow(Truebuild::Trueview).to receive(:fetch_source).and_return(bytes: 'x')
      allow(described_class).to receive(:find!) { TruebuildSurfaceMask.create!(source_url: url, surface: 'siding', version: described_class::VERSION, mask_url: 'https://b/old.png', coverage: 0, status: 'done') }
      expect(Truebuild::Trueview).to receive(:store_bytes).with('x', 'image/png', anything) # written over: the old file put back

      kept = described_class.redo!(mask, 'leave out the navy panels')

      expect(kept).to have_attributes(coverage: 0.3, mask_url: 'https://b/old.png')
      expect(kept.usage).to include('pattern_redo' => true, 'redo_turned_down' => be_present)
      expect(kept.usage).not_to have_key('redo_pending')
      expect(TruebuildSurfaceMask.where(source_url: url).count).to eq(1)
      expect(drawn.reload.status).to eq('done')
    end

    it "Clayton Buckeye's Bryce: a dropped connection puts the old outline back" do
      allow(Truebuild::Trueview).to receive(:fetch_source).and_return(bytes: 'x')
      allow(described_class).to receive(:find!).and_raise(Errno::ECONNRESET)

      expect { described_class.redo!(mask, 'the lighter gray walls') }.to raise_error(Errno::ECONNRESET)
      expect(TruebuildSurfaceMask.find_by(source_url: url, surface: 'siding')).to have_attributes(coverage: 0.3, mask_url: 'https://b/old.png')
    end
  end

  describe '.find!' do
    it "Clayton Buckeye's Sequence: two jobs outlining one photo never write the same file" do
      photo = Vips::Image.black(40, 30, bands: 3).copy(interpretation: :srgb).jpegsave_buffer
      magenta = (Vips::Image.black(40, 30, bands: 3) + [255, 0, 255]).cast(:uchar).copy(interpretation: :srgb).pngsave_buffer
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) { |spec, *| { bytes: magenta, usage: {}, model: spec[:model] } }
      allow(described_class).to receive(:check).and_return('present' => true, 'fit' => 5)
      files = []
      allow(Truebuild::Trueview).to receive(:store_bytes) { |_, _, key| files << key; "https://b/#{key}" }

      described_class.find!('https://x/front.jpg', photo, 'shingles')
      expect { described_class.find!('https://x/front.jpg', photo, 'shingles') }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(files.uniq.size).to eq(2)
      expect(TruebuildSurfaceMask.find_by(source_url: 'https://x/front.jpg').mask_url).to eq("https://b/#{files.first}")
    end

    it 'paints a floor with Lite, once' do
      photo = Vips::Image.black(40, 30, bands: 3).copy(interpretation: :srgb).jpegsave_buffer
      magenta = (Vips::Image.black(40, 30, bands: 3) + [255, 0, 255]).cast(:uchar).copy(interpretation: :srgb).pngsave_buffer
      painted = []
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) do |spec, *|
        painted << spec
        { bytes: magenta, usage: {}, model: spec[:model] }
      end
      allow(described_class).to receive(:check).and_return('present' => true, 'fit' => 2) # turned down each time
      allow(Truebuild::Trueview).to receive(:store_bytes).and_return('https://b/m.png')
      described_class.find!('https://x/kitchen.jpg', photo, 'flooring')
      expect(painted).to eq([Truebuild::Trueview::MODELS.fetch('nb2-lite')])
    end
  end

  describe '.describe' do
    it 'names the parts of a floor the painter used to leave out' do
      expect(described_class.describe('Flooring')).to include('the whole floor', 'far walls', 'island or vanity', 'Not doors')
    end


    it "Clayton's Epic DeSoto bath: a vanity top with no lip stops where it meets the dark wall behind the faucets" do
      words = described_class.describe('Bath Vanity Countertop')
      expect(words).to include('Where the top meets the wall with no lip, stop at that line')
      expect(words).to include('wall paneling, paint or tile behind the faucets is not countertop')
    end

    it "Clayton's Epic Voyage and DeSoto kitchens: two tone lowers, posts, shelves and mirror frames stay out of the cabinets" do
      words = described_class.describe('Kitchen Cabinets')
      expect(words).to include('take only the cabinets in the main finish', 'lower cabinets or an island painted another color')
      expect(words).to include('Not open shelves, mirror frames, wood posts', 'not a tub front that is white or fiberglass')
      expect(words).to include('two tone kitchen, where it keeps its own finish')
    end

    it "Clayton Buckeye's Bryce and Sequence: a gable accent is the contrasting sections, never the whole front" do
      words = described_class.describe('Gable Accent')
      expect(words).to include('only the sections in the contrasting color', 'from the roof down to the skirting')
      expect(words).to include('the color on most of the walls is the main siding and stays out', 'Never every wall of the front')
    end

    it 'checks pulls as hardware, with the doors keeping their finish' do
      expect(described_class.describe('Cabinet pulls')).to include('pulls and knobs')
      expect(described_class.describe('Cabinets')).to include('cabinet doors, drawer fronts')
    end
  end

  describe '.claimed_above' do
    let(:src) { 'https://x/front.jpg' }
    let(:panel) { (Vips::Image.black(200, 100) + 0).draw_rect(255, 120, 10, 60, 60, fill: true).cast(:uchar) }
    let(:trim) { (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 40, 200, 2, fill: true).draw_rect(255, 50, 0, 2, 100, fill: true).cast(:uchar) }

    def accent(img)
      TruebuildSurfaceMask.create!(source_url: src, surface: 'gable cladding', version: described_class::VERSION,
                                   mask_url: 'https://b/accent.png', coverage: img.avg / 255.0)
      allow(Truebuild::Trueview).to receive(:fetch_source).and_return({ bytes: img.pngsave_buffer })
    end

    it "cuts the second cladding out of the siding (KIT's Grand Manor 6013: the navy board and batten)" do
      accent(panel)
      held = described_class.claimed_above(src, 'siding', 200, 100)
      expect(held.getpoint(150, 40).first).to eq(255)
      expect(held.getpoint(20, 40).first).to eq(0)
      expect(described_class.claimed_above(src, 'gable cladding', 200, 100)).to be_nil
    end

    it 'leaves the siding alone when the accent outline is only trim lines' do
      accent(trim)
      expect(described_class.claimed_above(src, 'siding', 200, 100)).to be_nil
    end
  end

  describe '.mask_key' do
    it 'keeps staging and production outlines apart' do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('RENDER_SERVICE_NAME').and_return('renterinsight-api-staging')
      staging = described_class.mask_key('https://x/photo.jpg', 'cabinets')
      allow(ENV).to receive(:[]).with('RENDER_SERVICE_NAME').and_return('renterinsight-jobs-prod')
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new('production'))
      production = described_class.mask_key('https://x/photo.jpg', 'cabinets')

      expect(staging).to start_with('truebuild/trueview/masks/staging/')
      expect(production).to start_with('truebuild/trueview/masks/production/')
      expect(staging.delete_prefix('truebuild/trueview/masks/staging/'))
        .to eq(production.delete_prefix('truebuild/trueview/masks/production/'))
    end
  end

  it 'The Callaway bath: the panel along the front of the tub is the cabinets, and changes with them' do
    expect(described_class.describe('Cabinets')).to include('the panel along the front of the tub')
    prompt = Truebuild::Trueview.prompt(room: 'bath', selection: [{ 'surface' => 'Cabinets', 'value' => 'Eastern White' }])
    expect(prompt).to include('the panel along the front of the tub')
  end

  it 'The South Fork: a two tone kitchen keeps its island, in the outline, the drawing and the check' do
    expect(described_class.describe('Cabinets')).to include('two tone kitchen, where it keeps its own finish')
    prompt = Truebuild::Trueview.prompt(room: 'kitchen', selection: [{ 'surface' => 'Cabinets', 'value' => 'Eastern White' }])
    expect(prompt).to include('Only in a two tone kitchen')
    expect(Truebuild::Trueview::LayerCheck.scope('Cabinets', 'Eastern White')).to include('two tone kitchen')
    expect(Truebuild::Trueview::LayerCheck.scope('Cabinets', 'Eastern White')).to include('correctly keeps its own finish')
    expect(Truebuild::Trueview::LayerCheck.scope('Countertops', 'Calacatta')).not_to include('two tone')
  end

  it 'The South Fork: knows an outline a person made or accepted, so the automatic redo leaves it alone' do
    mask = TruebuildSurfaceMask.new(usage: { 'hand_made' => '2026-12-04' })
    expect(described_class.by_hand?(mask)).to be(true)
    expect(described_class.by_hand?(TruebuildSurfaceMask.new(usage: { 'tries' => 2 }))).to be(false)
  end

  it "asks for the shaded top of a gable accent and the whole cabinet box (Clayton Buckeye, 2026-12-17)" do
    text = described_class::CATEGORIES.to_h { |key, _, words| [key, words] }

    expect(text['gable cladding']).to include('shade of the roof overhang up to the soffit')
    expect(text['cabinets']).to include('side panels of every cabinet', 'around and above a refrigerator', 'toe kick')
    expect(text['countertop']).to include('the rim of each sink')
  end
end

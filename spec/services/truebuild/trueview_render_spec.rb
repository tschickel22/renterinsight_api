# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'TrueView rendering' do
  let(:photo) { (Vips::Image.black(300, 200, bands: 3) + [150, 140, 130]).cast(:uchar) }
  let(:render) do
    TruebuildRender.create!(source_url: 'https://x/kitchen.jpg', selection: [{ 'surface' => 'Cabinets', 'value' => 'Destin White' }],
                            selection_key: 'k', model_key: 'nb2-lite', provider: 'gemini', model: 'gemini-3.1-flash-lite-image',
                            purpose: 'layer', prompt: 'p')
  end

  def png(image) = image.cast(:uchar).pngsave_buffer

  before do
    allow(Truebuild::Trueview).to receive(:fetch_source) { |url| { bytes: url.include?('mask') ? @mask_png : photo.jpegsave_buffer, mime: 'image/jpeg' } }
    allow(Truebuild::Trueview).to receive(:store) { |_r, _b, _m, **o| "https://b/#{o[:suffix] || 'full'}" }
    allow(Truebuild::Trueview).to receive(:store_bytes) { |_b, _m, key| "https://b/#{key}" }
  end

  describe 'surface outlines' do
    let(:painted) { photo.draw_rect([255, 0, 255], 0, 0, 150, 100, fill: true).cast(:uchar) }
    let(:verdict) { { 'present' => true, 'fit' => 4 } }

    before do
      # The presence question, then the outline score.
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        input = case tool[:name]
                when 'judge_presence' then { 'present' => verdict['present'] }
                when 'judge_layer' then { 'score' => 5 }
                else verdict
                end
        { input: input, input_tokens: 2000, output_tokens: 50 }
      end
    end

    let(:painters) { [] }

    def paints(image)
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) do |spec, _src, prompt, **|
        if prompt.include?('pure magenta')
          painters << spec[:model]
          { bytes: png(image), mime: 'image/png', model: 'lite', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 } }
        else
          { bytes: png((photo + 60).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 10, 'output_tokens' => 1300 } }
        end
      end
    end

    it 'outlines a surface by having the model paint it magenta, once per photo' do
      paints(painted)
      mask = Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Cabinets')
      expect(mask).to have_attributes(status: 'done', surface: 'cabinets', version: Truebuild::Trueview::Surfaces::VERSION)
      expect(mask.usage['attempts']).to match([include('present' => true, 'fit' => 4)])
      expect(mask.coverage.to_f).to be_within(0.01).of(0.25)
      expect(mask.usage['cost_usd']).to eq(0.0736) # the painting on the larger model, plus two questions at 2,000 in and 50 out, Sonnet rates
      expect(Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Kitchen cabinets')).to eq(mask)
    end

    it 'paints an outline once, on the larger model, and leaves a turned-down one for review' do
      paints(painted)
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        { input: tool[:name] == 'judge_presence' ? { 'present' => true } : { 'present' => true, 'fit' => 2 }, input_tokens: 2000, output_tokens: 50 }
      end
      Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Cabinets')
      expect(painters).to eq(%w[gemini-3.1-flash-image])
    end

    it 'drops an outline Claude judges wrong, so the surface gets no layer rather than a wrong one' do
      paints(painted)
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call)
        .and_return(input: { 'present' => false, 'fit' => 1, 'note' => 'The house has no shutters; this is window glass.' },
                    input_tokens: 2000, output_tokens: 50)
      mask = Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Shutters')
      expect(mask).to have_attributes(status: 'done', coverage: 0, error: 'The house has no shutters; this is window glass.')
      expect(mask.present?).to be(false)
    end

    it "paints an outline again, when a review asks, with the note on what was wrong" do
      prompts = []
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) do |_spec, _src, prompt, **|
        prompts << prompt
        { bytes: png(painted), mime: 'image/png', model: 'lite', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 } }
      end
      allow(Truebuild::Trueview).to receive(:store_bytes).and_return('https://b/m.png')
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        { input: tool[:name] == 'judge_presence' ? { 'present' => true } : { 'present' => true, 'fit' => 5 }, input_tokens: 2000, output_tokens: 50 }
      end
      mask = Truebuild::Trueview::Surfaces.find!('https://x/k.jpg', photo.jpegsave_buffer, 'backsplash', correction: 'It included the microwave.')
      expect(prompts.last).to include('A previous attempt was wrong: It included the microwave.')
      expect(mask.coverage.to_f).to be > 0
      expect(mask.usage['attempts'].map { |a| a['fit'] }).to eq([5])
    end

    it 'keeps an accepted outline across a version bump when its description has not changed' do
      old = TruebuildSurfaceMask.create!(source_url: 'https://x/k.jpg', surface: 'cabinets', version: 1, mask_url: 'https://b/m.png',
                                         coverage: 0.2, usage: { 'digest' => Truebuild::Trueview::Surfaces.digest('cabinets') })
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      allow(Truebuild::Trueview).to receive(:fetch_source).and_return(bytes: photo.jpegsave_buffer, mime: 'image/jpeg')
      mask = Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Cabinets')
      expect(mask).to have_attributes(version: Truebuild::Trueview::Surfaces::VERSION, mask_url: 'https://b/m.png', coverage: 0.2)
      expect(mask.usage['carried_from']).to eq(old.id)
    end

    it 'asks about presence on the untouched photo alone, and paints nothing in when the answer is no' do
      paints(painted)
      calls = []
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, content:, **|
        calls << [tool[:name], content.count { |c| c[:type] == 'image' }]
        { input: { 'present' => false, 'note' => 'No shutters on this house.' }, input_tokens: 1500, output_tokens: 20 }
      end
      mask = Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Shutters')
      expect(calls).to eq([['judge_presence', 1]])
      expect(mask).to have_attributes(coverage: 0, error: 'No shutters on this house.')
    end

    it 'gives an edge two outlines share to the surface that outranks the other, whichever came first' do
      countertop = png((Vips::Image.black(300, 200) + 0).draw_rect(255, 0, 0, 75, 100, fill: true))
      TruebuildSurfaceMask.create!(source_url: 'https://x/k.jpg', surface: 'countertop', version: Truebuild::Trueview::Surfaces::VERSION, mask_url: 'https://b/masks/top.png', coverage: 0.125)
      allow(Truebuild::Trueview).to receive(:fetch_source) do |url|
        url.include?('masks/') ? { bytes: countertop, mime: 'image/png' } : { bytes: photo.jpegsave_buffer, mime: 'image/jpeg' }
      end
      paints(painted) # the left quarter painted: half of it is the countertop
      cabinets = Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Cabinets')
      expect(cabinets.coverage.to_f).to be_within(0.01).of(0.125)
      # The countertop outranks the cabinets, so it would keep the edge had it come second.
      expect(Truebuild::Trueview::Surfaces.outranks?('countertop', 'cabinets')).to be(true)
      expect(Truebuild::Trueview::Surfaces.claimed_above('https://x/k.jpg', 'countertop', 300, 200)).to be_nil
    end

    it 'rejects an outline that spills onto a neighbor, or an accent wall over more than one wall' do
      fit = ->(key, verdict) { Truebuild::Trueview::Surfaces.strict_fit(key, verdict) }
      expect(fit.call('cabinets', 'fit' => 5)).to eq(5)
      expect(fit.call('countertop', 'fit' => 4, 'spills_onto' => 'cabinets')).to eq(3)
      expect(fit.call('accent wall', 'fit' => 4, 'spills_onto' => 'tub or shower surround')).to eq(3)
      # The hood is the appliances', which outrank cabinets: the cut keeps it theirs.
      expect(fit.call('cabinets', 'fit' => 4, 'spills_onto' => 'appliances')).to eq(4)
      expect(fit.call('cabinets', 'fit' => 4, 'spills_onto' => 'none')).to eq(4)
      # Marked down only for a slight or harmless spill: kept.
      expect(fit.call('shingles', 'fit' => 3, 'spills_onto' => 'trim, door or window frame', 'spill_size' => 'slight', 'misses' => 'none')).to eq(4)
      expect(fit.call('accent wall', 'fit' => 3, 'spills_onto' => 'backsplash', 'spill_size' => 'clear', 'misses' => 'none', 'walls' => 1)).to eq(4)
      # Something visible left out turns it down, however clean the edges.
      expect(fit.call('cabinets', 'fit' => 4, 'spills_onto' => 'none', 'misses' => 'the cabinet above the microwave')).to eq(3)
      # A clear spill onto something lower still turns it down.
      expect(fit.call('countertop', 'fit' => 4, 'spills_onto' => 'cabinets', 'spill_size' => 'clear')).to eq(3)
      expect(fit.call('accent wall', 'fit' => 4, 'walls' => 3)).to eq(2)
      expect(fit.call('accent wall', 'fit' => 5, 'walls' => 1)).to eq(5)
      # Stools in front of an island: the drawing leaves furniture as it is.
      expect(fit.call('cabinets', 'fit' => 3, 'spills_onto' => 'furniture or decor', 'spill_size' => 'clear', 'misses' => 'none')).to eq(4)
    end

    it 'leaves a surface whose outline Claude turned down for review, not another paid try' do
      turned_down = TruebuildSurfaceMask.create!(source_url: 'https://x/k.jpg', surface: 'cabinets', version: Truebuild::Trueview::Surfaces::VERSION,
                                                 status: 'done', coverage: 0, mask_url: 'https://b/m.png', error: 'It took the counter edge.',
                                                 updated_at: 1.hour.ago, usage: { 'attempts' => [{ 'present' => true, 'fit' => 3 }] })
      expect(Truebuild::Trueview::Surfaces.retry_due?(turned_down)).to be(false)
      expect(Truebuild::Trueview::Surfaces).not_to receive(:find!)
      expect(Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', 'bytes', 'Cabinets')).to eq(turned_down)
      expect(Truebuild::Trueview::OutlineReview.waiting).to eq([turned_down])
    end

    it "Leola's sample house: a turned-down outline leaves its drawings waiting, not 'Not in this photo'" do
      # The check found the shutters (present) and scored the outline 3 for
      # one missed pair. Settled as "Not in this photo", all seven shutter
      # colors were never drawn by any later run.
      TruebuildSurfaceMask.create!(source_url: 'https://x/kitchen.jpg', surface: 'cabinets', version: Truebuild::Trueview::Surfaces::VERSION,
                                   status: 'done', coverage: 0, mask_url: 'https://b/m.png', error: 'Missed the center pair.',
                                   usage: { 'attempts' => [{ 'present' => true, 'fit' => 3 }] })
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'failed', cost_usd: 0)
      expect(render.error).to start_with('Not drawn: outline waiting for review')
    end

    it 'still skips a surface a reviewer said is not worth drawing' do
      TruebuildSurfaceMask.create!(source_url: 'https://x/kitchen.jpg', surface: 'cabinets', version: Truebuild::Trueview::Surfaces::VERSION,
                                   status: 'done', coverage: 0, mask_url: 'https://b/m.png',
                                   usage: { 'attempts' => [{ 'present' => true, 'fit' => 2 }], 'review' => { 'action' => 'none' } })
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'skipped', error: 'Not in this photo')
    end

    it 'lets one job outline a surface again while the others skip it' do
      due = TruebuildSurfaceMask.create!(source_url: 'https://x/k.jpg', surface: 'cabinets', version: Truebuild::Trueview::Surfaces::VERSION,
                                         status: 'done', coverage: 0, mask_url: 'https://b/m.png', updated_at: 1.hour.ago,
                                         usage: { 'attempts' => [{ 'present' => true, 'fit' => 3 }] })
      stale = TruebuildSurfaceMask.find(due.id)
      expect(Truebuild::Trueview::Surfaces.claim(due)).to be(true)
      expect(Truebuild::Trueview::Surfaces.claim(stale)).to be(false)
    end

    it 'keeps a thin surface that covers little of the photo' do
      posts = TruebuildSurfaceMask.new(surface: 'corner posts', status: 'done', mask_url: 'https://b/m.png', coverage: 0.0009)
      wall = TruebuildSurfaceMask.new(surface: 'accent wall', status: 'done', mask_url: 'https://b/m.png', coverage: 0.0009)
      expect(posts.present?).to be(true)
      expect(wall.present?).to be(false)
    end

    it 'never cuts a layer, grown edge included, onto a surface that outranks it' do
      outline = (Vips::Image.black(300, 200) + 0).draw_rect(255, 0, 0, 150, 200, fill: true).cast(:uchar)
      blocked = (Vips::Image.black(300, 200) + 0).draw_rect(255, 150, 0, 150, 200, fill: true).cast(:uchar)
      drawn = png((photo + 60).cast(:uchar))
      free = Truebuild::Trueview::Layer.build(photo.jpegsave_buffer, drawn, mask: outline)
      held = Truebuild::Trueview::Layer.build(photo.jpegsave_buffer, drawn, mask: outline, blocked: blocked)
      expect(free[:coverage]).to be > 0.5 # grown past its own edge
      expect(held[:coverage]).to be_within(0.001).of(0.5)
      alpha = Vips::Image.new_from_buffer(held[:bytes], '').extract_band(3)
      expect(alpha.crop(150, 0, 150, 200).max).to eq(0)
    end

    it 'The Delilah: a pulls layer is the whole cabinets as drawn, like any cabinet finish' do
      # Cut to the pulls alone (2026-12-04) they never lined up with another
      # color's pulls; the designer shows a cabinet color over them instead.
      outline = (Vips::Image.black(300, 200) + 0).draw_rect(255, 0, 0, 200, 200, fill: true).cast(:uchar)
      base = (Vips::Image.black(300, 200, bands: 3) + 40).cast(:uchar)
      drawn = base.draw_rect([220, 180, 60], 50, 50, 6, 40, fill: true)
      layer = Truebuild::Trueview::Layer.build(base.jpegsave_buffer, png(drawn), mask: outline)
      expect(layer[:coverage]).to be > 0.6
    end

    it 'skips a surface the photo does not show, without paying for a finish drawing' do
      paints(photo)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'skipped', error: 'Not in this photo')
      expect(Truebuild::Trueview::Providers::Gemini).to have_received(:edit).once
    end

    it 'keeps only the drawing inside the outline, whatever else the model changed' do
      paints(painted)
      allow(Truebuild::Trueview).to receive(:fetch_source).and_call_original
      allow(Truebuild::Trueview).to receive(:fetch_source) do |url|
        url.include?('masks/') ? { bytes: @stored_mask, mime: 'image/png' } : { bytes: photo.jpegsave_buffer, mime: 'image/jpeg' }
      end
      allow(Truebuild::Trueview).to receive(:store_bytes) { |b, _m, key| @stored_mask = b; "https://b/#{key}" }
      Truebuild::Trueview.perform!(render)
      expect(render.reload.status).to eq('done')
      expect(render.mask_coverage.to_f).to be_within(0.01).of(0.25)
    end

    it 'falls back to the change cut when outlining fails, and tries again later' do
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit).and_raise(Truebuild::Trueview::Error, 'Gemini 503')
      mask = Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Cabinets')
      expect(mask).to have_attributes(status: 'failed', error: 'Gemini 503')
      expect(mask.present?).to be(false)
      mask.update_columns(updated_at: 1.hour.ago)
      paints(painted)
      expect(Truebuild::Trueview::Surfaces.mask_for('https://x/k.jpg', photo.jpegsave_buffer, 'Cabinets').status).to eq('done')
    end
  end

  describe 'layer check' do
    before { allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(nil) }

    def draws(n_scores)
      scores = n_scores.dup
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit)
        .and_return(bytes: png((photo + 50).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        # A 4's second look agrees; the first look's scores drive these specs.
        next { input: { 'acceptable' => true }, input_tokens: 0, output_tokens: 0 } if tool[:name] == 'find_defects'

        expect(tool[:name]).to eq('judge_layer')
        { input: { 'score' => scores.shift, 'note' => 'The porch wall kept the old siding.' }, input_tokens: 2500, output_tokens: 40 }
      end
    end

    it 'shows a layer that passes' do
      draws([5])
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'done')
      expect(render.usage['check']).to include('score' => 5, 'ok' => true)
    end

    it "draws once more with the check's note, and shows it if that passes" do
      draws([3, 4])
      prompts = []
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) do |_s, _src, prompt, **|
        prompts << prompt
        { bytes: png((photo + 50).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 } }
      end
      Truebuild::Trueview.perform!(render)
      expect(prompts.last).to end_with('A check of the last drawing found: The porch wall kept the old siding. Fix that.')
      expect(render.reload.status).to eq('done')
    end

    it 'keeps a layer that fails twice for review, hidden from buyers' do
      draws([2, 3])
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'rejected', error: 'Hidden: The porch wall kept the old siding.')
      expect(render.layer_url).to be_present
    end

    it "checks the layer against the factory's sample, so a wrong color fails" do
      mfr = Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home')
      swatch = CatalogSwatch.create!(manufacturer: mfr, set_name: 'Cabinets', name: 'Destin White', hex: '#f2f0ea', image_url: 'https://b/destin.jpg')
      render.update!(usage: { 'swatch_ids' => [swatch.id] })
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit)
        .and_return(bytes: png((photo + 50).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
      asked = []
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |content:, **|
        asked << content
        { input: { 'score' => 2, 'note' => 'The cabinets are cream, the sample is bright white.' }, input_tokens: 3000, output_tokens: 40 }
      end
      Truebuild::Trueview.perform!(render)
      expect(asked.first.count { |c| c[:type] == 'image' }).to eq(3)
      expect(asked.first.map { |c| c[:text] }.join).to include("factory's own sample of Destin White (measured average color #f2f0ea)", 'score 2')
      expect(render.reload).to have_attributes(status: 'rejected', error: 'Hidden: The cabinets are cream, the sample is bright white.')
    end

    it 'draws nothing for a surface whose outline failed, rather than cut it by what changed' do
      failed = TruebuildSurfaceMask.new(status: 'failed', error: 'outline scored 2')
      allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(failed)
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'failed', cost_usd: 0)
      expect(render.error).to start_with('Not drawn: no outline yet')
    end

    it 'tells the check that an added or doubled pull is wrong' do
      draws([5])
      asked = []
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |content:, **|
        asked << content.map { |c| c[:text] }.join
        { input: { 'score' => 5 }, input_tokens: 1, output_tokens: 1 }
      end
      Truebuild::Trueview.perform!(render)
      expect(asked.first).to include('a second pull or knob on a door')
      expect(Truebuild::Trueview.prompt(room: 'bath', selection: [{ 'surface' => 'Cabinets', 'value' => 'Timberwolf' }]))
        .to include('never add hardware')
    end

    it "keeps plain drawer fronts plain, and a two tone wall's colors where they are (Cavco Phoenix run 79)" do
      cabinets = Truebuild::Trueview.prompt(room: 'bath', selection: [{ 'surface' => 'Cabinets', 'value' => 'Cimarron' }])
      expect(cabinets).to include('with no pull in the photo stays plain', 'open a closed door into a shelf')
      style = Truebuild::Trueview.prompt(room: 'exterior', selection: [{ 'surface' => 'Wall Style', 'value' => 'Full Lap' }])
      expect(style).to include('the line where the two colors meet stays at the same height')
    end

    it "keeps an open shelf open and a flat island back flat (Lewistown Gem's shelf above the refrigerator drawn with doors)" do
      prompt = Truebuild::Trueview.prompt(room: 'kitchen', selection: [{ 'surface' => 'Kitchen Cabinets', 'value' => 'Onyx Black' }])
      expect(prompt).to include('An open shelf with no doors (often above the refrigerator) stays open')
      expect(prompt).to include('never add doors, drawers or a cabinet box')
    end

    it 'Lewistown run 46: changes an island in the cabinets\' own dark wood with them (nine drawings kept it as it was)' do
      prompt = Truebuild::Trueview.prompt(room: 'kitchen', selection: [{ 'surface' => 'Kitchen Cabinets', 'value' => 'Evergreen' }])
      expect(prompt).to include('An island base in the same finish as the other cabinets', 'its front, its ends and its flat back all take the new finish')
      expect(prompt).to include('Only in a two tone kitchen, where the island base is clearly a different color')
    end

    it 'tries the larger model last, told everything the checks found, before holding a layer back' do
      models = []
      prompts = []
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) do |spec, _src, prompt, **|
        models << spec[:model]
        prompts << prompt
        { bytes: png((photo + 50).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 } }
      end
      notes = ['Edges kept the old color.', 'The island base is unchanged.', nil]
      scores = [2, 3, 5]
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do
        { input: { 'score' => scores.shift, 'note' => notes.shift }, input_tokens: 1, output_tokens: 1 }
      end
      Truebuild::Trueview.perform!(render)
      expect(models).to eq(['gemini-3.1-flash-lite-image', 'gemini-3.1-flash-lite-image', 'gemini-3.1-flash-image'])
      expect(prompts.last).to end_with('Checks of the earlier drawings found: Edges kept the old color. The island base is unchanged. Fix all of that.')
      expect(render.reload).to have_attributes(status: 'done')
      expect(render.usage['escalated']).to be(true)
    end

    it 'takes a second, skeptical look at a 4, and holds the layer back if that finds a defect' do
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit)
        .and_return(bytes: png((photo + 50).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
      tools = []
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        tools << tool[:name]
        input = if tool[:name] == 'find_defects'
                  { 'acceptable' => false, 'spilled_onto' => 'The backsplash took the wall color.', 'old_finish_left' => 'none' }
                else
                  { 'score' => 4, 'note' => 'Small flaws.' }
                end
        { input: input, input_tokens: 1000, output_tokens: 50 }
      end
      verdict = Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, png((photo + 50).cast(:uchar)), surface: 'Accent wall', value: 'Dogwood Harvest')
      expect(tools).to eq(%w[judge_layer find_defects])
      expect(verdict).to include('ok' => false, 'score' => 4, 'note' => 'The backsplash took the wall color.')
      expect(verdict['cost_usd']).to be > 0.003
    end

    it 'trusts a 5, and a 4 the second look accepts, without asking twice' do
      calls = Hash.new(0)
      answers = { 'judge_layer' => [{ 'score' => 5 }, { 'score' => 4 }], 'find_defects' => [{ 'acceptable' => true }] }
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        calls[tool[:name]] += 1
        { input: answers[tool[:name]].shift, input_tokens: 1, output_tokens: 1 }
      end
      layer = png((photo + 50).cast(:uchar))
      expect(Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, layer, surface: 'Siding', value: 'Clay')['ok']).to be(true)
      expect(calls).to eq('judge_layer' => 1)
      expect(Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, layer, surface: 'Siding', value: 'Clay')['ok']).to be(true)
      expect(calls).to eq('judge_layer' => 2, 'find_defects' => 1)
    end

    it 'asks again about a drawing held back only for a mirror reflection or gable cladding, and nothing else' do
      calls = Hash.new(0)
      answers = { 'judge_layer' => [{ 'score' => 3, 'note' => 'The cabinet reflected in the mirror kept its old color.' },
                                    { 'score' => 3, 'note' => 'The cabinet reflected in the mirror kept its old color.' },
                                    { 'score' => 2, 'note' => 'The countertop edge kept its old color.' }],
                  'reconsider' => [{ 'acceptable' => true, 'other_defect' => 'none' },
                                   { 'acceptable' => false, 'other_defect' => 'The door fronts are streaked.' }] }
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, **|
        calls[tool[:name]] += 1
        { input: answers[tool[:name]].shift, input_tokens: 1, output_tokens: 1 }
      end
      layer = png((photo + 50).cast(:uchar))
      judge = -> { Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, layer, surface: 'Cabinets', value: 'Destin White') }
      expect(judge.call).to include('ok' => true, 'reconsidered' => include('acceptable' => true))
      expect(judge.call).to include('ok' => false, 'note' => 'The door fronts are streaked.')
      expect(judge.call).to include('ok' => false, 'note' => 'The countertop edge kept its old color.')
      expect(calls).to eq('judge_layer' => 3, 'reconsider' => 2)
    end

    it "tells the drawing what an abbreviated fridge looks like, and checks only its finish" do
      prompt = Truebuild::Trueview.prompt(room: 'kitchen', selection: [{ 'surface' => 'Refrigerator', 'value' => '21 CF Stnls SxS Refer w/ice IPO 18.2CF' }])
      expect(prompt).to include('which is stainless steel side-by-side refrigerator')
      # French door and side-by-side are taken for each other; a top-freezer is not.
      expect(Truebuild::Trueview::LayerCheck.scope('Refrigerator', '21 CF Stnls SxS Refer w/ice IPO 18.2CF'))
        .to include('it must show stainless steel refrigerator', 'A different finish is clearly wrong: score 2.',
                    'A French door and a side-by-side refrigerator are both correct')
    end

    it 'Lewistown run 46 (Apatite 44): holds a bath floor that drew a second toilet, which every look passed' do
      counts = []
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call) do |tool:, content:, **|
        case tool[:name]
        when 'judge_layer' then { input: { 'score' => 5, 'note' => 'Nothing spilled or added.' }, input_tokens: 1, output_tokens: 1 }
        when 'count_fixtures'
          counts << content.first
          # The photo, then the drawing: one toilet, then a toilet with two bowls.
          bowls = counts.size.odd? ? 1 : 2
          { input: { 'toilets' => 1, 'bowls' => bowls, 'sinks' => 0, 'tubs' => 1, 'doubled' => bowls > 1, 'odd' => 'two bowls' },
            input_tokens: 1, output_tokens: 1 }
        end
      end
      layer = png((photo + 50).cast(:uchar))
      verdict = Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, layer, surface: 'Flooring', value: 'CS025 Farmhouse Timber')
      expect(verdict).to include('ok' => false, 'score' => 2, 'note' => 'Bowl added: the drawing has more on the floor than the photo.')
      # A sink or tub counted differently in the two crops holds nothing: 15 of 23 false holds on 587 floors.
      expect(Truebuild::Trueview::LayerCheck::HOLDS).to eq(%w[toilets bowls])
      # Each picture is counted on its own, cut to what the drawing changed.
      expect(counts.size).to eq(2)
      expect(counts).to all(include(type: 'image'))
      # Other surfaces are not counted.
      expect(Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, layer, surface: 'Siding', value: 'Clay')['ok']).to be(true)
    end

    it 'counts fixtures only where the drawing changed, and not at all when it changed nothing' do
      lc = Truebuild::Trueview::LayerCheck
      img = Vips::Image.black(200, 100, bands: 3).add(120).cast(:uchar).copy(interpretation: :srgb)
      expect(lc.changed_box(img, img)).to be_nil
      drawn = img.draw_rect([30, 30, 30], 100, 80, 40, 20, fill: true)
      x, y, w, h = lc.changed_box(img, drawn)
      expect(x).to be < 100
      expect(y).to be < 80
      expect(x + w).to be <= 200
      expect(y + h).to be <= 100
    end

    it 'Lewistown 65f79712: the floor outline and drawing leave a shower pan out of the floor' do
      expect(Truebuild::Trueview::Surfaces.describe('Flooring')).to include('The floor of a shower (its pan or base')
      # Sapphire XL 8f4bf386: the outline covered the toilet and the tub front, and drawings doubled the toilet.
      expect(Truebuild::Trueview::Surfaces.describe('Flooring')).to include('a toilet (its bowl, base and tank), the front of a tub and its step')
      prompt = Truebuild::Trueview.prompt(room: 'bathroom', selection: [{ 'surface' => 'Flooring', 'value' => 'LX392' }])
      expect(prompt).to include('never the floor of a shower', 'no toilet, fixture or object that is not in the photo')
    end

    it 'Lewistown run 46: the check counts an island left in the old shared finish as a flaw' do
      expect(Truebuild::Trueview::LayerCheck.scope('Kitchen Cabinets', 'Evergreen'))
        .to include('same finish as the other cabinets in the photo changes with them', 'one left in the old finish is a flaw')
    end

    it 'shows the layer when the check itself cannot run' do
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit)
        .and_return(bytes: png((photo + 50).cast(:uchar)), mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call).and_raise(Catalog::PriceBooks::ClaudeClient::Error, 'out of credits')
      Truebuild::Trueview.perform!(render)
      expect(render.reload.status).to eq('done')
      expect(render.usage.dig('check', 'note')).to start_with('Not checked')
    end
  end

  describe 'framing' do
    before do
      allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(nil)
      # The layer check passes; without this it calls Claude for real wherever a key is set.
      allow(Catalog::PriceBooks::ClaudeClient).to receive(:call).and_return(input: { 'score' => 5 }, input_tokens: 0, output_tokens: 0)
    end

    it 'asks for the photo shape and draws again when the model reframes, paying for both' do
      tall = png(Vips::Image.black(100, 300, bands: 3) + 90)
      wide = png((photo + 30).cast(:uchar))
      calls = 0
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit) do |*_, aspect:, **|
        expect(aspect).to eq(1.5)
        calls += 1
        { bytes: calls == 1 ? tall : wide, mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 } }
      end
      Truebuild::Trueview.perform!(render)
      expect(render.reload.status).to eq('done')
      expect(render.cost_usd.to_f).to eq(0.06) # two drawings at 1,000 tokens x $30/M
    end

    it 'gives up after two reframed drawings' do
      tall = png(Vips::Image.black(100, 300, bands: 3) + 90)
      allow(Truebuild::Trueview::Providers::Gemini).to receive(:edit)
        .and_return(bytes: tall, mime: 'image/png', usage: { 'prompt_tokens' => 0, 'output_tokens' => 1000 })
      Truebuild::Trueview.perform!(render)
      expect(render.reload).to have_attributes(status: 'failed', error: "The model changed the photo's framing 2 times")
    end
  end

  it 'picks the closest aspect Gemini offers' do
    allow(Truebuild::Trueview::Providers::Gemini).to receive(:resolve) { |m| m }
    allow(Truebuild::Trueview::Providers::Gemini).to receive(:headers).and_return({})
    sent = nil
    allow(HTTParty).to receive(:post) { |_url, opts| sent = JSON.parse(opts[:body]); double(code: 500, parsed_response: {}, body: 'x') }
    expect do
      Truebuild::Trueview::Providers::Gemini.edit({ model: 'm', size: nil }, { bytes: 'x', mime: 'image/jpeg' }, 'p', aspect: 1600 / 1069.0)
    end.to raise_error(Truebuild::Trueview::Error)
    expect(sent.dig('generationConfig', 'imageConfig', 'aspectRatio')).to eq('3:2')
  end

  it 'fetches a photo whose address has spaces in it' do
    url = 'https://s7d9.scene7.com/is/image/championhomes/Aspire 3272H32186 Master Bath'
    expect(HTTParty).to receive(:get).with("#{url.gsub(' ', '%20')}?wid=1600&fmt=jpeg&qlt=90", timeout: 30)
                                     .and_return(instance_double(HTTParty::Response, code: 200, body: 'x', headers: {}))
    RSpec::Mocks.space.proxy_for(Truebuild::Trueview).reset
    expect(Truebuild::Trueview.fetch_source(url)[:bytes]).to eq('x')
  end

  # Run 79 (2026-12-18), the Cavco Phoenix accents for Best Buy.
  describe "Best Buy's Cavco Phoenix gable accents" do
    def prompt_for(surface, value) = Truebuild::Trueview.prompt(room: 'exterior', selection: [{ 'surface' => surface, 'value' => value }])

    it 'covers every accent section outside, and stays one wall in a room' do
      expect(prompt_for('Gable Accent', 'Greener Pastures')).to include('every section of the main house', 'porch bump outs')
      expect(prompt_for('Gable Accent', 'Greener Pastures')).not_to include('ONE wall only')
      expect(prompt_for('Accent wall', 'Jurupa')).to include('ONE wall only')
    end

    it 'paints a color named for a material instead of drawing the material' do
      ['Gable Accent', 'Siding'].each do |surface|
        expect(prompt_for(surface, 'Reclaimed Wood')).to include('only the name of a color, never a material')
      end
      expect(prompt_for('Flooring', 'Westwood')).not_to include('never a material')
    end
  end
end

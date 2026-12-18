# frozen_string_literal: true

require 'rails_helper'

# Cavco Phoenix for Best Buy (Tom, 2026-12-18: "Add roofs and walls"): wall
# styles and metal roofs are drawn, and every paint color on every wall style.
RSpec.describe Truebuild::Trueview::WallStyles do
  let(:tv) { Truebuild::Trueview }
  let(:mfr) { Manufacturer.create!(name: "Cavco #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:factory) { mfr.factories.create!(name: 'Phoenix', code: "PHX#{SecureRandom.hex(2)}") }
  let(:photo) { 'https://x/house.jpg' }
  let(:variant) do
    plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Rise', name: 'Rise 28583R', slug: "rise-#{SecureRandom.hex(2)}")
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2858H32R01', width_ft: 28, length_ft: 58,
                               media: { 'photos' => [{ 'url' => photo, 'room' => 'exterior' }] })
  end
  let(:run) do
    TruebuildFactoryRun.create!(manufacturer: mfr, budget_usd: 5, variant_ids: [variant.id], mode: 'batch', status: 'running',
                                progress: { 'models_queued' => 1, 'checks' => 'session' })
  end
  let(:files) { {} }
  # Body on the left 120 columns, the accent section on the next 60, sky on the rest.
  let(:house) { gray(150) }
  let(:body_mask) { box(0, 0, 120, 100) }
  let(:accent_mask) { box(120, 0, 60, 100) }

  def gray(v) = (Vips::Image.black(200, 100, bands: 3) + [v, v, v]).cast(:uchar).copy(interpretation: :srgb)
  def box(x, y, w, h) = (Vips::Image.black(200, 100) + 0).draw_rect(255, x, y, w, h, fill: true).cast(:uchar)

  def mask!(surface, image)
    url = "https://b/#{surface.parameterize}.png"
    files[url] = image.pngsave_buffer
    TruebuildSurfaceMask.create!(source_url: photo, surface: surface, version: tv::Surfaces::VERSION, status: 'done', mask_url: url,
                                 coverage: 0.3, usage: {})
  end

  def single(surface, value, hex: nil, layer: nil)
    selection = [{ 'surface' => surface, 'value' => value }]
    swatch = hex && CatalogSwatch.create!(manufacturer: mfr, set_name: surface, name: value, hex: hex, image_url: 'https://b/s.jpg')
    url = "https://b/#{surface}-#{value}.webp".tr(' ', '-')
    files[url] = layer if layer
    TruebuildRender.create!(catalog_plan_variant: variant, room: 'exterior', source_url: photo, purpose: 'layer', selection: selection,
                            selection_key: TruebuildRender.key_for(selection), model_key: 'nb2-lite', provider: 'gemini', model: 'm', prompt: 'p',
                            status: 'done', layer_url: url, usage: { 'factory_run_id' => run.id, 'mask_version' => tv::Layer::VERSION,
                                                                     'swatch_ids' => [swatch&.id].compact })
  end

  before do
    files[photo] = house.pngsave_buffer
    allow(tv).to receive(:fetch_source) { |url| { bytes: files.fetch(url), mime: 'image/png' } }
    allow(tv).to receive(:store_bytes) { |bytes, _mime, key| files["https://b/#{key}"] = bytes; "https://b/#{key}" }
    allow(tv).to receive(:store) { |r, bytes, _mime, suffix: nil| "https://b/#{r.id}-#{suffix}".tap { |u| files[u] = bytes } }
  end

  it 'joins the body and accent outlines without painting one, and again only when one changed' do
    siding = mask!('siding', body_mask)
    mask!('gable cladding', accent_mask)
    expect(tv::Surfaces).not_to receive(:find!)
    joined = tv::Surfaces.mask_for(photo, files[photo], 'Wall Style')
    expect(joined.surface).to eq('wall style')
    expect(joined.coverage.to_f).to be_within(0.01).of(0.9)
    expect(tv::Surfaces.mask_for(photo, files[photo], 'Wall Style').updated_at).to eq(joined.updated_at)
    expect(tv.blocked_image(joined, files[photo])).to be_nil # the accent is part of it, not kept out

    siding.update!(updated_at: 1.hour.from_now)
    expect { tv::Surfaces.mask_for(photo, files[photo], 'Wall Style') }.not_to change(TruebuildSurfaceMask, :count)
  end

  it 'lays the lightest and darkest body color first, then every paint once both pass' do
    mask!('siding', body_mask)
    mask!('gable cladding', accent_mask)
    styled = tv::Layer.build(files[photo], gray(110).pngsave_buffer, mask: box(0, 0, 180, 100))[:bytes]
    single('Wall Style', 'Full Lap', layer: styled)
    single('Siding', 'White', hex: '#f0f0f0')
    single('Siding', 'Blue', hex: '#57697d')
    single('Siding', 'Black', hex: '#202020')
    single('Gable Accent', 'Red', hex: '#a03020')

    expect(described_class.queue_for_run!(run)).to eq(2)
    probes = run.renders.where('jsonb_array_length(selection) = 2').order(:id).to_a
    expect(probes.map { |r| r.selection.first['value'] }).to contain_exactly('White', 'Black')
    expect(described_class.queue_for_run!(run)).to eq(0) # waiting on those

    tv.perform!(probes.first) # lays both
    expect(probes.map { |r| r.reload.usage.dig('awaiting_check', 'kind') }).to eq(%w[style style])
    asked = tv::SessionChecks.pending(run)
    expect(asked.first[:photo_url]).to end_with('styled') # judged against the styled walls, not the photo's
    expect(asked.first[:rubric]).to include('laid from the sample by arithmetic')

    allow(tv::FactoryRun).to receive(:drawing_finished!)
    tv::SessionChecks.apply!(probes.first, { 'score' => 5 })
    expect(described_class.queue_for_run!(run)).to eq(0)
    tv::SessionChecks.apply!(probes.last.reload, { 'score' => 4 })
    expect(described_class.queue_for_run!(run)).to eq(2)

    rest = run.renders.where(status: 'queued').order(:id).to_a
    tv.perform!(rest.first)
    expect(rest.map { |r| r.reload.status }.uniq).to eq(['done'])
    red = rest.find { |r| r.selection.first['value'] == 'Red' }
    layer = Vips::Image.new_from_buffer(files[red.layer_url], '')
    expect(layer.getpoint(150, 50).last).to be > 250 # on the accent section
    expect(layer.getpoint(50, 50).last).to eq(0)     # and not on the body
    expect(described_class.queue_for_run!(run)).to eq(0)
  end

  it 'hides a style whose lightest or darkest color fails, rather than drawing it again' do
    mask!('siding', body_mask)
    mask!('gable cladding', Vips::Image.black(200, 100).cast(:uchar)).update!(coverage: 0)
    single('Wall Style', 'Full Lap', layer: tv::Layer.build(files[photo], gray(110).pngsave_buffer, mask: body_mask)[:bytes])
    single('Siding', 'White', hex: '#f0f0f0')
    single('Siding', 'Black', hex: '#202020')
    described_class.queue_for_run!(run)
    probes = run.renders.where('jsonb_array_length(selection) = 2').order(:id).to_a
    tv.perform!(probes.first)
    allow(tv::FactoryRun).to receive(:drawing_finished!)
    tv::SessionChecks.apply!(probes.first.reload, { 'score' => 2, 'note' => 'streaks' })
    tv::SessionChecks.apply!(probes.last.reload, { 'score' => 5 })
    expect(probes.first.reload.status).to eq('rejected')
    expect(described_class.queue_for_run!(run)).to eq(0)
  end

  it 'steps in from a color that failed and lays what is between the two that passed (Phoenix: Sealskin over cream walls)' do
    mask!('siding', body_mask)
    mask!('gable cladding', accent_mask)
    single('Wall Style', 'Full Lap', layer: tv::Layer.build(files[photo], gray(110).pngsave_buffer, mask: box(0, 0, 180, 100))[:bytes])
    { 'Black' => '#202020', 'Slate' => '#505050', 'Clay' => '#808080', 'Sand' => '#b0b0b0', 'White' => '#f0f0f0' }.each { |n, h| single('Siding', n, hex: h) }
    single('Gable Accent', 'Ink', hex: '#101010')
    single('Gable Accent', 'Stone', hex: '#909090')
    allow(tv::FactoryRun).to receive(:drawing_finished!)
    judge = lambda do |name, score|
      row = run.renders.where('jsonb_array_length(selection) = 2').detect { |r| r.selection.first['value'] == name }
      tv.perform!(row) if row.status == 'queued'
      tv::SessionChecks.apply!(row.reload, { 'score' => score, 'note' => 'a pale ragged rim' })
    end

    expect(described_class.queue_for_run!(run)).to eq(2)
    judge.call('Black', 3)
    judge.call('White', 5)
    expect(described_class.queue_for_run!(run)).to eq(1) # Slate, in Black's place
    judge.call('Slate', 4)
    expect(described_class.queue_for_run!(run)).to eq(3)
    expect(run.renders.where(status: 'queued').map { |r| r.selection.first['value'] }).to contain_exactly('Clay', 'Sand', 'Stone') # not Ink
  end

  it "asks for a metal roof and each wall style by its look, and never tints or touches one up" do
    expect(tv::Surfaces.category('Metal Roof')).to eq('shingles') # the same roof, one outline
    expect(tv::Buyer.shows_in?('Metal Roof', 'exterior') && tv::Buyer.shows_in?('Wall Style', 'exterior')).to be(true)
    expect(tv::LayerCheck.scope('Metal Roof', 'Polar White')).to include('standing seam').and(satisfy { |t| !t.include?('asphalt') })
    expect(tv.prompt(room: 'exterior', selection: [{ 'surface' => 'Wall Style', 'value' => 'Full Lap' }])).to include('keeps the exact color', 'overlapping boards')
    looks = ['Hardboard', 'Full Lap', 'Hardboard with Lap', 'Board and Batten with Lap'].map { |v| tv::OptionLook.describe('Wall Style', v) }
    expect(looks.compact.uniq.size).to eq(4)
    expect(tv::OptionLook.describe('Roof Shingles', 'Amber')).to be_nil

    swatch = CatalogSwatch.create!(manufacturer: mfr, set_name: 'Metal Roof', name: 'Polar White', hex: '#eeeeee', image_url: 'https://b/s.jpg')
    expect(tv::Tint.hex_for([{ 'surface' => 'Metal Roof', 'value' => 'Polar White' }], swatch.id)).to be_nil
    kept = [:drawn, :layer, { 'ok' => false }, 0.0]
    %w[Wall\ Style Metal\ Roof].each do |surface|
      expect(tv::Touchup.settle('photo', :drawn, :layer, { 'ok' => false }, instance_double(TruebuildSurfaceMask, present?: true), {},
                                surface: surface, value: 'x')).to eq(kept)
    end
  end
end

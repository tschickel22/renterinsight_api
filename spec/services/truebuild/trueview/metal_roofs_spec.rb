# frozen_string_literal: true

require 'rails_helper'

# Cavco Phoenix's two sample houses (run 78, 2026-12-18): metal roofs drawn
# color by color kept shingles over the porch, grew vents and came out washed.
# One is drawn and the other colors are laid on it.
RSpec.describe Truebuild::Trueview::MetalRoofs do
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
  let(:roof_mask) { (Vips::Image.black(200, 100) + 0).draw_rect(255, 0, 0, 200, 60, fill: true).cast(:uchar) }
  let(:plan) { [entry('Country Red', '#612720'), entry('Polar White', '#c1c8c2'), entry('Emerald Green', '#152c1f'), entry('No Sample', nil)] }

  def gray(v) = (Vips::Image.black(200, 100, bands: 3) + [v, v, v]).cast(:uchar).copy(interpretation: :srgb)

  def entry(value, hex, surface: 'Metal Roof')
    selection = [{ 'surface' => surface, 'value' => value }]
    swatch = hex && CatalogSwatch.create!(manufacturer: mfr, set_name: surface, name: value, hex: hex, image_url: 'https://b/s.jpg')
    { photo: photo, room: 'exterior', option_id: value, selection: selection, key: TruebuildRender.key_for(selection), prompt: "p #{value}",
      swatch_ids: [swatch&.id].compact }
  end

  def row(entry, status: 'done', **more)
    TruebuildRender.create!(catalog_plan_variant: variant, room: 'exterior', source_url: photo, purpose: 'layer', selection: entry[:selection],
                            selection_key: entry[:key], model_key: 'nb2-lite', provider: 'gemini', model: 'm', prompt: entry[:prompt], status: status,
                            usage: { 'factory_run_id' => run.id, 'mask_version' => tv::Layer::VERSION, 'swatch_ids' => entry[:swatch_ids] }, **more)
  end

  before do
    files[photo] = gray(90).pngsave_buffer
    allow(tv).to receive(:fetch_source) { |url| { bytes: files.fetch(url), mime: 'image/png' } }
    allow(tv).to receive(:store) { |r, bytes, _mime, suffix: nil| "https://b/#{r.id}-#{suffix}".tap { |u| files[u] = bytes } }
    allow_any_instance_of(tv::Buyer).to receive(:plan).and_return(plan)
  end

  it 'draws only the lightest color, and one whose color is not known' do
    drawn = plan.reject { |p| described_class.laid?(p, plan) }.map { |p| p[:option_id] }
    expect(drawn).to eq(['Polar White', 'No Sample'])
    allow(tv::Credits).to receive(:out?).and_return(false)
    tv::Buyer.new(nil, variant).queue_missing!(run: run)
    expect(run.renders.map { |r| r.selection.first['value'] }).to contain_exactly('Polar White', 'No Sample')
    expect(described_class.laid?(entry('Amber', '#806040', surface: 'Roof Shingles'), plan)).to be(false)
    alone = [entry('Galvalume', '#b0b0b0')]
    expect(described_class.laid?(alone.first, alone)).to be(false)
  end

  it 'lays the others once it passes, in the sample color over the whole roof, and never draws one that fails' do
    files['https://b/mask.png'] = roof_mask.pngsave_buffer
    TruebuildSurfaceMask.create!(source_url: photo, surface: 'shingles', version: tv::Surfaces::VERSION, status: 'done',
                                 mask_url: 'https://b/mask.png', coverage: 0.6, usage: {})
    files['https://b/white.webp'] = tv::Layer.build(files[photo], gray(220).pngsave_buffer, mask: roof_mask)[:bytes]
    old = row(plan[0], status: 'rejected') # drawn on its own before
    white = row(plan[1], status: 'queued')
    expect(described_class.queue_for_run!(run)).to eq(0)

    white.update!(status: 'done', layer_url: 'https://b/white.webp')
    expect(described_class.queue_for_run!(run)).to eq(2)
    expect(described_class.queue_for_run!(run)).to eq(0)
    expect(old.reload.status).to eq('superseded')

    red = run.renders.find_by(status: 'queued', selection_key: plan[0][:key])
    tv.perform!(red)
    expect(red.reload.usage.dig('awaiting_check', 'kind')).to eq('style')
    expect(red.cost_usd.to_f).to eq(0)
    layer = Vips::Image.new_from_buffer(files[red.layer_url], '')
    r, g, b, alpha = layer.getpoint(100, 30)
    expect(alpha).to be > 250
    expect([r, g, b]).to match([be_within(8).of(90), be_within(8).of(36), be_within(8).of(29)]) # #612720 at Tint's exposure
    expect(layer.getpoint(100, 90).last).to eq(0)

    allow(tv::FactoryRun).to receive(:drawing_finished!)
    tv::SessionChecks.apply!(red, { 'score' => 2, 'note' => 'streaks' })
    expect(red.reload.status).to eq('rejected')
    expect(described_class.queue_for_run!(run)).to eq(0)
  end

  it 'keeps the ribs of a white roof visible under a dark color' do
    ribbed = gray(220)
    (0...200).step(20) { |x| ribbed = ribbed.draw_rect([205, 205, 205], x, 0, 2, 60, fill: true) }
    out = Vips::Image.new_from_buffer(described_class.paint(ribbed.copy(interpretation: :srgb), roof_mask, '#152c1f'), '')
    panel = out.getpoint(110, 30)[1]
    rib = out.getpoint(101, 30)[1]
    plain = Vips::Image.new_from_buffer(tv::Tint.paint(ribbed.pngsave_buffer, roof_mask, '#152c1f')[:bytes], '')
    expect(panel - rib).to be > 2 * (plain.getpoint(110, 30)[1] - plain.getpoint(101, 30)[1])
  end
end

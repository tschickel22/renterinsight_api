# frozen_string_literal: true

require 'rails_helper'

# The Delilah (2026-12-04): a pulls drawing laid over another cabinet color
# never lined up with the photo's pulls, so Brushed Gold Bar on Eastern White
# showed black round the gold. Each cabinet color is drawn with each pull.
RSpec.describe Truebuild::Trueview::Combos do
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:factory) { mfr.factories.create!(name: 'Cordele', code: "COR#{SecureRandom.hex(2)}") }
  let(:kitchen) { 'https://x/delilah-kit-1.jpg' }
  let(:variant) do
    plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Freedom', name: 'The Delilah', slug: "delilah-#{SecureRandom.hex(2)}")
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H33301', width_ft: 28, length_ft: 56,
                               media: { 'photos' => [{ 'url' => kitchen, 'room' => 'kitchen' }] })
  end

  def drawn(surface, value, status: 'done')
    selection = [{ 'surface' => surface, 'value' => value }]
    TruebuildRender.create!(catalog_plan_variant: variant, room: 'kitchen', source_url: kitchen, purpose: 'layer', selection: selection,
                            selection_key: TruebuildRender.key_for(selection), model_key: 'nb2-lite', provider: 'gemini', model: 'm',
                            prompt: 'p', status: status, layer_url: "https://b/#{value.parameterize}.webp")
  end

  before do
    drawn('Cabinets', 'Eastern White')
    drawn('Cabinets', 'Canyon Creek')
    drawn('Cabinets', 'Black Onyx', status: 'rejected') # not shown, not drawn with pulls
    drawn('Cabinet pulls', 'Black Bar')
    drawn('Cabinet pulls', 'Brushed Gold Bar')
    drawn('Countertops', 'Calacatta')
    allow(Truebuild::Trueview::Credits).to receive(:out?).and_return(false)
  end

  it 'draws each shown cabinet color with each pull, cabinets first, once' do
    expect(described_class.missing.map { |c| [c[:cabinets]['value'], c[:pulls]['value']] })
      .to contain_exactly(['Eastern White', 'Black Bar'], ['Eastern White', 'Brushed Gold Bar'],
                          ['Canyon Creek', 'Black Bar'], ['Canyon Creek', 'Brushed Gold Bar'])

    expect { described_class.queue!([variant.id], limit: 3) }.to have_enqueued_job(TruebuildRenderJob).exactly(3).times
    row = TruebuildRender.where('jsonb_array_length(selection) = 2').first
    expect(row.selection.first['surface']).to eq('Cabinets')
    expect(Truebuild::Trueview.pulls_of(row.selection)).to be_present
    expect(row.prompt).to include(Truebuild::Trueview::SWAP_PULLS)
    expect(row.prompt).not_to include(Truebuild::Trueview::KEEP_PULLS)
    expect(described_class.missing.size).to eq(1)
  end

  it 'judges new pulls as asked for, not as added hardware' do
    scope = Truebuild::Trueview::LayerCheck.scope('Cabinets', 'Eastern White', 'Brushed Gold Bar')
    expect(scope).to include('changed too, to Brushed Gold Bar')
    expect(scope).not_to include('new hardware')
    expect(Truebuild::Trueview::LayerCheck.scope('Cabinets', 'Eastern White')).to include('new hardware')
  end

  it 'leaves a drawing with new pulls untouched: touching up would paint over them' do
    as_was = [:drawn, :layer, { 'ok' => false }, 0.0]
    mask = instance_double(TruebuildSurfaceMask, present?: true)
    expect(Truebuild::Trueview::Touchup.settle('photo', :drawn, :layer, { 'ok' => false }, mask, {},
                                               surface: 'Cabinets', value: 'Eastern White', pulls: 'Brushed Gold Bar')).to eq(as_was)
  end

  it "draws a run's combinations in its batch once its singles are done, within its budget, once" do
    run = TruebuildFactoryRun.create!(manufacturer: mfr, budget_usd: 1, variant_ids: [variant.id], mode: 'batch', status: 'running',
                                      progress: { 'models_queued' => 1, 'committed_usd' => 0.5 })
    allow(Truebuild::Trueview::FactoryRun).to receive(:rates).and_return(layer: 0.2)
    expect { expect(described_class.queue_for_run!(run)).to eq(2) }.not_to have_enqueued_job(TruebuildRenderJob) # 0.5 left: two fit
    rows = run.renders.where('jsonb_array_length(selection) = 2')
    expect(rows.pluck(:status).uniq).to eq(['queued'])
    expect(rows.first.usage).to include('batch' => true, 'combo' => true)
    expect(run.reload.progress).to include('combos_queued' => 2, 'committed_usd' => 0.9)
    expect(described_class.queue_for_run!(run)).to eq(0) # once per run
  end
end

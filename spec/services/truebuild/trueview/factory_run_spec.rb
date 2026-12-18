# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::FactoryRun do
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:topeka) { mfr.factories.create!(name: 'Topeka', code: "TOP#{SecureRandom.hex(2)}") }
  let(:decatur) { mfr.factories.create!(name: 'Decatur', code: "DEC#{SecureRandom.hex(2)}") }
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: topeka, name: 'Topeka 2026', status: 'published') }
  let(:exterior) { CatalogOptionGroup.create!(manufacturer: mfr, factory: topeka, key: 'exterior', name: 'Exterior', position: 5) }
  let(:front) { 'https://s7d9.scene7.com/is/image/championhomes/belvidere-exterior-1' }

  def model(factory, number, photos: [front])
    plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Aspire', name: 'Belvidere', slug: "belvidere-#{number}".downcase)
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: number, width_ft: 28, length_ft: 56,
                               media: { 'photos' => photos.map { |u| { 'url' => u, 'room' => 'exterior' } } }).tap do |v|
      CatalogVariantPrice.create!(price_book: book, variant: v, net_base_price: 90_000)
    end
  end

  def color(set, name)
    o = CatalogOption.create!(group: exterior, manufacturer: mfr, key: "exterior--#{set}-#{name}".parameterize, name: name,
                              kind: 'color', metadata: { 'color_set' => set })
    CatalogOptionPrice.create!(price_book: book, option: o, is_standard: true)
  end

  # The same Belvidere from two factories, with the same photos, and one with none.
  let!(:topeka_home) { model(topeka, '2856H32392') }
  let!(:decatur_home) { model(decatur, '2856H32393') }
  let!(:no_photos) { model(topeka, '2856H32394', photos: []) }

  before do
    color('Siding', 'White')
    color('Siding', 'Clay')
    color('Shutters', 'Black')
  end

  around do |ex|
    old = ENV['GEMINI_API_KEY']
    ENV['GEMINI_API_KEY'] = 'test'
    ex.run
  ensure
    ENV['GEMINI_API_KEY'] = old
  end

  let(:everything) { described_class.variants(manufacturer_id: mfr.id) }

  it 'covers every priced model, or one factory' do
    expect(everything).to eq([topeka_home, decatur_home, no_photos])
    expect(described_class.variants(manufacturer_id: mfr.id, factory_id: decatur.id)).to eq([decatur_home])
  end

  # A model with no photo of its own shows a same-series sister's exterior
  # (PhotoChoice.samples): already drawn for the sister, so it costs nothing.
  it 'counts a model two factories carry once, and nothing for a model without photos' do
    estimate = described_class.estimate(everything)
    by = estimate[:models].index_by { |m| m[:id] }
    expect(by[topeka_home.id]).to include(photos: 1, drawings: 3, shared: 0, outlines: 2)
    expect(by[decatur_home.id]).to include(photos: 1, drawings: 0, shared: 3, outlines: 0)
    expect(by[no_photos.id]).to include(drawings: 0, outlines: 0, cost_usd: 0.0)
    expect(estimate[:totals]).to include(models: 3, drawings: 3, outlines: 2, cost_usd: 0.24)
  end

  # 68 of Cavco Phoenix's 85 models have only a floor plan (2026-12-18).
  it 'Cavco Phoenix: queues the sample house for a model with no photos of its own, as the estimate counts it' do
    Setting.set('platform', nil, Truebuild::Trueview::PhotoChoice::SAMPLE_EXTERIOR_FACTORIES_SETTING, [topeka.id])
    Setting.set('platform', nil, Truebuild::Trueview::PhotoChoice::SAME_SERIES_FACTORIES_SETTING, [topeka.id])
    expect(described_class.estimate([no_photos])[:totals]).to include(drawings: 3)
    run = described_class.start!([no_photos], budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    expect(run.renders.pluck(:source_url).uniq).to eq(["#{Truebuild::Trueview::PhotoChoice::SAMPLE_EXTERIORS['multi']}?factory=#{topeka.id}"])
    expect(run.renders.count).to eq(3)
  end

  it 'queues each drawing once across factories, behind buyers, outside the daily limit for buyers' do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear # jobs other specs left in the shared test queue
    ENV['TRUEVIEW_DAILY_LIMIT'] = '0'
    run = described_class.start!(everything, budget_usd: 5, scope: { manufacturer_id: mfr.id })
    expect { TruebuildFactoryRunJob.perform_now(run.id) }.to have_enqueued_job(TruebuildRenderJob).on_queue('low').exactly(3).times
    expect(ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == TruebuildRenderJob }.map { |j| j[:priority] }.uniq)
      .to eq([described_class::PRIORITY])
    expect(run.renders.count).to eq(3)
    expect(run.renders.pluck(:catalog_plan_variant_id).uniq).to eq([topeka_home.id])

    progress = described_class.progress(run.reload)
    expect(progress).to include(phase: 'drawing', models: 3, models_queued: 3, committed_usd: 0.24)
    expect(progress[:drawings]).to include(waiting: 3)

    run.stop!
    expect(described_class.progress(run)).to include(phase: 'stopped')
    expect(run.renders.pluck(:status).uniq).to eq(['cancelled'])
  ensure
    ENV.delete('TRUEVIEW_DAILY_LIMIT')
  end

  it 'counts drawings made under an older cut as re-cuts, paying only for their check' do
    run = described_class.start!([topeka_home], budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    run.renders.update_all(status: 'done', image_url: 'https://b/d.png', layer_url: 'https://b/l.webp', usage: { 'mask_version' => 1 })
    estimate = described_class.estimate([topeka_home])
    expect(estimate[:totals]).to include(drawings: 0, recuts: 3)
    expect(estimate[:totals][:cost_usd]).to be_within(0.01).of(3 * described_class::RECUT_COST + estimate[:totals][:outlines] * estimate[:rates][:outline])
  end

  it 'says which models are on sites already and when a run last took them' do
    allow(Truebuild::ModelList).to receive(:trueview_ready).and_return(Set[topeka_home.id])
    run = described_class.start!([topeka_home], budget_usd: 5, scope: { manufacturer_id: mfr.id })
    by = described_class.estimate(everything)[:models].index_by { |m| m[:id] }
    expect(by[topeka_home.id]).to include(on_sites: true, last_run_at: run.created_at)
    expect(by[decatur_home.id]).to include(on_sites: false, last_run_at: nil)
  end

  it 'continues a stopped run where it left off, with a new budget, paying for nothing twice' do
    run = described_class.start!(everything, budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    done = run.renders.first
    done.update!(status: 'done', cost_usd: 0.04, layer_url: 'https://b/l.webp')
    run.stop!
    expect(run.renders.where(status: 'cancelled').count).to eq(2)

    expect { run.continue!(0.02) }.to raise_error(ArgumentError, /above the \$0.04 already spent/)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    run.continue!(8)
    expect(run.reload).to have_attributes(status: 'running', budget_usd: 8, stopped_at: nil)
    expect(run.renders.where(status: 'queued').count).to eq(2)
    expect(done.reload.status).to eq('done')
    jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.map { |j| j[:job] }
    expect(jobs.count(TruebuildRenderJob)).to eq(2)
    expect(jobs).to include(TruebuildFactoryRunJob)
  end

  it 'does not draw again a held drawing that will be shown when the run ends' do
    run = TruebuildFactoryRun.create!(manufacturer_id: mfr.id, budget_usd: 5, variant_ids: [], status: 'running')
    row = ->(note, score, value: 'Clay') { TruebuildRender.new(usage: { 'factory_run_id' => run.id }, selection: [{ 'surface' => 'Siding', 'value' => value }]).then { |r| [r, { 'ok' => false, 'score' => score, 'note' => note }] } }
    held = Truebuild::Trueview::HeldSummary
    expect(held.shown_anyway?(*row.call('A little warmer than the sample.', 3))).to be(true)
    expect(held.shown_anyway?(*row.call('A little warmer than the sample.', 2))).to be(false) # the wrong finish
    expect(held.shown_anyway?(*row.call('The old finish bleeds through along the edges.', 4))).to be(false) # your call
    expect(held.shown_anyway?(*row.call('Virtually identical to the original.', 4))).to be(false) # never shown
    buyer = TruebuildRender.new(usage: {}, selection: [{ 'surface' => 'Siding', 'value' => 'Clay' }])
    expect(held.shown_anyway?(buyer, { 'ok' => false, 'score' => 3, 'note' => 'warmer' })).to be(false) # a buyer's own drawing
  end

  it 'stops at its budget by what it really spent, before the next drawing starts' do
    run = described_class.start!(everything, budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    first, second, third = run.renders.order(:id).to_a
    first.update!(status: 'done', cost_usd: 5.2, layer_url: 'https://b/l.webp') # repairs and checks ran past the estimate
    expect(Truebuild::Trueview).not_to receive(:perform!)

    TruebuildRenderJob.perform_now(second.id)
    expect(run.reload.status).to eq('budget_reached')
    expect([second, third].map { |r| r.reload.status }).to eq(%w[cancelled cancelled])

    run.continue!(8)
    expect(run.renders.where(status: 'queued').count).to eq(2)
  end

  it 'counts a model with nothing drawn as nothing drawn, though two options share one drawing' do
    o = CatalogOption.create!(group: exterior, manufacturer: mfr, key: 'exterior--siding-white-again', name: 'White',
                              kind: 'color', metadata: { 'color_set' => 'Siding Upgrade' })
    CatalogOptionPrice.create!(price_book: book, option: o, is_standard: true)
    allow_any_instance_of(Truebuild::Trueview::Buyer).to receive(:plan).and_wrap_original do |m|
      plan = m.call
      plan + [plan.first.merge(option_id: o.id)] # a second option drawn as the first
    end
    by = described_class.estimate(everything)[:models].index_by { |m| m[:id] }
    expect(by[topeka_home.id]).to include(already_drawn: 0)
  end

  it "counts the outlines made for the run's photos in what it spent" do
    run = described_class.start!([topeka_home], budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    run.renders.first.update!(cost_usd: 0.05)
    TruebuildSurfaceMask.create!(source_url: front, surface: 'siding', version: Truebuild::Trueview::Surfaces::VERSION, status: 'done',
                                 mask_url: 'https://b/m.png', coverage: 0.3, usage: { 'cost_usd' => 0.07 })
    TruebuildSurfaceMask.create!(source_url: front, surface: 'shutters', version: 1, status: 'done', mask_url: 'https://b/o.png',
                                 coverage: 0.3, usage: { 'cost_usd' => 9 }, created_at: 1.day.ago) # before the run
    expect(run.spent_usd).to be_within(0.001).of(0.12)
    expect(described_class.progress(run)[:spent_usd]).to eq(0.12)
  end

  it 'stops before a model that would go over budget' do
    run = described_class.start!(everything, budget_usd: 0.1, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    expect(run.reload.status).to eq('budget_reached')
    expect(run.renders.count).to eq(0)
  end

  it 'is marked finished once nothing is left, so it no longer blocks the next run' do
    run = described_class.start!(everything, budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    run.renders.update_all(status: 'done', layer_url: 'https://b/l.webp')
    run.update_columns(updated_at: 1.hour.ago)
    expect(described_class.progress(run.reload)[:phase]).to eq('finished')
    expect(run.reload.status).to eq('finished')
  end

  it 'puts back on the queue a run whose model queuing a deploy dropped' do
    run = described_class.start!(everything, budget_usd: 5, scope: { manufacturer_id: mfr.id })
    run.update_columns(updated_at: 1.hour.ago)
    expect { described_class.progress(run) }.to have_enqueued_job(TruebuildFactoryRunJob).with(run.id)
  end

  it 'counts what was actually spent against the budget when it is more than the estimate' do
    run = described_class.start!([topeka_home], budget_usd: 0.3, scope: { manufacturer_id: mfr.id })
    TruebuildRender.create!(source_url: front, selection: [], selection_key: 'x', model_key: 'nb2-lite', provider: 'gemini', model: 'lite',
                            purpose: 'layer', status: 'done', cost_usd: 0.29, usage: { 'factory_run_id' => run.id })
    TruebuildFactoryRunJob.perform_now(run.id)
    expect(run.reload.status).to eq('budget_reached')
  end

  describe 'repair rounds' do
    let(:run) { described_class.start!(everything, budget_usd: 5, scope: { manufacturer_id: mfr.id }) }
    let(:version) { Truebuild::Trueview::Layer::VERSION }

    before do
      TruebuildFactoryRunJob.perform_now(run.id)
      run.renders.update_all(status: 'done', layer_url: 'https://b/l.webp', usage: { 'factory_run_id' => run.id, 'mask_version' => version })
    end

    def held(value, note)
      run.renders.find_by("selection->0->>'value' = ?", value)
         .update!(status: 'rejected', usage: { 'factory_run_id' => run.id, 'mask_version' => version, 'reviewer_note' => 'Paint on the trim.',
                                               'check' => { 'note' => note } })
    end

    it 'draws a held-back finish again on the larger model with every note, for two rounds' do
      held('Clay', 'The porch wall kept the old siding.')
      expect { described_class.drawing_finished!(run.reload) }.to have_enqueued_job(TruebuildFactoryRunRepairJob).with(run.id)
      expect { described_class.drawing_finished!(run.reload) }.not_to have_enqueued_job(TruebuildFactoryRunRepairJob)

      expect(described_class.repair!(run.reload)).to eq(1)
      again = run.renders.find_by(status: 'queued')
      expect(again.usage).to include('reviewer_note' => 'Paint on the trim. Also: The porch wall kept the old siding.', 'repair_round' => 1,
                                     'draw_with' => 'nb2')
      expect(again.model_key).to eq('nb2-lite')
      expect(described_class.progress(run.reload)).to include(phase: 'repairing', repair: { rounds: 1, redrawn: 1 })

      again.update!(status: 'rejected', usage: again.usage.merge('mask_version' => version, 'escalated' => true, 'check' => { 'note' => 'Still patchy.' }))
      described_class.drawing_finished!(run.reload)
      described_class.repair!(run.reload)
      last = run.renders.find_by(status: 'queued')
      expect(last.usage).to include('draw_with' => 'nb2', 'repair_round' => 2)
      expect(last.usage['reviewer_note']).to end_with('Also: Still patchy.')

      last.update!(status: 'done', layer_url: 'https://b/l2.webp', usage: last.usage.merge('mask_version' => version))
      expect { described_class.drawing_finished!(run.reload) }.not_to have_enqueued_job(TruebuildFactoryRunRepairJob)
      expect(described_class.progress(run.reload)[:phase]).to eq('finished')
    end

    # The accent instructions were fixed while run 79 drew, and its redraws
    # still carried the old ones, copied from the drawing they replaced.
    it "Cavco Phoenix run 79: a redraw is told today's wording, not the old drawing's" do
      held('Clay', 'Patchy.')
      old = run.renders.find_by(status: 'rejected')
      wording = old.prompt
      old.update!(prompt: 'An accent wall is ONE wall only.')
      described_class.repair!(run.reload)
      expect(run.renders.find_by(status: 'queued').prompt).to eq(wording)
    end

    # Lewistown run 46 (2026-12-13): "Board and Batten Siding" was renamed
    # "Gable Board and Batten" mid-run, and repair round 1 redrew three held
    # drawings of the old name.
    it 'Lewistown run 46: does not redraw a held finish the model no longer offers' do
      held('Clay', 'Patchy.')
      clay = run.renders.find_by(status: 'rejected')
      CatalogOption.find_by(name: 'Clay').update!(metadata: { 'color_set' => 'Gable Board and Batten' })
      described_class.repair!(run.reload)
      expect(clay.reload.status).to eq('cancelled')
      expect(clay.usage['cancelled_reason']).to eq('finish no longer offered')
      expect(run.renders.where(status: 'queued').where("selection->0->>'surface' = 'Siding'")).to be_empty
    end

    it 'stops repairing at the budget' do
      held('Clay', 'Patchy.')
      run.update!(budget_usd: run.renders.sum(:cost_usd).to_f + 0.01)
      expect(described_class.repair!(run.reload)).to eq(0)
      expect(run.renders.where(status: 'rejected').count).to eq(1)
    end

    # Outlined once, then a person looks (OutlineReview): retries made the
    # South Fork kitchen's outline worse, and cost each time (2026-12-04).
    it 'leaves a turned-down outline for review rather than outlining it again' do
      mask = TruebuildSurfaceMask.create!(source_url: front, surface: 'shutters', version: Truebuild::Trueview::Surfaces::VERSION,
                                          status: 'done', coverage: 0, mask_url: 'https://b/m.png', error: 'It took in the windows.',
                                          usage: { 'attempts' => [{ 'present' => true, 'fit' => 2 }] })
      expect(Truebuild::Trueview::Surfaces).not_to receive(:find!)
      described_class.repair!(run.reload)
      expect(Truebuild::Trueview::Surfaces.retry_due?(mask.reload)).to be(false)
      expect(Truebuild::Trueview::OutlineReview.waiting).to include(mask)
    end

    it 'does not finish while an outline is being redone for it' do
      TruebuildSurfaceMask.create!(source_url: front, surface: 'siding', version: Truebuild::Trueview::Surfaces::VERSION, status: 'done',
                                   coverage: 0.4, mask_url: 'https://b/m.png', usage: { 'pattern_redo' => true, 'redo_pending' => true })
      run.update_columns(progress: run.reload.progress.merge('repair_queued' => 2, 'repair_rounds' => 2))
      described_class.drawing_finished!(run.reload)
      expect(run.reload.status).to eq('running')
      expect(described_class.progress(run)[:phase]).to eq('repairing')

      TruebuildSurfaceMask.update_all(usage: {})
      described_class.drawing_finished!(run.reload)
      expect(run.reload.status).to eq('finished')
    end

    it 'counts a re-cut only for its own check, not the drawing it was cut from' do
      old = run.renders.first
      old.update_columns(cost_usd: 0.2)
      before = run.spent_usd
      TruebuildRender.create!(old.attributes.except('id', 'created_at', 'updated_at')
                                 .merge('cost_usd' => 0.21, 'usage' => old.usage.merge('recut_from' => old.id, 'inherited_usd' => 0.2)))
      expect(run.spent_usd).to be_within(0.0001).of(before + 0.01)
    end

    it 'starts again a repair round a deploy dropped' do
      run.update_columns(progress: run.reload.progress.merge('repair_queued' => 1, 'repair_rounds' => 0), updated_at: 1.hour.ago)
      expect { described_class.progress(run.reload) }.to have_enqueued_job(TruebuildFactoryRunRepairJob).with(run.id)
    end
  end

  it "reuses Claude's photo pick for a model with the same photos" do
    second = "#{front}-2"
    topeka_home.update!(media: { 'photos' => [front, second].map { |u| { 'url' => u, 'room' => 'exterior' } },
                                 'trueview_auto' => { 'exterior' => second } })
    decatur_home.update!(media: { 'photos' => [front, second].map { |u| { 'url' => u, 'room' => 'exterior' } } })
    expect(Catalog::PriceBooks::ClaudeClient).not_to receive(:call)

    Truebuild::Trueview::PhotoChoice.pick!(decatur_home)
    expect(decatur_home.reload.media.dig('trueview_auto', 'exterior')).to eq(second)
  end

  describe 'rates' do
    def layer(cost, version:, batch: false)
      TruebuildRender.create!(source_url: front, selection: [], selection_key: SecureRandom.hex(3), model_key: 'nb2-lite', provider: 'gemini',
                              model: 'lite', purpose: 'layer', status: 'done', prompt: 'x', cost_usd: cost,
                              usage: { 'mask_version' => version, 'batch' => (true if batch) }.compact)
    end

    it 'measures only drawings of the current pipeline, so old cheap ones do not make immediate look cheaper than batch' do
      v = Truebuild::Trueview::Layer::VERSION
      50.times { layer(0.03, version: v - 6) }
      50.times { layer(0.09, version: v) }
      50.times { layer(0.057, version: v - 1, batch: true) }
      expect(described_class.rates[:layer]).to eq(0.09)
      expect(described_class.rates(batch: true)[:layer]).to eq(0.057)
    end

    it 'derives an unmeasured mode from the measured one' do
      50.times { layer(0.057, version: Truebuild::Trueview::Layer::VERSION, batch: true) }
      expect(described_class.rates[:layer]).to be > 0.057
    end
  end

  it "does not count a drawing copied from another environment that names a run with the same id" do
    run = described_class.start!([topeka_home], budget_usd: 5, scope: { manufacturer_id: mfr.id })
    TruebuildRender.create!(source_url: front, selection: [], selection_key: 'x', model_key: 'nb2-lite', provider: 'gemini', model: 'lite',
                            purpose: 'layer', status: 'rejected', cost_usd: 3, usage: { 'factory_run_id' => run.id, 'copied_from' => 99 })
    expect(run.renders).to be_empty
    expect(run.spent_usd).to eq(0)
  end
end

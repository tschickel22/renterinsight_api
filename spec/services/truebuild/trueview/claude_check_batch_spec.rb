# frozen_string_literal: true

require 'rails_helper'

# Claude checks were about $180 of TrueView's $515 in the 30 days to
# 2026-12-07. A batch run's first checks now go through Anthropic's batch at
# half price, and every check caches the photo it shares with the photo's
# other finishes.
RSpec.describe Truebuild::Trueview::ClaudeCheckBatch do
  # These describe the API's checks; runs take a Claude Code session's by
  # default since 2026-12-17 (FactoryRun.check_mode).
  before { Setting.set('platform', nil, 'trueview_check_mode', 'api') }

  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'platform_admin')
  end
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:topeka) { mfr.factories.create!(name: 'Topeka', code: "TOP#{SecureRandom.hex(2)}") }
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: topeka, name: 'Topeka 2026', status: 'published') }
  let(:exterior) { CatalogOptionGroup.create!(manufacturer: mfr, factory: topeka, key: 'exterior', name: 'Exterior', position: 5) }
  let(:front) { 'https://s7d9.scene7.com/is/image/championhomes/belvidere-exterior-1' }
  let(:photo) { (Vips::Image.black(300, 200, bands: 3) + [150, 140, 130]).cast(:uchar) }
  let!(:home) do
    plan = CatalogPlan.create!(manufacturer: mfr, factory: topeka, series: 'Aspire', name: 'Belvidere', slug: "belvidere-#{SecureRandom.hex(2)}")
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32392', width_ft: 28, length_ft: 56,
                               media: { 'photos' => [{ 'url' => front, 'room' => 'exterior' }] }).tap do |v|
      CatalogVariantPrice.create!(price_book: book, variant: v, net_base_price: 90_000)
    end
  end
  let(:run_api) { Truebuild::Trueview::FactoryRun }
  let(:client) { Catalog::PriceBooks::ClaudeClient }

  def png(image) = image.cast(:uchar).pngsave_buffer

  def answer(score, tokens = {})
    { 'type' => 'succeeded',
      'message' => { 'content' => [{ 'type' => 'tool_use', 'name' => 'judge_layer', 'input' => { 'score' => score, 'note' => "scored #{score}" } }],
                     'usage' => { 'input_tokens' => 1000, 'output_tokens' => 100 }.merge(tokens) } }
  end

  around do |ex|
    old = ENV['GEMINI_API_KEY']
    ENV['GEMINI_API_KEY'] = 'test'
    ex.run
  ensure
    ENV['GEMINI_API_KEY'] = old
  end

  before do
    o = CatalogOption.create!(group: exterior, manufacturer: mfr, key: 'exterior--siding-clay', name: 'Clay',
                              kind: 'color', metadata: { 'color_set' => 'Siding' })
    CatalogOptionPrice.create!(price_book: book, option: o, is_standard: true)
    allow(Truebuild::Trueview::Surfaces).to receive(:mask_for).and_return(nil)
    allow(Truebuild::Trueview).to receive(:fetch_source) { |url| { bytes: url.include?('drawn') ? png((photo + 50).cast(:uchar)) : photo.jpegsave_buffer, mime: 'image/jpeg' } }
    allow(Truebuild::Trueview).to receive(:store) { |r, _b, _m, **o| "https://b/drawn-#{r.id}-#{o[:suffix] || 'full'}" }
    allow(described_class).to receive(:put) { |name, _bytes| "https://b/checks/#{name}.jpg" }
  end

  def drawn_render(checks: 'batch')
    run = run_api.start!([home], budget_usd: 5, scope: { manufacturer_id: mfr.id }, by: admin, batch: true)
    run.update!(progress: run.progress.merge('checks' => checks)) if checks
    TruebuildFactoryRunJob.perform_now(run.id)
    render = run.renders.first
    render.update!(status: 'running', usage: render.usage.merge('batch_model' => 'nb2-lite', 'batch_drawn' => 'https://b/drawn'))
    [run, render]
  end

  # Sends the waiting check and has Anthropic answer it.
  def batch_answers(run, result)
    sent = nil
    allow(described_class).to receive(:http) do |verb, url, body = nil|
      if verb == :post
        sent = JSON.parse(body)
        double(code: '200', body: { id: 'msgbatch_1' }.to_json)
      else
        double(code: '200', body: { processing_status: 'ended', results_url: "#{url}/results" }.to_json)
      end
    end
    expect(described_class.submit!(run)).to eq(1)
    render = run.renders.first
    allow(described_class).to receive(:each_result).and_yield('custom_id' => "r#{render.id}", 'result' => result)
    described_class.poll!(run)
    sent
  end

  it 'prices cached tokens as billed: a write at 1.25x (2x kept an hour), a read at a tenth' do
    plain = client.cost_of(input_tokens: 1000, output_tokens: 100)
    expect(plain).to eq(client.cost_usd(1000, 100))
    read = client.cost_of(input_tokens: 1000, output_tokens: 100, cache_read_tokens: 1250)
    expect(read - plain).to be_within(1e-9).of(1250 * 0.1 * 3.0 / 1e6)
    write = client.cost_of(input_tokens: 1000, output_tokens: 100, cache_write_tokens: 1250, cache_write_1h_tokens: 1250)
    expect(write - plain).to be_within(1e-9).of(1250 * 2.0 * 3.0 / 1e6)
  end

  it "marks each check's photo for caching, the part every finish of that photo shares" do
    asked = nil
    allow(client).to receive(:call) { |**req| asked = req; { input: { 'score' => 5 }, input_tokens: 0, output_tokens: 0 } }
    Truebuild::Trueview::LayerCheck.judge(photo.jpegsave_buffer, png(photo + 50), surface: 'siding', value: 'Clay')
    images = asked[:content].select { |b| b[:type] == 'image' }
    expect(images.first[:cache_control]).to eq(type: 'ephemeral')
    expect(images.last).not_to have_key(:cache_control) # the drawing differs every time
  end

  it "sends a batch run's first check by batch, the same question as an immediate check, and finishes it at half price" do
    run, render = drawn_render
    expect(client).not_to receive(:call)
    Truebuild::Trueview::Batch.check!(render)
    expect(render.reload.status).to eq('running')
    expect(render.usage['awaiting_check']).to include('via' => 'claude_batch', 'composite' => "https://b/checks/r#{render.id}-0.jpg")
    expect(Truebuild::Trueview::SessionChecks.waiting(run)).to be_empty # not a session's to check

    sent = nil
    expect { sent = batch_answers(run, answer(5, 'cache_read_input_tokens' => 1250)) }.to have_enqueued_job(TruebuildBatchDrawingJob).with(render.id)
    params = sent['requests'].first['params']
    expect(sent['requests'].first['custom_id']).to eq("r#{render.id}")
    photo_block = params['messages'][0]['content'][1]
    expect(photo_block).to eq('type' => 'image', 'source' => { 'type' => 'url', 'url' => photo_block['source']['url'] },
                              'cache_control' => { 'type' => 'ephemeral', 'ttl' => '1h' })
    question = params['messages'][0]['content'].find { |b| b['type'] == 'text' && b['text'].start_with?('The same photo') }['text']
    expect(question).to eq(Truebuild::Trueview::LayerCheck.request(nil, nil, nil, surface: 'Siding', value: 'Clay')[:content][2][:text])
    expect(params).to include('model' => AiModel.for(:vision), 'tool_choice' => { 'type' => 'tool', 'name' => 'judge_layer' })

    Truebuild::Trueview::Batch.check!(render.reload)
    render.reload
    expect(render.status).to eq('done')
    expect(render.usage['check']).to include('score' => 5, 'by' => 'batch')
    expect(render.usage.keys & %w[first_check awaiting_check check_batch]).to be_empty
    half = (client.cost_of(input_tokens: 1000, output_tokens: 100, cache_read_tokens: 1250) / 2).round(4)
    expect(render.cost_usd.to_f).to be_within(0.0001).of(half)
  end

  it 'still gives a 4 its second look, here and not in the batch' do
    run, render = drawn_render
    Truebuild::Trueview::Batch.check!(render)
    batch_answers(run, answer(4))
    second = { input: { 'old_finish_left' => 'the porch wall', 'spilled_onto' => 'none', 'added_or_changed' => 'none',
                        'color_matches_sample' => true, 'acceptable' => false, 'defect' => 'The porch wall kept the old siding.' },
               input_tokens: 0, output_tokens: 0 }
    expect(client).to receive(:call).once.and_return(second)
    Truebuild::Trueview::Batch.check!(render.reload)
    render.reload
    expect(render.usage['check']).to include('score' => 4, 'ok' => false, 'by' => 'batch')
    expect(render.usage['check']['second']).to include('acceptable' => false)
  end

  it 'sends a failed drawing to the next batch with the note, and checks the next drawing afresh' do
    run, render = drawn_render
    Truebuild::Trueview::Batch.check!(render)
    batch_answers(run, answer(2))
    expect(client).not_to receive(:call)
    Truebuild::Trueview::Batch.check!(render.reload)
    render.reload
    expect(render.status).to eq('queued')
    expect(render.usage['notes']).to eq(['scored 2'])
    expect(render.usage.keys & %w[first_check check_by awaiting_check check_batch]).to be_empty
  end

  it 'checks immediately what the batch could not answer' do
    run, render = drawn_render
    Truebuild::Trueview::Batch.check!(render)
    batch_answers(run, { 'type' => 'errored', 'error' => { 'error' => { 'message' => 'overloaded' } } })
    expect(render.reload.usage['check_by']).to eq('api')
    expect(client).to receive(:call).once.and_return(input: { 'score' => 5 }, input_tokens: 0, output_tokens: 0)
    Truebuild::Trueview::Batch.check!(render)
    expect(render.reload.status).to eq('done')
  end

  it 'leaves a run on immediate checks unless it or the platform setting asks for batch' do
    run, render = drawn_render(checks: nil)
    expect(described_class.on?(render)).to be(false)
    Setting.set('platform', nil, described_class::SETTING, true)
    expect(described_class.on?(render)).to be(true)
    run.update!(progress: run.progress.merge('checks' => 'session'))
    expect(described_class.on?(render)).to be(false)
  end
end

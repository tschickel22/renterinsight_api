# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::Segment do
  let(:photo) { Vips::Image.black(40, 30, bands: 3).copy(interpretation: :srgb).jpegsave_buffer }
  let(:square) { [{ 'label' => 'floor', 'polygon' => [[500, 0], [500, 1000], [1000, 1000], [1000, 0]] }].to_json }

  def gemini_says(text, code: 200)
    body = { 'candidates' => [{ 'content' => { 'parts' => [{ 'text' => text }] } }],
             'usageMetadata' => { 'promptTokenCount' => 1300, 'candidatesTokenCount' => 2000 } }
    instance_double(HTTParty::Response, code: code, parsed_response: body, body: body.to_json)
  end

  before do
    allow(Truebuild::Trueview::Providers::Gemini).to receive(:resolve) { |m| m }
    allow(Truebuild::Trueview::Credits).to receive(:check!)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('GEMINI_API_KEY').and_return('k')
  end

  it 'reads polygons as [y, x] points in thousandths, in any wrapping, flat lists too' do
    expect(described_class.polygons("```json\n#{square}\n```")).to eq([[[0.0, 0.5], [1.0, 0.5], [1.0, 1.0], [0.0, 1.0]]])
    expect(described_class.polygons('[{"polygon": [0, 0, 0, 1000, 1000, 500]}]').first.size).to eq(3)
    expect(described_class.polygons('no outline here')).to eq([])
    expect(described_class.polygons('[{"polygon": [[1, 2]]}]')).to eq([]) # not a shape
  end

  it 'fills the polygons into a full size mask' do
    mask = described_class.rasterize(described_class.polygons(square), 40, 30)
    expect([mask.width, mask.height]).to eq([40, 30])
    expect(mask.crop(0, 0, 40, 14).max).to eq(0)        # top half empty
    expect(mask.crop(0, 16, 40, 14).min).to eq(255)     # bottom half filled
  end

  it 'outlines from the text model and prices it from its tokens' do
    allow(HTTParty).to receive(:post).and_return(gemini_says(square))
    out = described_class.outline(photo, 40, 30, 'flooring', 'the whole floor')
    expect(out[:regions]).to eq(1)
    expect(out[:mask].avg).to be_within(10).of(127)
    expect(out[:cost_usd]).to be_within(0.0001).of((1300 * 0.5 + 2000 * 3.0) / 1e6)
  end

  describe 'in Surfaces.find!' do
    let(:magenta) { (Vips::Image.black(40, 30, bands: 3) + [255, 0, 255]).cast(:uchar).copy(interpretation: :srgb).pngsave_buffer }

    before do
      Setting.set('platform', nil, described_class::SETTING, true)
      allow(Truebuild::Trueview).to receive(:store_bytes).and_return('https://b/m.png')
    end

    it 'keeps a traced outline that passes its check, with no image model' do
      allow(HTTParty).to receive(:post).and_return(gemini_says(square))
      allow(Truebuild::Trueview::Surfaces).to receive(:check).and_return('present' => true, 'fit' => 4)
      expect(Truebuild::Trueview::Providers::Gemini).not_to receive(:edit)
      row = Truebuild::Trueview::Surfaces.find!('https://x/k.jpg', photo, 'countertop')
      expect(row).to have_attributes(status: 'done', model: described_class::MODEL)
      expect(row.usage).to include('segment_tries' => 1, 'outliner' => 'segment')
      expect(row.coverage.to_f).to be > 0.4
    end

    it 'asks the image model when tracing finds nothing or fails its check twice' do
      allow(HTTParty).to receive(:post).and_return(gemini_says('[]'), gemini_says(square))
      allow(Truebuild::Trueview::Surfaces).to receive(:check).and_return({ 'present' => true, 'fit' => 2, 'note' => 'spills' },
                                                                          { 'present' => true, 'fit' => 5 })
      expect(Truebuild::Trueview::Providers::Gemini).to receive(:edit).once.and_return(bytes: magenta, usage: {}, model: 'nb2')
      row = Truebuild::Trueview::Surfaces.find!('https://x/k.jpg', photo, 'countertop')
      expect(row.usage).to include('segment_tries' => 2, 'outliner' => 'nb2')
      expect(row.usage['attempts'].map { |a| a['by'] }).to eq(%w[segment segment nb2])
    end

    it 'leaves outlining as it was while the setting is off' do
      Setting.set('platform', nil, described_class::SETTING, false)
      allow(Truebuild::Trueview::Surfaces).to receive(:check).and_return('present' => true, 'fit' => 5)
      expect(HTTParty).not_to receive(:post)
      expect(Truebuild::Trueview::Providers::Gemini).to receive(:edit).once.and_return(bytes: magenta, usage: {}, model: 'nb2')
      row = Truebuild::Trueview::Surfaces.find!('https://x/k.jpg', photo, 'countertop')
      expect(row.usage).not_to include('segment_tries')
    end
  end
end

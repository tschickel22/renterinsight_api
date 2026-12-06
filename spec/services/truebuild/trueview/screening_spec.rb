# frozen_string_literal: true

require 'rails_helper'

# Champion, December 2026: the same photo and surface failed finish after
# finish, each drawing paid for. Twice turned down and never passed, the
# next one is not sent.
RSpec.describe Truebuild::Trueview::Screening do
  let(:photo) { 'https://x/bath-1.jpg' }

  def drawing(value, status, surface: 'Accent wall', at: Time.current, **usage)
    selection = [{ 'surface' => surface, 'value' => value }]
    TruebuildRender.create!(room: 'bath', source_url: photo, purpose: 'layer', selection: selection,
                            selection_key: TruebuildRender.key_for(selection), model_key: 'nb2-lite', provider: 'gemini', model: 'm',
                            prompt: 'p', status: status, created_at: at, usage: usage)
  end

  it 'skips a surface twice turned down and never passed on the photo, and not one that has passed' do
    drawing('Cool Cedar', 'rejected')
    nxt = drawing('Shiplap', 'queued')
    expect(described_class.skip?(nxt)).to be(false) # once is not a pattern
    drawing('Elkata New Sheer', 'rejected')
    expect(described_class.skip?(nxt)).to be(true)
    expect(described_class.skip?(drawing('Pine', 'queued', surface: 'Flooring'))).to be(false) # another surface

    drawing('Gray', 'done')
    expect(described_class.skip?(nxt)).to be(false) # it can pass here
  end

  it 'draws anyway what a person asked for, and forgets failures from before the current outline' do
    2.times { |i| drawing("Old #{i}", 'rejected', at: 2.days.ago) }
    nxt = drawing('Shiplap', 'queued')
    expect(described_class.skip?(nxt)).to be(true)
    expect(described_class.skip?(drawing('Shiplap', 'queued', reviewer_note: 'cover the left wall'))).to be(false)

    TruebuildSurfaceMask.create!(source_url: photo, surface: Truebuild::Trueview::Surfaces.category('Accent wall'),
                                 version: Truebuild::Trueview::Surfaces::VERSION, status: 'done', coverage: 0.2, mask_url: 'https://b/m.png')
    expect(described_class.skip?(nxt)).to be(false) # outlined again since
  end

  it 'leaves a skipped drawing unpaid, before fetching the photo' do
    2.times { |i| drawing("Bad #{i}", 'rejected') }
    nxt = drawing('Shiplap', 'queued')
    expect(Truebuild::Trueview).not_to receive(:fetch_source)
    expect(Truebuild::Trueview.prepare(nxt)).to be_nil
    expect(nxt.reload).to have_attributes(status: 'skipped', cost_usd: 0)
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::LayerCheck do
  # Clayton Epic Mariner's Charwood accent wall (2026-12-17): held for "a
  # vertical shiplap texture rather than the smooth, near-black (#313131)
  # flat-panel look of the Charwood sample". The sample is grooved boards
  # with wood grain; #313131 is only its average.
  it "Clayton's Epic Mariner: a Charwood board wall is judged on the sample's pattern, not a flat average color" do
    rule = described_class.match_rule('sample bytes', '#313131')
    expect(rule).to include('(#313131)', 'average of the sample, not a flat color',
                            'do not mark the drawing down for a pattern the sample has')
  end

  it 'adds nothing about the average when no color was measured' do
    expect(described_class.match_rule('sample bytes', nil)).not_to include('average')
  end

  it 'leaves a laid tint to its own rule' do
    expect(described_class.match_rule('sample bytes', '#313131', laid: true)).to eq(described_class::LAID_RULE)
  end
end

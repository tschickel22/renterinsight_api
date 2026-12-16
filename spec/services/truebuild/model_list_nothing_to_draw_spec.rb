require 'rails_helper'

# Gem's Peridot (Northern, 2026-12-16): the bath offers only a floor, and the
# bath photo shows no floor at all. Its outline was checked "not in this
# photo", so nothing will ever be drawn there, and the home never became
# designable although its kitchen and exterior were drawn.
RSpec.describe Truebuild::ModelList, '.trueview_ready' do
  let(:kitchen) { 'https://img.example/peridot-kitchen.jpg' }
  let(:bath) { 'https://img.example/peridot-bath.jpg' }
  let(:variant) { instance_double(CatalogPlanVariant, id: 4242) }

  before do
    Rails.cache.clear
    allow(CatalogPlanVariant).to receive(:where).and_call_original
    allow(CatalogPlanVariant).to receive(:where).with(id: [4242]).and_return([variant])
    allow(Truebuild::Trueview::Buyer).to receive(:rooms_with_finishes).with(variant).and_return(Set['kitchen', 'bath'])
    allow(Truebuild::Trueview::PhotoChoice).to receive(:photos).with(variant).and_return([['kitchen', kitchen], ['bath', bath]])
    TruebuildRender.create!(source_url: kitchen, room: 'kitchen', purpose: 'layer', status: 'done',
                            selection: [{ 'surface' => 'Kitchen Cabinets', 'value' => 'Oak' }], selection_key: 'k1',
                            model_key: Truebuild::Trueview::Buyer::MODEL, provider: 'gemini', model: 'lite', prompt: 'p')
  end

  def outline(present:, coverage: 0)
    TruebuildSurfaceMask.create!(source_url: bath, surface: 'flooring', version: Truebuild::Trueview::Surfaces::VERSION, status: 'done',
                                 coverage: coverage, usage: { 'attempts' => [{ 'present' => present, 'fit' => present ? 2 : 0 }] })
  end

  it "Gem's Peridot: a bath photo with no floor in frame does not hold the home out" do
    outline(present: false)
    expect(described_class.trueview_ready([4242])).to eq(Set[4242])
  end

  it 'still waits when the floor is there but its outline was turned down' do
    outline(present: true)
    expect(described_class.trueview_ready([4242])).to eq(Set.new)
  end

  it 'still waits while a drawing of the photo is queued' do
    outline(present: false)
    TruebuildRender.create!(source_url: bath, room: 'bath', purpose: 'layer', status: 'queued',
                            selection: [{ 'surface' => 'Flooring', 'value' => 'Oak' }], selection_key: 'b1',
                            model_key: Truebuild::Trueview::Buyer::MODEL, provider: 'gemini', model: 'lite', prompt: 'p')
    expect(described_class.trueview_ready([4242])).to eq(Set.new)
  end

  it 'still waits for a photo never outlined' do
    expect(described_class.trueview_ready([4242])).to eq(Set.new)
  end
end

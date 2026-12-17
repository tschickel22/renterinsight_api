# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::Trueview::Buyer do
  describe '.shows_in?' do
    # Clayton Lewistown's Gem decor: the kitchen package picks the kitchen
    # cabinets and counters, the bath keeps Alabaster White and Lisola.
    it "Clayton Lewistown Gem: kitchen cabinets are not drawn on the bath vanity" do
      expect(described_class.shows_in?('Kitchen Cabinets', 'kitchen')).to be true
      expect(described_class.shows_in?('Kitchen Cabinets', 'bath')).to be false
      expect(described_class.shows_in?('Kitchen Countertops', 'bath')).to be false
      expect(described_class.shows_in?('Kitchen Accent Wall', 'bath')).to be false
      expect(described_class.shows_in?('Island Countertops', 'bath')).to be false
    end

    it 'keeps sets that name no room on both rooms, as before' do
      expect(described_class.shows_in?('Cabinets', 'bath')).to be true
      expect(described_class.shows_in?('Cabinets', 'kitchen')).to be true
      expect(described_class.shows_in?('Flooring', 'bath')).to be true
    end

    it 'does not draw a bath set on the kitchen' do
      expect(described_class.shows_in?('Bath Cabinets', 'kitchen')).to be false
      expect(described_class.shows_in?('Bath Cabinets', 'bath')).to be true
    end

    it "Clayton Lewistown's board and batten band is drawn on the exterior as the gable cladding, not the siding" do
      expect(described_class.shows_in?('Gable Board and Batten', 'exterior')).to be true
      expect(Truebuild::Trueview::Surfaces.category('Gable Board and Batten')).to eq('gable cladding')
      # The old name was outlined as the main siding and painted the lap siding.
      expect(Truebuild::Trueview::Surfaces.category('Board and Batten Siding')).to eq('siding')
    end

    # Run 61 outlined the gable on 31 kitchen and bath photos (2026-12-17).
    it "Clayton Buckeye's Gable Accent is drawn on the exterior only, never in the kitchen or bath" do
      %w[kitchen bath].each do |room|
        expect(described_class.shows_in?('Gable Accent', room)).to be false
        expect(described_class.shows_in?('Gable accent', room)).to be false # Timber Creek
        expect(described_class.shows_in?('Accent Wall', room)).to be true
      end
      expect(described_class.shows_in?('Gable Accent', 'exterior')).to be true
      expect(described_class.shows_in?('Siding', 'kitchen')).to be false
    end

    it 'draws nothing for a room it does not know' do
      expect(described_class.shows_in?('Cabinets', 'bedroom')).to be_falsey
      expect(described_class.shows_in?('Siding', 'exterior')).to be true
    end
  end

  # Clayton Lewistown's Independence sells its exterior as two packages.
  # Read as one surface named "Exterior Package", nothing was drawn
  # (production run 53, 2026-12-16).
  describe 'exterior packages' do
    let(:groups) do
      [{ color_sets: [{ name: 'Exterior Package', options: [{ id: 7, name: 'Clay siding, black shutters' }, { id: 8, name: 'Flint siding, white shutters' }] }],
         options: [] }]
    end

    it "Lewistown's Independence: a package is its siding color and its shutter color" do
      expect(described_class.new(nil, nil).finish_choices(groups)).to eq([
        { option_id: 7, surface: 'Siding', value: 'Clay' }, { option_id: 7, surface: 'Shutters', value: 'Black' },
        { option_id: 8, surface: 'Siding', value: 'Flint' }, { option_id: 8, surface: 'Shutters', value: 'White' }
      ])
    end

    it "Clayton's Epic Journey: an interior package is the finishes it names, each in its own room" do
      parts = [{ 'surface' => 'Kitchen Cabinets', 'value' => 'Rustic Alder' }, { 'surface' => 'Kitchen Countertops', 'value' => 'Lisola' },
               { 'surface' => 'Bath Vanity Cabinets', 'value' => 'Onyx' }]
      groups = [{ color_sets: [{ name: 'Interior Package', options: [{ id: 9, name: 'Hearthstone', parts: parts }] }], options: [] }]
      choices = described_class.new(nil, nil).finish_choices(groups)
      expect(choices).to eq([{ option_id: 9, surface: 'Kitchen Cabinets', value: 'Rustic Alder' },
                             { option_id: 9, surface: 'Kitchen Countertops', value: 'Lisola' },
                             { option_id: 9, surface: 'Bath Vanity Cabinets', value: 'Onyx' }])
      expect(choices.select { |c| described_class.shows_in?(c[:surface], 'kitchen') }.map { |c| c[:value] }).to eq(['Rustic Alder', 'Lisola'])
      expect(choices.select { |c| described_class.shows_in?(c[:surface], 'bath') }.map { |c| c[:value] }).to eq(['Onyx'])
    end

    it 'lays the two drawings together into one layer, stored once' do
      siding = (Vips::Image.black(4, 2, bands: 4) + 0).draw_rect([200, 100, 50, 255], 0, 0, 2, 2, fill: true).cast(:uchar)
      shutters = (Vips::Image.black(4, 2, bands: 4) + 0).draw_rect([0, 0, 0, 255], 3, 0, 1, 2, fill: true).cast(:uchar)
      files = { 'https://b/siding.png' => siding.pngsave_buffer, 'https://b/shutters.png' => shutters.pngsave_buffer }
      allow(Truebuild::Trueview).to receive(:fetch_source) { |u| { bytes: files.fetch(u), mime: 'image/png' } }
      stored = nil
      allow(Truebuild::Trueview).to receive(:store_bytes) { |b, _m, key| stored = Vips::Image.new_from_buffer(b, ''); "https://b/#{key}" }
      url = described_class.stacked(%w[https://b/siding.png https://b/shutters.png])
      expect(url).to start_with('https://b/truebuild/trueview/stacked/')
      expect(stored.getpoint(0, 0)).to eq([200, 100, 50, 255])
      expect(stored.getpoint(3, 0)).to eq([0, 0, 0, 255])
      expect(stored.getpoint(2, 0)[3]).to eq(0)
    end
  end

  # Lewistown's Independence offers only exterior packages: its kitchen and
  # bath photos have nothing to draw and must not hold it out of Design
  # Your Home (Truebuild::ModelList.trueview_ready).
  it "Lewistown's Independence: only rooms with a finish count, and a model is ready once those are drawn" do
    variant = instance_double(CatalogPlanVariant)
    groups = [{ color_sets: [{ name: 'Exterior Package', options: [{ id: 7, name: 'Clay siding, black shutters' }] }], options: [] }]
    allow(Truebuild::BuyerCatalog).to receive(:finish_groups).with(variant).and_return(groups)
    expect(described_class.rooms_with_finishes(variant)).to eq(Set['exterior'])
  end
end

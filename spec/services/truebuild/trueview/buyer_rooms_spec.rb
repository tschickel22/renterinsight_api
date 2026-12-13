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

    it 'draws nothing for a room it does not know' do
      expect(described_class.shows_in?('Cabinets', 'bedroom')).to be_falsey
      expect(described_class.shows_in?('Siding', 'exterior')).to be true
    end
  end
end

# frozen_string_literal: true

require 'rails_helper'

# Best Buy Homes, 2026-12-11: a home typed in by hand as "Liberty 28604A"
# saved as "Liberty 28604 A". Titleize re-spaced every model number on a
# hand-entered home, and again on every later edit.
RSpec.describe Vehicle, 'make and model casing' do
  let(:company) { create(:company) }

  def home(make, model)
    Vehicle.create!(company: company, listing_type: 'manufactured_home', year: 2025, make: make, model: model,
                    serial_number: "SN#{SecureRandom.hex(4)}", bedrooms: 4, bathrooms: 1.5, status: 'available')
  end

  it "Best Buy's Liberty 28604A keeps its model number as typed" do
    expect(home('Cavco', 'Liberty 28604A').model).to eq('Liberty 28604A')
  end

  it 'keeps model numbers on later saves too' do
    v = home('Cavco', 'Limited Series 24523A')
    v.update!(bedrooms: 3)
    expect(v.reload.model).to eq('Limited Series 24523A')
  end

  it 'still tidies plain words and keeps hyphens' do
    v = home('CAVCO', 'desert ridge cross-mod 2856H32P01')
    expect(v.make).to eq('Cavco')
    expect(v.model).to eq('Desert Ridge Cross-Mod 2856H32P01')
  end

  it 'leaves a blank make or model alone' do
    expect(described_class.title_case_name(nil)).to be_nil
    expect(described_class.title_case_name('')).to eq('')
  end
end

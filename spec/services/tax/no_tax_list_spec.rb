# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource's Florida tax issues (2026-12-09): the Items not taxed list
# matched only a line whose name held the entry word for word, a modular home
# the dealer installs had no rate of its own, and a county picked for the
# homesite was ignored while the deal had no delivery state.
RSpec.describe Tax::NoTaxList do
  describe '.match?' do
    it 'Easy Homesource: Dirt Pad (loads) matches Dirt Pad (2 loads)' do
      expect(described_class.match?('Dirt Pad (loads)', 'Dirt Pad (2 loads)')).to be(true)
    end

    it 'ignores case, punctuation and the words in parentheses' do
      expect(described_class.match?('Water & Sewer Hookups (internal)', 'water/sewer hookups')).to be(true)
      expect(described_class.match?('AC Unit & Installation', 'A/C unit installation')).to be(false)
      expect(described_class.match?('AC Unit & Installation', 'AC unit and installation')).to be(true)
    end

    it 'covers plurals and longer words, and a word anywhere in the name' do
      expect(described_class.match?('Porch', 'Front Porches 8x10')).to be(true)
      expect(described_class.match?('Pavers', 'Paver patio')).to be(true)
      expect(described_class.match?('Deck', 'Decking, rear')).to be(true)
    end

    it 'needs every word of the entry' do
      expect(described_class.match?('Electric Pole & Panel', 'Electric hookup')).to be(false)
      expect(described_class.match?('Septic System', 'Septic')).to be(false)
    end

    it 'Easy Homesource: Garage / Carport names either one' do
      expect(described_class.match?('Garage / Carport', 'Carport 20x20')).to be(true)
      expect(described_class.match?('Garage / Carport', 'Garage door')).to be(true)
    end
  end

  describe '.with_tax' do
    it 'keeps the rep notes and replaces the tax marks' do
      notes = 'category:other, deal_sheet:12, taxable:no, tax_choice:list'
      expect(described_class.with_tax(notes, untaxed: false, by: nil)).to eq('category:other, deal_sheet:12')
      expect(described_class.with_tax('category:other', untaxed: true, by: 'rep')).to eq('category:other, taxable:no, tax_choice:rep')
    end
  end
end

RSpec.describe Tax::DealTax, 'modular home installed by the dealer' do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:settings) { AccountingSettings.for_company(company) }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }
  let(:deal) { company.deals.create!(name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', tax_county: 'Pasco') }

  before do
    settings.update!(sales_tax_enabled: true, tax_rates_by_state: {
      'FL' => { 'state' => '3', 'rules' => { 'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }],
                                              'home_type_rates' => { 'modular' => 6.0 } } },
      'GA' => { 'state' => '4', 'rules' => { 'home_type_rates' => { 'modular' => 7.0 } } }
    })
  end

  def tax(type, state: 'FL') = described_class.new(deal: deal, selling_price: 100_000, home_sale: true, state: state, home_type: type).call

  it 'Easy Homesource: a modular home the dealer installs in Florida is not taxed, county surtax included' do
    expect(tax('modular')[:collected]).to eq(6050.0)
    installed = tax('modular_installed')
    expect(installed[:collected]).to eq(0.0)
    expect(installed[:note]).to include('installed by the dealer is not taxed in FL')
  end

  it "takes the dealer's own rate for it when set" do
    rules = settings.tax_rates_by_state['FL']['rules'].merge('home_type_rates' => { 'modular' => 6.0, 'modular_installed' => 2.0 })
    settings.update!(tax_rates_by_state: settings.tax_rates_by_state.merge('FL' => settings.tax_rates_by_state['FL'].merge('rules' => rules)))
    expect(tax('modular_installed')[:collected]).to eq(2050.0)
  end

  it "uses the state's modular rate in other states unless set" do
    expect(tax('modular_installed', state: 'GA')[:collected]).to eq(7000.0)
  end

  it "reads the rep's choice from the deal, on a modular home only" do
    deal.update!(sale_details: { 'modular_installed' => true })
    allow(described_class).to receive(:home_of).and_return(double(building_code: 'MOD', home_type: nil, dwelling_type: nil))
    expect(described_class.home_type_for(deal)).to eq('modular_installed')
    allow(described_class).to receive(:home_of).and_return(double(building_code: 'HUD', home_type: nil, dwelling_type: nil))
    expect(described_class.home_type_for(deal)).to eq('hud')
  end
end

RSpec.describe Tax::CountyLookup, 'with no delivery state yet' do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }

  before do
    AccountingSettings.for_company(company).update!(sales_tax_enabled: true, tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_from' => 'homesite', 'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }, { 'county' => 'Hernando', 'rate' => 0.5 }] } } })
  end

  it 'Easy Homesource: a homesite county picked before the state counts for the taxing state' do
    deal = company.deals.create!(name: 'Sale', contact_id: buyer.id, billing_state: 'FL', delivery_state: nil, sale_details: { 'county' => 'Hernando' })
    deal.update_columns(delivery_state: nil)
    expect(Tax::DealTax.taxing_state(deal)).to eq('FL')
    expect(described_class.new(deal).call).to include(county: 'Hernando', site_picked: true)
  end

  it 'still ignores a county picked for a homesite in another state' do
    deal = company.deals.create!(name: 'Sale', contact_id: buyer.id, billing_state: 'FL', delivery_state: 'FL', sale_details: { 'county' => 'Hernando' })
    deal.update_columns(delivery_state: 'GA')
    expect(described_class.new(deal, state: 'FL').call&.dig(:site_picked)).to be_nil
  end
end

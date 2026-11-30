# frozen_string_literal: true

require 'rails_helper'

# E119: the homesite's county (Deal Sheet top bar and step 4, the agreement's
# site county) comes from the site ZIP, is chosen from the state's list, and
# follows a new address.
RSpec.describe DealSaleDetails do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }

  def deal(**attrs)
    company.deals.create!({ name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', delivery_zip: '34601' }.merge(attrs))
  end

  it 'fills the county from the site ZIP, and a picked county wins' do
    d = deal
    expect(described_class.new(d).site_county).to include(county: 'Hernando', source: 'zip', zip_county: 'Hernando')
    expect(described_class.new(d).site_county[:choices]).to include('Pasco', 'Citrus')

    described_class.new(d).update!('county' => 'citrus')
    expect(described_class.new(d.reload).site_county).to include(county: 'Citrus', source: 'picked', zip_county: 'Hernando')
  end

  it 'refuses a county that is not in the state' do
    expect { described_class.new(deal).update!('county' => 'Nowhere') }.to raise_error(DealSaleDetails::Invalid, /not a county in FL/)
  end

  it 'lets a picked county go when the site address moves' do
    d = deal
    described_class.new(d).update!('county' => 'Citrus')
    d.reload.update!(delivery_zip: '34654')
    expect(described_class.new(d.reload).site_county).to include(county: 'Pasco', source: 'zip')
  end

  it 'leaves it blank with no ZIP, or a ZIP outside the site state' do
    expect(described_class.new(deal(delivery_zip: nil)).values['county']).to be_nil
    expect(described_class.new(deal(delivery_state: 'GA')).values['county']).to be_nil
  end

  it "taxes by the picked site county where the county tax follows the homesite" do
    AccountingSettings.for_company(company).update!(sales_tax_enabled: true, tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_from' => 'homesite', 'county_rates' => [{ 'county' => 'Citrus', 'rate' => 1, 'cap' => 5000 }] } } })
    d = deal
    expect(Tax::CountyLookup.new(d).call[:county]).to eq('Hernando')
    described_class.new(d).update!('county' => 'Citrus')
    expect(Tax::CountyLookup.new(d.reload).call).to include(county: 'Citrus', site_picked: true)
  end
end

# frozen_string_literal: true

require 'rails_helper'

# E119: the county comes from an address's ZIP, not from the rep typing it.
# Florida taxes by the buyer's home address; most states by the homesite.
RSpec.describe Tax::CountyLookup do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) do
    company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com", state: 'FL', zip: '34654')
  end
  let(:settings) { AccountingSettings.for_company(company) }

  before do
    settings.update!(sales_tax_enabled: true, tax_rates_by_state: { 'FL' => { 'state' => '3', 'county' => '0', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1, 'cap' => 5000 }, { 'county' => 'Hernando', 'rate' => 0.5, 'cap' => 5000 }] } } })
  end

  # Homesite in Hernando (34601), buyer lives in Pasco (34654).
  def deal(**attrs)
    company.deals.create!({ name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', delivery_zip: '34601' }.merge(attrs))
  end

  it "reads the ZIP file: one county, or the largest share first" do
    expect(ZipCounties.for('34654')).to eq([{ state: 'FL', county: 'Pasco' }])
    expect(ZipCounties.for('34654-1234').first[:county]).to eq('Pasco')
    expect(ZipCounties.for('00000')).to eq([])
  end

  it "uses the buyer's home address in Florida, not the homesite" do
    d = deal
    expect(described_class.new(d).call).to include(county: 'Pasco', source: 'buyer_home', zip: '34654', fell_back: false)
    described_class.sync!(d)
    expect(d.reload).to have_attributes(tax_county: 'Pasco', tax_county_source: 'lookup')
  end

  it 'uses the homesite where the state says so, and the other address when the first has no ZIP' do
    rules = settings.tax_rates_by_state['FL']['rules'].merge('county_from' => 'homesite')
    settings.update!(tax_rates_by_state: settings.tax_rates_by_state.merge('FL' => settings.tax_rates_by_state['FL'].merge('rules' => rules)))
    expect(described_class.new(deal).call).to include(county: 'Hernando', source: 'homesite')
    expect(described_class.new(deal(delivery_zip: nil)).call).to include(county: 'Pasco', source: 'buyer_home', fell_back: true)
  end

  it "keeps a county the rep picked, and follows the address otherwise" do
    d = deal(tax_county: 'Citrus', tax_county_source: 'rep')
    described_class.sync!(d)
    expect(d.reload.tax_county).to eq('Citrus')

    d.update_columns(tax_county_source: 'lookup')
    described_class.sync!(d)
    expect(d.reload.tax_county).to eq('Pasco')

    # Set before the lookup existed (no source): treated as picked by hand.
    d.update_columns(tax_county: 'Citrus', tax_county_source: nil)
    described_class.sync!(d)
    expect(d.reload.tax_county).to eq('Citrus')
  end

  it 'does nothing where the state keeps no county rates' do
    settings.update!(tax_rates_by_state: { 'FL' => { 'state' => '3' } })
    expect(described_class.new(deal).needed?).to be(false)
    expect(described_class.sync!(deal)).to be_nil
  end

  it "warns when the taxing state isn't set up" do
    r = Tax::DealTax.new(deal: deal(delivery_state: 'GA', delivery_zip: '31601'), selling_price: 60_000, home_sale: true).call
    expect(r[:note]).to include("GA isn't set up in Accounting settings, Sales tax")
  end

  it "taxes a deal by the looked-up county, and a quote too", type: :request do
    d = deal
    d.deal_products.create!(product_name: 'Home', product_sku: 'CUSTOM-h', unit_price: 55_000, quantity: 1, notes: 'category:home')
    Tax::DealLines.new(d.reload).apply!
    expect(d.reload.total_tax_amount).to eq(1700) # 3% of 55,000 + Pasco 1% of 5,000

    q = company.quotes.create!(contact_id: buyer.id, deal_id: nil, delivery_state: 'FL', subtotal: 55_000,
                               items: [{ 'description' => 'Home', 'quantity' => 1, 'unit_price' => 55_000, 'category' => 'home', 'taxable' => true }])
    expect(q.tax_detail.dig('county', 'name')).to eq('Pasco')
  end
end

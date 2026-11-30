# frozen_string_literal: true

require 'rails_helper'

# E119: a home sale with no Deal Sheet put a flat rate on each line in
# Products while approval posted the state's rules. Its lines now carry the
# tax approval posts, county surtax included.
RSpec.describe Tax::DealLines do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }
  let(:settings) { AccountingSettings.for_company(company) }

  before do
    ar = company.chart_of_accounts.where(is_header: [false, nil]).where('name ILIKE ?', '%receivable%').first
    settings.update!(sales_tax_enabled: true, default_ar_account: ar,
                     tax_rates_by_state: { 'FL' => { 'state' => '3', 'county' => '1',
                                                     'rules' => { 'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }] } } })
  end

  let(:deal) do
    d = company.deals.create!(name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', tax_county: 'Pasco')
    d.deal_products.create!(product_name: 'Home', product_sku: 'CUSTOM-h', unit_price: 50_000, quantity: 1, tax: 2000, notes: 'category:home')
    d.deal_products.create!(product_name: 'Delivery', product_sku: 'CUSTOM-d', unit_price: 5000, quantity: 1, tax: 200, notes: 'category:service')
    d.deal_products.create!(product_name: 'Porch', product_sku: 'CUSTOM-p', unit_price: 3000, quantity: 1, tax: 0,
                            notes: 'category:other, taxable:no')
    d.reload
  end

  it 'spreads the state tax and the capped county surtax over the taxable lines' do
    result = described_class.new(deal).apply!
    # 55,000 taxed (the porch is not): 3% = 1,650, Pasco 1% of the first 5,000 = 50.
    expect(result[:collected]).to eq(1700.0)
    lines = deal.deal_products.reload.index_by(&:product_name)
    expect(lines['Porch'].tax).to eq(0)
    expect(lines['Home'].tax + lines['Delivery'].tax).to eq(1700)
    expect(lines['Delivery'].tax).to eq((1700 * 5000 / 55_000.0).round(2))
    expect(deal.reload).to have_attributes(total_tax_amount: 1700, county_tax_rate: 1)
  end

  it 'posts at approval exactly what the lines carry, the county line to county tax' do
    described_class.new(deal).apply!
    posted = Accounting::DealAccountingService.new(deal.reload).post_sales_tax_entries!
    expect(posted[:total_tax]).to eq(1700.0)
    expect(deal.deal_products.sum(:tax)).to eq(1700)
    county = Accounting::DealAccountingService.new(deal).sales_tax_lines.find { |l| l[:memo].include?('County') && l[:credit_amount].positive? }
    expect(county[:credit_amount]).to eq(50)
  end

  it 'leaves a deal that is not a home sale, or one already posted, as it is' do
    deal.deal_products.find_by(product_name: 'Home').update!(notes: 'category:other')
    expect(described_class.new(deal.reload).apply!).to be_nil
    expect(deal.deal_products.find_by(product_name: 'Delivery').tax).to eq(200)
  end

  it 'reworks the tax when the deal moves to another county' do
    settings.update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }, { 'county' => 'Hernando', 'rate' => 0.5 }] } } })
    described_class.new(deal).apply!
    deal.update!(tax_county: 'Hernando')
    described_class.refresh!(deal)
    expect(deal.reload.total_tax_amount).to eq(1675)
  end
end

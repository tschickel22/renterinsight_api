# frozen_string_literal: true

require 'rails_helper'

# E119: one Deliver to (where the buyer takes the home, the homesite, the
# site's county) on deals, quotes and stand-alone invoices, so a home sale
# is taxed the same everywhere, Deal Sheet or not.
RSpec.describe Tax::DeliverTo do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) do
    company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com", state: 'FL', zip: '34654')
  end
  let(:settings) { AccountingSettings.for_company(company) }
  let(:lot) { company.locations.create!(name: 'Lot', state: 'FL') }

  def homesite_rules!
    settings.update!(sales_tax_enabled: true, tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_from' => 'homesite',
      'county_rates' => [{ 'county' => 'Hernando', 'rate' => 0.5, 'cap' => 5000 }, { 'county' => 'Citrus', 'rate' => 1, 'cap' => 5000 }] } } })
  end

  it 'describes a deal: the homesite and its county from the ZIP' do
    d = company.deals.create!(name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', delivery_zip: '34601', delivery_street: '1 Main')
    out = described_class.for(d)
    expect(out).to include(delivery_point: 'deliver', delivery_zip: '34601', delivery_street: '1 Main')
    expect(out[:site_county]).to include(county: 'Hernando', source: 'zip')
  end

  describe 'quotes' do
    before { homesite_rules! }

    def quote(**attrs)
      company.quotes.create!({ contact_id: buyer.id, subtotal: 55_000,
                               items: [{ 'description' => 'Home', 'quantity' => 1, 'unit_price' => 55_000, 'category' => 'home', 'taxable' => true }] }.merge(attrs))
    end

    it "taxes by the quote's own homesite, and by a site county picked from the list" do
      q = quote(delivery_state: 'FL', delivery_zip: '34601')
      expect(q.tax_detail.dig('county', 'name')).to eq('Hernando')
      expect(q.tax).to eq(1675) # 3% of 55,000 + 0.5% of 5,000

      q.update!(site_county: 'citrus')
      expect(q.reload.site_county).to eq('Citrus')
      expect(q.tax_detail.dig('county', 'name')).to eq('Citrus')
      expect(q.tax).to eq(1700)

      q.update!(delivery_zip: '34654') # a new site: the pick goes, the ZIP decides
      expect(q.reload.site_county).to be_nil
      expect(described_class.for(q)[:site_county]).to include(county: 'Pasco', source: 'zip')
    end

    it 'refuses a site county outside the state' do
      expect { quote(delivery_state: 'FL', delivery_zip: '34601', site_county: 'Nowhere') }
        .to raise_error(ActiveRecord::RecordInvalid, /not a county in FL/)
    end

    it "is taxed at the lot's state when the buyer picks the home up" do
      loc = company.locations.create!(name: 'Lot', state: 'GA')
      q = quote(delivery_point: 'lot', delivery_state: 'FL', location_id: loc.id)
      expect(q.tax_state).to eq('GA')
    end
  end

  describe 'stand-alone invoices' do
    before { homesite_rules! }

    def invoice(**attrs)
      inv = company.invoices.new({ contact_id: buyer.id, location_id: lot.id, invoice_date: Date.current, due_date: Date.current + 30,
                                   delivery_state: 'FL', delivery_zip: '34601' }.merge(attrs))
      inv.invoice_items.build(description: 'Home', quantity: 1, rate: 55_000, amount: 55_000, category: 'home', taxable: true)
      inv.invoice_items.build(description: 'Porch', quantity: 1, rate: 1_000, amount: 1_000, category: 'accessory', taxable: false)
      inv.save!
      inv
    end

    it "taxes a home line by the state's rules, county included" do
      inv = invoice
      expect(inv.tax_detail.dig('county', 'name')).to eq('Hernando')
      expect(inv.tax_amount).to eq(1675)
      expect(inv.total).to eq(56_000 + 1675)
    end

    it 'keeps the tax it went out with once it is no longer a draft' do
      inv = invoice
      inv.update_columns(status: 'sent')
      settings.update!(tax_rates_by_state: { 'FL' => { 'state' => '6' } })
      inv.reload.save!
      expect(inv.reload.tax_amount).to eq(1675)
    end

    it "leaves a deal's invoice and an invoice with no home line to their own rate" do
      deal = company.deals.create!(name: 'Sale', contact_id: buyer.id)
      expect(invoice(deal_id: deal.id).tax_detail).to be_nil
      inv = company.invoices.new(contact_id: buyer.id, location_id: lot.id, invoice_date: Date.current, due_date: Date.current + 30, tax_rate: 5)
      inv.invoice_items.build(description: 'Part', quantity: 1, rate: 100, amount: 100, category: 'product')
      inv.save!
      expect([inv.tax_detail, inv.tax_amount]).to eq([nil, 5])
    end
  end
end

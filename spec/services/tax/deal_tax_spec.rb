# frozen_string_literal: true

require 'rails_helper'

# B28: a manufactured home was taxed on its full price by the delivery state.
# The states Factory Direct sells into each tax it differently.
RSpec.describe Tax::DealTax do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}") }
  let(:lot) { company.locations.create!(name: 'Auburn', state: 'IN', timezone: 'UTC') }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }

  def deal(**attrs)
    company.deals.create!({ name: 'Sale', contact_id: buyer.id, location_id: lot.id }.merge(attrs))
  end

  def tax(d, price: 83_688.70, home_sale: true, **kw) = described_class.new(deal: d, selling_price: price, home_sale: home_sale, **kw).call

  it 'taxes Indiana on 65% of the price after trade, at the 7% state rate until the dealer sets one' do
    r = tax(deal(delivery_state: 'Indiana'), trade: 0)
    # Factory Direct's sheet: 83,688.70 x 65% = 54,397.66; 7% = 3,807.84.
    expect(r).to include(state: 'IN', payer: 'dealer_collects', base: 54_397.66, collected: 3807.84, rate: 7.0)
    expect(r[:note]).to include("IN's 7% state rate")
    expect(r[:disclosure]).to start_with('Tax on 65% of the selling price after trade-in at 7%. Per IC 6-2.5-5-29')

    expect(tax(deal(delivery_state: 'IN'), trade: 10_000)[:base]).to eq(((83_688.70 - 10_000) * 0.65).round(2))
  end

  it "taxes a buyer who picks up at the dealer's Indiana lot as Indiana, wherever the home goes" do
    r = tax(deal(delivery_state: 'MI', delivery_point: 'lot'))
    expect(r).to include(state: 'IN', collected: 3807.84)
  end

  it 'collects nothing in Michigan (paid at titling) and has the dealer owe Ohio use tax on cost' do
    mi = tax(deal(delivery_state: 'MI'))
    expect(mi).to include(state: 'MI', payer: 'buyer_at_titling', collected: 0.0)
    expect(mi[:at_titling]).to eq((83_688.70 * 0.06).round(2))

    oh = tax(deal(delivery_state: 'OH'), cost_basis: 60_256, freight_cost: 7065)
    # (60,256 + 7,065 freight) x 7.25% = 4,880.77, owed by the dealer, not charged to the buyer.
    expect(oh).to include(state: 'OH', payer: 'dealer_use_tax', collected: 0.0, use_tax: 4880.77)
  end

  it 'exempts a pre-owned home in Indiana, and taxes other states on the whole price as before' do
    expect(tax(deal(delivery_state: 'IN'), used: true)).to include(exempt: true, collected: 0.0)

    AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'CO' => { 'state' => '2.9', 'county' => '1.0' } })
    co = tax(deal(delivery_state: 'CO'), price: 100_000, trade: 20_000)
    expect(co).to include(state: 'CO', base: 100_000.0, collected: 3900.0)
    expect(co[:slots]).to eq(state: 2900.0, county: 1000.0, city: 0.0)
  end

  it 'taxes anything that is not a home sale the usual way, even in Indiana' do
    AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'IN' => { 'state' => '7' } })
    r = tax(deal(delivery_state: 'IN'), price: 5000, trade: 1000, home_sale: false)
    expect(r).to include(base: 5000.0, collected: 350.0, home_sale: false, taxable_pct: 100.0)
  end

  it "uses the dealer's own rules for a state over the defaults" do
    AccountingSettings.for_company(company)
                      .update!(tax_rates_by_state: { 'IN' => { 'state' => '7', 'rules' => { 'taxable_pct' => 100 } } })
    r = tax(deal(delivery_state: 'IN'), price: 50_000)
    expect(r).to include(base: 50_000.0, collected: 3500.0, note: nil)
  end

  # E119: Easy Homesource (Florida). The county surtax is the buyer's county
  # rate on the first $5,000 only, and modular homes and park models are taxed
  # at 6% while HUD homes are 3%.
  describe 'Florida county surtax and rate by home type' do
    let(:fl_rules) do
      { 'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }, { 'county' => 'Hernando', 'rate' => 0.5 },
                           { 'county' => 'Charlotte', 'rate' => 1, 'ends_on' => '2026-12-31' }, { 'county' => 'Citrus', 'rate' => 0 }],
        'no_tax_items' => ['Porch', 'water hookup'] }
    end

    before do
      AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'county' => '0', 'rules' => fl_rules } })
    end

    def home(code) = company.vehicles.create!(stock_number: "S#{SecureRandom.hex(3)}", year: 2026, make: 'Champion', model: 'Apex', vin: "V#{SecureRandom.hex(6)}", building_code: code)

    it 'charges the county rate on the first $5,000 only, as its own line' do
      r = tax(deal(delivery_state: 'FL', tax_county: 'Pasco'), price: 55_000)
      expect(r[:slots]).to eq(state: 1650.0, county: 50.0, city: 0.0)
      expect(r[:collected]).to eq(1700.0)
      expect(r[:county]).to include(name: 'Pasco', rate: 1.0, cap: 5000.0, amount: 50.0)
      expect(r[:county][:choices]).to include('Hernando', 'Pasco')
      expect(r[:disclosure]).to include('Tax on 100% of the selling price at 3%.', 'Pasco County tax of 1% on the first $5,000 of the price.')

      expect(tax(deal(delivery_state: 'FL', tax_county: 'hernando county'), price: 55_000)[:slots][:county]).to eq(25.0)
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Citrus'), price: 55_000)[:slots][:county]).to eq(0.0)
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Pasco'), price: 3000)[:slots][:county]).to eq(30.0)
    end

    it "takes a county's own 'applies to the first' amount over the state's" do
      rules = fl_rules.merge('county_rates' => [{ 'county' => 'Pasco', 'rate' => 1, 'cap' => 10_000 }])
      AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => rules } })
      r = tax(deal(delivery_state: 'FL', tax_county: 'Pasco'), price: 55_000)
      expect(r[:slots][:county]).to eq(100.0)
      expect(r[:county][:cap]).to eq(10_000.0)

      # Left blank on the row: the whole taxed price.
      rules = fl_rules.merge('county_rates' => [{ 'county' => 'Pasco', 'rate' => 1, 'cap' => nil }])
      AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => rules } })
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Pasco'), price: 55_000)[:slots][:county]).to eq(550.0)
    end

    it "charges a county with no row of its own the state's County %" do
      AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'county' => '0.5', 'rules' => fl_rules } })
      r = tax(deal(delivery_state: 'FL', tax_county: 'Bay'), price: 55_000)
      expect(r[:slots][:county]).to eq(25.0) # 0.5% of the first 5,000
      expect(r[:note]).to include("Bay has no rate of its own: FL's county rate of 0.5% applies.")
      expect(r[:county][:choice_rates]).to include('Bay' => 0.5, 'Pasco' => 1.0, 'Citrus' => 0.0)
      expect(r[:disclosure]).to include('Bay County tax of 0.5% on the first $5,000 of the price.')
      # Its own row still wins.
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Pasco'), price: 55_000)[:slots][:county]).to eq(50.0)
    end

    it "asks for the county when none is chosen, and drops a surtax after it ends" do
      r = tax(deal(delivery_state: 'FL'), price: 55_000)
      expect(r[:slots][:county]).to eq(0.0)
      expect(r[:note]).to include("Choose the buyer's county for FL county tax.")

      travel_to(Date.new(2027, 1, 2)) do
        r = tax(deal(delivery_state: 'FL', tax_county: 'Charlotte'), price: 55_000)
        expect(r[:slots][:county]).to eq(0.0)
        # Still a county to choose, with no rate once its surtax has ended.
        expect(r[:county][:choices]).to include('Charlotte')
        expect(r[:county][:choice_rates]).not_to have_key('Charlotte')
      end
    end

    it 'taxes a modular home and a park model at 6% and a HUD home at the state rate' do
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Pasco', vehicle_id: home('MOD').id), price: 55_000))
        .to include(home_type: 'modular', collected: 3350.0)
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Pasco', vehicle_id: home('ANSI').id), price: 55_000)[:home_type]).to eq('park_model')
      expect(tax(deal(delivery_state: 'FL', tax_county: 'Pasco', vehicle_id: home('HUD').id), price: 55_000)[:collected]).to eq(1700.0)
    end

    it "says which new lines start untaxed from the state's list" do
      expect(described_class.no_tax_item?(company, 'FL', 'Front Porch 8x10')).to be(true)
      expect(described_class.no_tax_item?(company, 'FL', 'Water Hookups')).to be(true)
      expect(described_class.no_tax_item?(company, 'FL', 'Set-up')).to be(false)
      expect(described_class.no_tax_item?(company, 'IN', 'Front Porch')).to be(false)
    end
  end
end

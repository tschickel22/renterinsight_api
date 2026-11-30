# frozen_string_literal: true

require 'rails_helper'

# E119: a quote had one flat rate for the whole quote, so the state's home
# sale rules (Florida's county surtax on the first $5,000, the 6% rate on a
# modular home) never reached the quote the buyer sees.
RSpec.describe Quote, 'home sale tax' do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }

  before do
    AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }, { 'county' => 'Hernando', 'rate' => 0.5 }] } } })
  end

  def item(description, price, category:, taxable: true)
    { 'description' => description, 'quantity' => 1, 'unit_price' => price, 'total' => price, 'discount' => 0,
      'discount_type' => 'fixed', 'category' => category, 'taxable' => taxable }
  end

  def quote(**attrs)
    company.quotes.create!({ contact_id: buyer.id, delivery_state: 'FL', tax_county: 'Pasco', tax_rate: 7, tax: 3850, subtotal: 58_000,
                             items: [item('Apex 2856', 50_000, category: 'home'), item('Delivery', 5000, category: 'service'),
                                     item('Porch', 3000, category: 'service', taxable: false)] }.merge(attrs))
  end

  it 'works out the tax by the state rules, whatever rate the page sent' do
    q = quote
    expect(q.tax).to eq(1700)
    expect(q.total).to eq(59_700)
    expect(q.tax_detail).to include('state' => 'FL', 'collected' => 1700.0)
    expect(q.tax_detail['county']).to include('name' => 'Pasco', 'amount' => 50.0, 'cap' => 5000.0)
    expect(q.tax_rate.to_d * 55_000 / 100).to be_within(0.01).of(1700)
  end

  it "takes the deal's county when the quote has none, and follows a county change" do
    deal = company.deals.create!(name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', tax_county: 'Hernando')
    q = quote(tax_county: nil, deal_id: deal.id)
    expect(q.tax).to eq(1675)
    q.update!(tax_county: 'Pasco')
    expect(q.tax).to eq(1700)
  end

  it "taxes a quote with no deal and no delivery address in the buyer's state" do
    q = quote(delivery_state: nil, buyer_state: 'FL')
    expect(q.tax).to eq(1700)
    expect(q.tax_detail['state']).to eq('FL')
  end

  it 'keeps the tax an accepted quote was accepted with' do
    q = quote
    q.update!(status: 'accepted', accepted_at: Time.current)
    AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '6' } })
    q.update!(notes: 'Signed at the lot')
    expect(q.reload.tax).to eq(1700)
  end

  it 'leaves a quote with no home on it at the rate the rep typed' do
    q = quote(items: [item('Skirting', 2000, category: 'service')], subtotal: 2000, tax: 140, tax_rate: 7)
    expect(q.tax).to eq(140)
    expect(q.tax_detail).to be_nil
  end

  it 'shows the buyer the tax lines without the notes meant for the rep' do
    q = quote(tax_county: nil)
    expect(q.tax_detail['note']).to include("Choose the buyer's county")
    expect(q.public_as_json['taxDetail']).not_to have_key('note')
  end
end

# frozen_string_literal: true

require 'rails_helper'

# E119: the quote form asks what tax a home sale quote will get as the rep
# edits it, so the state and county lines it shows are the ones saved.
RSpec.describe 'POST /api/v1/quotes/tax_preview', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:other) { Company.create!(name: "Other-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }

  before do
    AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }, { 'county' => 'Hernando', 'rate' => 0.5 }] } } })
  end

  def items = [{ description: 'Apex', quantity: 1, unitPrice: 50_000, category: 'home', taxable: true },
               { description: 'Porch', quantity: 1, unitPrice: 3000, category: 'service', taxable: false }]

  it 'returns the state and county lines and the counties to choose from' do
    post '/api/v1/quotes/tax_preview', headers: headers,
                                       params: { quote: { items: items, deliveryState: 'FL', taxCounty: 'Hernando' } }.to_json
    body = JSON.parse(response.body)
    expect(body).to include('home_sale' => true, 'state' => 'FL')
    # Every Florida county, A to Z, so the rep picks rather than types.
    expect(body['county_choices'].size).to eq(67)
    expect(body['county_choices']).to eq(body['county_choices'].sort_by(&:downcase))
    expect(body['county_choices']).to include('Citrus', 'Hernando', 'Miami-Dade', 'Pasco')
    expect(body.dig('tax', 'county', 'choice_rates')).to eq('Hernando' => 0.5, 'Pasco' => 1.0)
    expect(body['tax']).to include('collected' => 1525.0)
    expect(body.dig('tax', 'county')).to include('name' => 'Hernando', 'amount' => 25.0)
  end

  it "never reads another company's deal" do
    contact = other.contacts.create!(first_name: 'Lee', last_name: 'Ray', email: "l#{SecureRandom.hex(2)}@example.com")
    deal = other.deals.create!(name: 'Theirs', contact_id: contact.id, delivery_state: 'FL', tax_county: 'Pasco')
    post '/api/v1/quotes/tax_preview', headers: headers, params: { quote: { items: items, dealId: deal.id } }.to_json
    # Their deal's state and county are not used: no state, no tax.
    expect(JSON.parse(response.body).dig('tax', 'state')).to be_nil
  end

  it 'says when a quote is not a home sale' do
    post '/api/v1/quotes/tax_preview', headers: headers,
                                       params: { quote: { items: [{ description: 'Skirting', quantity: 1, unitPrice: 900, category: 'service' }] } }.to_json
    expect(JSON.parse(response.body)).to include('home_sale' => false)
  end
end

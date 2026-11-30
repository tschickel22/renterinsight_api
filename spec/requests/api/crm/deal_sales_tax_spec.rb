# frozen_string_literal: true

require 'rails_helper'

# E119: a deal with no Deal Sheet. Saving its lines in Products puts the
# state's tax on them (not the page's flat rate), and the deal says what the
# tax is and which counties it can be in.
RSpec.describe 'Deal sales tax without a Deal Sheet', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }
  let(:deal) { company.deals.create!(name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', tax_county: 'Pasco') }

  before do
    AccountingSettings.for_company(company).update!(sales_tax_enabled: true, tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }, { 'county' => 'Hernando', 'rate' => 0.5 }] } } })
  end

  def save_lines
    rows = [{ product_name: 'Apex', quantity: 1, unitPrice: 50_000, tax: 3500, notes: 'category:home', productSku: 'CUSTOM-h' },
            { product_name: 'Porch', quantity: 1, unitPrice: 3000, tax: 0, notes: 'category:other, taxable:no', productSku: 'CUSTOM-p' }]
    post "/api/crm/deals/#{deal.id}/products/bulk_create", headers: headers, params: { products: rows, replace: true }.to_json
    expect(response).to have_http_status(:created)
  end

  it "replaces the page's flat rate with the state's rules when lines are saved" do
    save_lines
    expect(deal.deal_products.reload.sum(:tax)).to eq(1550) # 3% of 50,000 + Pasco 1% of 5,000
    get "/api/crm/deals/#{deal.id}/sales_tax", headers: headers
    body = JSON.parse(response.body)
    expect(body).to include('home_sale' => true, 'rules_apply' => true, 'tax_county' => 'Pasco')
    expect(body['county_choices']).to include('Alachua', 'Hernando', 'Pasco')
    expect(body.dig('tax', 'collected')).to eq(1550.0)
  end

  it 'reworks the lines when the deal moves to another county' do
    save_lines
    patch "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { tax_county: 'Hernando' } }.to_json
    expect(response).to have_http_status(:ok)
    expect(deal.deal_products.reload.sum(:tax)).to eq(1525)
  end
end

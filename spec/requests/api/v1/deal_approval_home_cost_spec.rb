# frozen_string_literal: true

require 'rails_helper'

# Review & Approve showed Home Cost 0.00 (and Front Gross as the whole price) for a
# closed deal whose home_cost was never snapshotted, while the closing entry costs
# the deal from the home in inventory. Saving the review then wrote 0 as the home
# cost and the browser's full-price gross onto the deal. The review now shows the
# cost approval posts, and gross is worked out on the server.
RSpec.describe 'Review & Approve home cost', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:dealer) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: dealer.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:account) { company.accounts.create!(name: 'Diaz') }
  let(:home) do
    company.vehicles.create!(listing_type: 'manufactured_home', status: 'available', year: 2024,
                             make: 'Maker', model: 'Model', serial_number: "SN-#{SecureRandom.hex(4)}",
                             bedrooms: 3, bathrooms: 2.0, sale_price: 129_900, dealer_cost: 102_057.12,
                             location_id: location.id)
  end
  # Closed with the cost only on the home, as the film deals are.
  let(:deal) do
    d = company.deals.create!(location: location, account: account, vehicle: home, name: 'Diaz home',
                              selling_price: 129_900, actual_close_date: Date.current, stage: 'closed_won')
    d.update_columns(home_cost: nil, unit_cost: nil)
    d
  end

  def body = JSON.parse(response.body)

  it 'shows the home cost the closing entry will post' do
    get "/api/v1/deal_approvals/#{deal.id}", headers: headers

    expect(response).to have_http_status(:ok)
    expect(body['unit_cost'].to_d).to eq(BigDecimal('102057.12'))
    expect(body['front_gross'].to_d).to eq(BigDecimal('27842.88'))
  end

  it 'shows the same cost on the pending queue row' do
    deal
    get '/api/v1/deal_approvals/pending', headers: headers

    row = body['deals'].find { |r| r['id'] == deal.id }
    expect(row['unit_cost'].to_d).to eq(BigDecimal('102057.12'))
  end

  it 'works out gross and net itself when the review is saved' do
    patch "/api/v1/deal_approvals/#{deal.id}", headers: headers,
          params: { deal: { selling_price: 129_900, commission: 1000, front_gross: 129_900, total_gross: 129_900,
                            net_profit: 128_900 } }.to_json

    expect(response).to have_http_status(:ok)
    deal.reload
    expect(deal.read_attribute(:front_gross)).to eq(BigDecimal('27842.88'))
    expect(deal.net_deal_profit).to eq(BigDecimal('26842.88'))
    expect(body['unit_cost'].to_d).to eq(BigDecimal('102057.12'))
  end
end

# frozen_string_literal: true

require 'rails_helper'

# A deal copies its home's price and cost and shows its customer's name, so a
# request naming another company's record would hand over their numbers. The New
# Deal and Edit Deal endpoints took any id (found building Quick Deal, 2026-12-14).
RSpec.describe "A deal only links its own company's records", type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:other) { Company.create!(name: "Other-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}",
      'Content-Type' => 'application/json' }
  end
  let(:contact) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith') }

  def home_for(owner)
    owner.vehicles.create!(year: 2026, make: 'Champion', model: 'Apex', sale_price: 123_456, status: 'available',
                           vin: SecureRandom.hex(8).upcase, inventory_id: "S-#{SecureRandom.hex(3)}")
  end

  def record_for(field, owner)
    case field
    when :vehicle_id then home_for(owner)
    when :contact_id then owner.contacts.create!(first_name: 'Theirs', last_name: 'Only')
    when :account_id then owner.accounts.create!(name: 'Theirs', status: 'active')
    when :source_id then owner.sources.create!(name: 'Theirs')
    when :lender_id then owner.lenders.create!(name: 'Theirs')
    when :territory_id then owner.territories.create!(name: 'Theirs')
    when :commission_plan_id then owner.commission_plans.create!(name: 'Theirs')
    end
  end

  %i[vehicle_id contact_id account_id source_id lender_id territory_id commission_plan_id].each do |field|
    it "refuses another company's #{field} on a new deal" do
      theirs = record_for(field, other)

      expect do
        post '/api/crm/deals', headers: headers,
                               params: { deal: { name: 'New', value: 0, contact_id: contact.id, field => theirs.id } }.to_json
      end.not_to change { company.deals.count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).not_to include('123456')
    end

    it "refuses another company's #{field} on an edit" do
      deal = company.deals.create!(name: 'Mine', value: 10, contact_id: contact.id)

      put "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { field => record_for(field, other).id } }.to_json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).not_to include('123456')
      expect(deal.reload).to have_attributes(field => (field == :contact_id ? contact.id : nil), value: 10)
    end
  end

  it "takes the company's own records" do
    home = home_for(company)
    post '/api/crm/deals', headers: headers, params: { deal: {
      name: 'New', value: 0, contact_id: contact.id, vehicle_id: home.id, source_id: record_for(:source_id, company).id
    } }.to_json

    expect(response).to have_http_status(:created)
    expect(company.deals.sole.vehicle_id).to eq(home.id)
  end

  it 'still saves an older deal that already had a bad link' do
    deal = company.deals.create!(name: 'Mine', value: 10, contact_id: contact.id)
    deal.update_columns(source_id: record_for(:source_id, other).id)

    put "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { name: 'Renamed' } }.to_json
    expect(response).to have_http_status(:ok)
    expect(deal.reload.name).to eq('Renamed')
  end

  it "refuses another company's home on a Deal Desk scenario, new or edited" do
    user.update!(role: 'platform_admin') # past the Deal Desk module gate
    deal = company.deals.create!(name: 'Mine', value: 10, contact_id: contact.id)
    theirs = home_for(other)

    expect do
      post '/api/v1/deal_desk/scenarios', headers: headers,
                                          params: { scenario: { deal_id: deal.id, vehicle_id: theirs.id } }.to_json
    end.not_to change(DealDeskScenario, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include('That home was not found.')
    expect(response.body).not_to include('123456')

    post '/api/v1/deal_desk/scenarios', headers: headers, params: { scenario: { deal_id: deal.id } }.to_json
    expect(response).to have_http_status(:created)
    put "/api/v1/deal_desk/scenarios/#{DealDeskScenario.last.id}", headers: headers,
                                                                  params: { scenario: { vehicle_id: theirs.id } }.to_json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).not_to include('123456')
  end
end

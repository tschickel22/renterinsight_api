# frozen_string_literal: true

require 'rails_helper'

# A company's phone, email and address live in tenant settings. Best Buy Homes
# had none (2026-12-18): the add form dropped them and the edit form never
# showed them, so Quinn told buyers it did not know the address.
RSpec.describe 'Api::Platform tenant contact details', type: :request do
  let(:tenant) { Company.create!(name: "Tenant #{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:admin) do
    User.create!(email: "pa-#{SecureRandom.hex(4)}@example.com", first_name: 'P', last_name: 'A',
                 password: 'Pass1234!', company_id: tenant.id, role: 'platform_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: tenant.id)}" } }
  let(:details) do
    { 'phone' => '(928) 555-0100', 'email' => 'office@example.com', 'address_line1' => '150 Sweet Valley Rd',
      'city' => 'Paulden', 'state' => 'AZ', 'zip_code' => '86334' }
  end

  it 'saves them, shows them again, and Quinn reads them' do
    patch "/api/platform/tenants/#{tenant.id}", params: { tenant: details }, headers: headers
    expect(response).to have_http_status(:ok)

    get "/api/platform/tenants/#{tenant.id}", headers: headers
    expect(JSON.parse(response.body)['tenant']).to include(details)
    expect(Concierge::Knowledge.new(website: nil, company: tenant.reload).contact)
      .to eq(phone: '(928) 555-0100', email: 'office@example.com', address: '150 Sweet Valley Rd, Paulden, AZ')
  end

  it 'keeps them when a tenant is added' do
    post '/api/platform/tenants', params: { tenant: details.merge('name' => "New #{SecureRandom.hex(4)}") }, headers: headers
    expect(response).to have_http_status(:created)
    expect(Company.find(JSON.parse(response.body)['tenant']['id'])).to have_attributes(details)
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Api::V1::UnownedReplies', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'A', last_name: 'D',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}",
      'Content-Type' => 'application/json' }
  end

  it 'saves the person and reads it back' do
    rep = User.create!(email: "r-#{SecureRandom.hex(4)}@example.com", first_name: 'R', last_name: 'P',
                       password: 'Pass1234!', company_id: company.id, status: 'active')

    put '/api/v1/company/unowned_replies', params: { user_id: rep.id }.to_json, headers: headers
    expect(response).to have_http_status(:ok)

    get '/api/v1/company/unowned_replies', headers: headers
    expect(JSON.parse(response.body)['user_id']).to eq(rep.id)
  end

  it "refuses someone from another company" do
    other = Company.create!(name: "O-#{SecureRandom.hex(3)}")
    stranger = User.create!(email: "s-#{SecureRandom.hex(4)}@example.com", first_name: 'S', last_name: 'T',
                            password: 'Pass1234!', company_id: other.id, status: 'active')

    put '/api/v1/company/unowned_replies', params: { user_id: stranger.id }.to_json, headers: headers

    expect(response).to have_http_status(:unprocessable_entity)
    expect(UnownedReplyRouting.new(company).user_id).to be_nil
  end
end

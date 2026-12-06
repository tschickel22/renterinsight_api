# frozen_string_literal: true

require 'rails_helper'

# Catalog Changes: a platform admin answers what the catalog feeds changed on
# TrueBuild dealers' lots (Truebuild::CatalogReviews).
RSpec.describe 'TrueBuild catalog reviews', type: :request do
  let(:company) { create(:company, name: 'Summit Homes') }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'Tom', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'platform_admin')
  end
  let(:rep) do
    User.create!(email: "r-#{SecureRandom.hex(4)}@example.com", first_name: 'R', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'admin')
  end
  def headers(user = admin) = { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" }

  let!(:review) do
    TruebuildCatalogReview.create!(kind: 'new', subject_key: 'home:1:champion mystery', name: 'Champion Mystery',
                                   company_ids: [company.id], vehicle_ids: [1, 2], details: { 'matched' => false, 'finishes' => 'unknown' })
  end

  it 'lists what waits and takes an answer, for platform admins only' do
    get '/api/admin/truebuild_catalog_reviews', headers: headers(rep)
    expect(response).to have_http_status(:forbidden)

    get '/api/admin/truebuild_catalog_reviews', headers: headers
    body = JSON.parse(response.body)
    expect(body['pending'].first).to include('id' => review.id, 'kind' => 'new', 'dealers' => ['Summit Homes'], 'homes' => 2)

    post "/api/admin/truebuild_catalog_reviews/#{review.id}/decide", params: { answer: 'build' }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(JSON.parse(response.body)['error']).to match(/No model matched/)

    post "/api/admin/truebuild_catalog_reviews/#{review.id}/decide", params: { answer: 'skip' }, headers: headers
    expect(JSON.parse(response.body)).to include('status' => 'skip', 'decided_by' => 'Tom S')
    get '/api/admin/truebuild_catalog_reviews', headers: headers
    expect(JSON.parse(response.body)).to include('pending' => [])
  end
end

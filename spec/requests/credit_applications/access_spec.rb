# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/mcp_connector_helpers'

# Who may open a credit application (Tom, 2026-12-07): company admins,
# platform admins, and roles the dealer grants Credit Applications: Read.
# Everyone who reads agreements still sees one exists and how far along it is.
RSpec.describe 'Opening a credit application', type: :request do
  include McpConnectorHelpers

  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", use_rbac_system: true) }
  let(:sealed) { "private://dealertide-private-test/agreements/#{company.id}/signed/app.pdf" }
  let(:agreement) do
    company.agreements.create!(title: 'Credit Application', content_type: 'upload', status: 'completed',
                               completed_at: 1.day.ago, sealed_document_url: sealed,
                               merge_field_values: { 'credit_app.ssn' => '123-45-6789' },
                               metadata: { 'credit_application' => true })
  end

  before do
    seed_rbac!
    Resource.find_or_create_by!(key: 'credit_applications') { |r| r.name = 'Credit Applications'; r.active = true }
    allow(PrivateFiles).to receive(:url) { |v, **_| v && "https://s3.example.com/#{v.to_s.split('/').last}" }
  end

  def rep(extra = {})
    connector_user(company, { 'agreements' => %w[read] }.merge(extra), connector: nil)
  end

  it 'shows a rep without the permission that it exists, not what is in it' do
    get "/api/v1/agreements/#{agreement.id}", headers: app_headers(rep)
    body = JSON.parse(response.body)
    body = body['agreement'] || body

    expect(response).to have_http_status(:ok)
    expect(body).to include('title' => 'Credit Application', 'status' => 'completed',
                            'credit_application' => true, 'can_open_credit_application' => false)
    expect(body['document_url']).to be_nil
    expect(body['merge_field_values']).to eq({})
    expect(response.body).not_to include('123-45-6789')

    get "/api/v1/agreements/#{agreement.id}/download", headers: app_headers(rep)
    expect(response).to have_http_status(:forbidden)
  end

  it 'opens for a role granted Credit Applications: Read' do
    user = rep('credit_applications' => %w[read])

    get "/api/v1/agreements/#{agreement.id}", headers: app_headers(user)
    body = JSON.parse(response.body)
    body = body['agreement'] || body
    expect(body['can_open_credit_application']).to be(true)
    expect(body['merge_field_values']).to include('credit_app.ssn' => '123-45-6789')

    get "/api/v1/agreements/#{agreement.id}/download", headers: app_headers(user)
    expect(response).to have_http_status(:ok)
  end

  it 'opens for a company admin' do
    admin = company.users.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'A', last_name: 'D',
                                  password: 'Pass1234!', role: 'company_admin', status: 'active')

    get "/api/v1/agreements/#{agreement.id}/download", headers: app_headers(admin)
    expect(response).to have_http_status(:ok)
  end

  it 'opens for a tenant account' do
    owner = rep
    owner.update_columns(role: 'tenant')

    get "/api/v1/agreements/#{agreement.id}/download", headers: app_headers(owner)
    expect(response).to have_http_status(:ok)
  end

  it 'leaves an ordinary agreement alone' do
    agreement.update_columns(metadata: {})

    get "/api/v1/agreements/#{agreement.id}/download", headers: app_headers(rep)
    expect(response).to have_http_status(:ok)
  end
end

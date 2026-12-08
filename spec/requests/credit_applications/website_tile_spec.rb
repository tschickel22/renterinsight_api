# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/mcp_connector_helpers'

# Tom, 2026-12-07: one standard Credit Application we keep, offered to every
# dealer, opened by a Credit Application tile on their website.
RSpec.describe 'The standard Credit Application and its website tile', type: :request do
  include McpConnectorHelpers

  let(:owner) { Company.create!(name: "DealerTide-#{SecureRandom.hex(3)}") }
  let(:dealer) { Company.create!(name: "Dealer-#{SecureRandom.hex(3)}", use_rbac_system: true) }
  let(:source) do
    AgreementTemplate.create!(
      company: dealer, name: '21st', template_type: 'upload', status: 'active', sensitive: false,
      document_url: "private://dealertide-private-test/agreements/#{dealer.id}/documents/app.pdf",
      merge_field_placements: [
        { 'id' => 'd', 'fieldKey' => 'credit_app.a_dependents', 'fieldType' => 'text_input', 'isSignerField' => true, 'signerIndex' => 0 },
        { 'id' => 'g', 'fieldKey' => 'credit_app.a_emp2_name', 'fieldType' => 'text_input', 'isSignerField' => true, 'signerIndex' => 0 },
        { 'id' => 'x', 'fieldKey' => 'credit_app.expense_fuel', 'fieldType' => 'text_input', 'isSignerField' => true, 'signerIndex' => 0 }
      ]
    )
  end

  before do
    seed_rbac!
    TenantModuleOverride.create!(company: dealer, module_key: 'finance.applications', is_enabled: true)
    allow(PrivateFiles).to receive(:copy) { |_, folder:| { ref: "private://dealertide-private-test/#{folder}/copy.pdf" } }
  end

  def standard = CreditApplications::StandardTemplate.build!(source: source, owner: owner)

  it 'is national, sensitive, filed under the owner, and carries the step-by-step rules' do
    t = standard
    expect(t).to have_attributes(is_platform_template: true, sensitive: true, state_code: nil, status: 'active',
                                 form_number: 'DT-CREDIT-APP', company_id: owner.id)
    expect(t.document_url).to include("agreements/#{owner.id}/documents")
    by_key = t.merge_field_placements.index_by { |p| p['fieldKey'] }
    expect(by_key['credit_app.a_dependents']).to include('required' => true)
    expect(by_key['credit_app.a_emp2_name']['askFirst']).to include('id' => 'a_second_job')
    expect(by_key['credit_app.expense_fuel']).not_to have_key('required')
  end

  it 'is offered to a dealer who only sells in some states' do
    t = standard
    allow(AgreementTemplate).to receive(:resolve_effective_states).and_return(['MS'])
    expect(AgreementTemplate.available_for_company(dealer)).to include(t)
  end

  it 'gives the tile the dealer’s Apply for Financing form, made once' do
    standard
    user = connector_user(dealer, { 'websites' => %w[read update] }, connector: nil)

    post '/api/v1/credit_application_forms/website', headers: app_headers(user)
    first = JSON.parse(response.body)
    post '/api/v1/credit_application_forms/website', headers: app_headers(user)

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)['id']).to eq(first['id'])
    form = dealer.intake_forms.find(first['id'])
    expect(form).to have_attributes(name: 'Apply for Financing', credit_application_template_id: CreditApplications::StandardTemplate.current.id)
    expect(form.schema.map { |f| f['leadField'] }).to eq(%w[first_name last_name email phone])
  end

  it 'works for a platform admin viewing the dealer, telling the dealer admin' do
    standard
    admin = dealer.users.create!(email: "a-#{SecureRandom.hex(3)}@example.com", first_name: 'Ad', last_name: 'Min',
                                 password: 'Pass1234!', role: 'company_admin', status: 'active')
    platform = owner.users.create!(email: "p-#{SecureRandom.hex(3)}@example.com", first_name: 'Plat', last_name: 'Form',
                                   password: 'Pass1234!', role: 'platform_admin', status: 'active')

    post '/api/v1/credit_application_forms/website', headers: app_headers(platform).merge('X-Company-ID' => dealer.id.to_s)

    expect(response).to have_http_status(:ok)
    expect(dealer.intake_forms.find(JSON.parse(response.body)['id']).notified_user_id).to eq(admin.id)
  end

  it 'is not offered, as a tile or a template, to a dealer without Credit Applications' do
    t = standard
    TenantModuleOverride.find_by(company: dealer, module_key: 'finance.applications').update!(is_enabled: false)
    user = connector_user(dealer, { 'websites' => %w[read update], 'agreements' => %w[read] }, connector: nil)

    post '/api/v1/credit_application_forms/website', headers: app_headers(user)
    expect(response).to have_http_status(:forbidden)
    get '/api/v1/agreement_templates', headers: app_headers(user)
    expect(JSON.parse(response.body).to_s).not_to include(t.name)
  end

  it 'is refused to someone who cannot change the website' do
    standard
    user = connector_user(dealer, { 'websites' => %w[read] }, connector: nil)
    post '/api/v1/credit_application_forms/website', headers: app_headers(user)
    expect(response).to have_http_status(:forbidden)
  end
end

# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/mcp_connector_helpers'

# Tom, 2026-12-08: on a deal or account, New application either sends the
# credit application to the person, or has them fill it in right there.
RSpec.describe 'New credit application from a deal or account', type: :request do
  include McpConnectorHelpers

  let(:company) { Company.create!(name: "Dealer-#{SecureRandom.hex(3)}", use_rbac_system: true) }
  let(:template) do
    AgreementTemplate.create!(company: company, name: 'Credit Application', template_type: 'upload', status: 'active',
                              document_url: 'private://dealertide-private-test/t/credit.pdf', sensitive: true,
                              field_placements: [{ 'id' => 'p1', 'fieldKey' => 'credit_app.ssn', 'fieldType' => 'text_input',
                                                   'isSignerField' => true, 'signerIndex' => 0 },
                                                 { 'id' => 'p2', 'fieldKey' => 'credit_app.b_ssn', 'fieldType' => 'text_input',
                                                   'isSignerField' => true, 'signerIndex' => 1 }])
  end
  let!(:other_template) do
    AgreementTemplate.create!(company: company, name: 'Purchase Agreement', template_type: 'upload', status: 'active')
  end
  let(:account) { company.accounts.create!(name: 'Buyer household') }
  let(:buyer) { company.contacts.create!(first_name: 'Tom', last_name: 'Buyer', email: 'tom.buyer@example.com', phone: '3035709810', account_id: account.id) }
  let(:co_buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Buyer', email: 'pat@example.com', phone: '3035550100', account_id: account.id) }
  let(:deal) { company.deals.create!(name: 'Buyer home', contact: buyer, co_applicant_contact: co_buyer, account: account) }
  let(:user) { connector_user(company, { 'agreements' => %w[read create] }, connector: nil) }
  let(:texts) { [] }
  let(:emails) { [] }

  before do
    seed_rbac!
    TenantModuleOverride.create!(company: company, module_key: 'finance.applications', is_enabled: true)
    template
    allow(CommunicationService).to receive(:send_sms) { |**a| texts << a; { success: true, communication: nil } }
    allow(CommunicationService).to receive(:send_email) { |**a| emails << a; { success: true } }
  end

  def options(record, type)
    get '/api/v1/credit_applications/start_options', params: { entity_type: type, entity_id: record.id }, headers: app_headers(user)
    JSON.parse(response.body)
  end

  def start(record, type, contact, delivery)
    post '/api/v1/credit_applications/start',
         params: { entity_type: type, entity_id: record.id, template_id: template.id, contact_id: contact.id, delivery: delivery },
         headers: app_headers(user)
    JSON.parse(response.body)
  end

  it 'offers the credit applications only, and the people on the deal Buyer first' do
    body = options(deal, 'Deal')
    expect(body['templates'].map { |t| t['name'] }).to eq(['Credit Application'])
    expect(body['default_template_id']).to eq(template.id)
    expect(body['people'].map { |p| [p['name'], p['role']] }).to eq([['Tom Buyer', 'Buyer'], ['Pat Buyer', 'Co-Buyer']])
  end

  it 'sends it: filed on the deal, emailed and texted with a step by step link, no code yet' do
    body = start(deal, 'Deal', buyer, 'send')

    expect(response).to have_http_status(:ok)
    expect(body['sent']).to match_array(%w[email sms])
    expect(body['signing_url']).to be_nil
    a = company.agreements.find(body['agreement_id'])
    expect(a).to have_attributes(deal_id: deal.id, contact_id: buyer.id, account_id: account.id, status: 'sent', sensitive: true)
    expect(a.metadata).to include('credit_application' => true, 'verify_phone' => true, 'source' => 'sent')
    expect(a.agreement_signers.first.name).to eq('Tom Buyer')
    expect(a.agreement_signers.first.phone.gsub(/\D/, '')).to end_with('3035709810')
    expect(texts.map { |t| t.dig(:metadata, 'type') }).to eq(['credit_application_invite'])
    expect(texts.first[:body]).to include('?view=steps')
    expect(emails.first[:subject]).to include('credit application')
  end

  # Tom, 2026-12-08: at the desk Sign in Person needs no code, so none is texted.
  it 'fills it in here: answers with the page to open and texts nothing' do
    body = start(account, 'Account', co_buyer, 'here')

    expect(response).to have_http_status(:ok)
    expect(body['signing_url']).to end_with('?view=steps')
    expect(company.agreements.find(body['agreement_id'])).to have_attributes(account_id: account.id, contact_id: co_buyer.id)
    expect(texts).to be_empty
    expect(emails).to be_empty
  end

  # Tom, 2026-12-08: the co-buyer is the second signer on the same
  # application and fills in only their own part.
  it 'puts the co-buyer on the same application as its second signer, each sent their own link' do
    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Deal', entity_id: deal.id, template_id: template.id, contact_id: buyer.id,
                   co_contact_id: co_buyer.id, delivery: 'send' },
         headers: app_headers(user)

    body = JSON.parse(response.body)
    expect(response).to have_http_status(:ok)
    a = company.agreements.find(body['agreement_id'])
    expect(a.agreement_signers.order(:signing_order).map(&:name)).to eq(['Tom Buyer', 'Pat Buyer'])
    expect(body['co_applicant']).to include('name' => 'Pat Buyer', 'sent' => %w[email sms])
    expect(texts.map { |t| t.dig(:metadata, 'type') }).to eq(%w[credit_application_invite credit_application_co_invite])
    expect(texts.last[:body]).to include('Tom Buyer added you as co-applicant')
    expect(company.agreements.count).to eq(1)
  end

  it 'fills it in here for both: a page for each, no one texted' do
    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Deal', entity_id: deal.id, template_id: template.id, contact_id: buyer.id,
                   co_contact_id: co_buyer.id, delivery: 'here' },
         headers: app_headers(user)

    body = JSON.parse(response.body)
    expect(body['signing_url']).to end_with('?view=steps')
    expect(body['co_applicant']['signing_url']).to end_with('?view=steps')
    expect(body['co_applicant']['signing_url']).not_to eq(body['signing_url'])
    expect(texts).to be_empty
  end

  # Tom, 2026-12-08: credit applications are for dealers who use them.
  it 'is refused to a dealer without Credit Applications turned on' do
    TenantModuleOverride.find_by(company: company, module_key: 'finance.applications').update!(is_enabled: false)
    options(deal, 'Deal')
    expect(response).to have_http_status(:forbidden)
    expect(JSON.parse(response.body)['code']).to eq('module_not_enabled')
  end

  it 'lists applications apart from agreements' do
    start(deal, 'Deal', buyer, 'here')
    company.agreements.create!(title: 'Purchase Agreement', status: 'draft', content_type: 'editor', content: 'x')

    admin = company.users.create!(email: "a-#{SecureRandom.hex(3)}@example.com", first_name: 'Ad', last_name: 'Min',
                                  password: 'Pass1234!', role: 'company_admin', status: 'active')
    get '/api/v1/agreements', params: { kind: 'applications' }, headers: app_headers(admin)
    expect(JSON.parse(response.body)['items'].map { |a| a['title'] }).to eq([template.name])
    get '/api/v1/agreements', params: { kind: 'agreements' }, headers: app_headers(admin)
    expect(JSON.parse(response.body)['items'].map { |a| a['title'] }).to eq(['Purchase Agreement'])
  end

  # Tom, 2026-12-08: the Agreements list's Category filter did nothing.
  it 'filters the agreements list by category' do
    admin = company.users.create!(email: "c-#{SecureRandom.hex(3)}@example.com", first_name: 'Ad', last_name: 'Min',
                                  password: 'Pass1234!', role: 'company_admin', status: 'active')
    sales = company.agreement_categories.create!(name: 'Sales Agreement')
    company.agreements.create!(title: 'Sold one', category: 'Sales Agreement', status: 'draft', content_type: 'editor', content: 'x')
    company.agreements.create!(title: 'Other one', category: 'Lease', status: 'draft', content_type: 'editor', content: 'x')

    get '/api/v1/agreements', params: { category_id: sales.id }, headers: app_headers(admin)
    body = JSON.parse(response.body)
    expect(body['items'].map { |a| a['title'] }).to eq(['Sold one'])
    expect(body['meta']['stats']['total']).to eq(1)
  end

  # Tom, 2026-12-08: the Agreements list's column headers sort it.
  it 'sorts the agreements list by a column, and ignores an unknown one' do
    admin = company.users.create!(email: "s-#{SecureRandom.hex(3)}@example.com", first_name: 'Ad', last_name: 'Min',
                                  password: 'Pass1234!', role: 'company_admin', status: 'active')
    %w[Beta Alpha Gamma].each { |t| company.agreements.create!(title: t, status: 'draft', content_type: 'editor', content: 'x') }

    get '/api/v1/agreements', params: { sort_by: 'title', sort_order: 'asc' }, headers: app_headers(admin)
    expect(JSON.parse(response.body)['items'].map { |a| a['title'] }).to eq(%w[Alpha Beta Gamma])
    get '/api/v1/agreements', params: { sort_by: 'title', sort_order: 'desc' }, headers: app_headers(admin)
    expect(JSON.parse(response.body)['items'].map { |a| a['title'] }).to eq(%w[Gamma Beta Alpha])
    get '/api/v1/agreements', params: { sort_by: 'sensitive_values' }, headers: app_headers(admin)
    expect(response).to have_http_status(:ok)
  end

  it 'offers the co-applicant only on an application that has a part for one' do
    expect(options(deal, 'Deal')['templates'].first['co_applicant']).to be(true)
  end

  it 'offers one application only, the one the website uses (Tom, 2026-12-08)' do
    AgreementTemplate.create!(company: company, name: 'App for Financing', template_type: 'upload', status: 'active', sensitive: true)
    company.intake_forms.create!(name: 'Apply for Financing', schema: [], is_active: true, credit_application_template_id: template.id)
    expect(options(deal, 'Deal')['templates'].map { |t| t['id'] }).to eq([template.id])
  end

  it 'says a co-applicant typed in becomes the Co-Buyer only on a deal that has none' do
    lone = company.deals.create!(name: 'Lone buyer', contact: buyer, account: account)
    expect(options(lone, 'Deal')['new_co_applicant_becomes_co_buyer']).to be(true)
    expect(options(deal, 'Deal')['new_co_applicant_becomes_co_buyer']).to be(false)
    expect(options(account, 'Account')['new_co_applicant_becomes_co_buyer']).to be(false)
  end

  it 'keeps the deal’s Co-Buyer when a co-applicant is typed in on a deal that has one' do
    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Deal', entity_id: deal.id, template_id: template.id, contact_id: buyer.id, delivery: 'here',
                   co_new: { first_name: 'Sam', last_name: 'Partner', phone: '303-555-0142' } },
         headers: app_headers(user)

    expect(response).to have_http_status(:ok)
    expect(deal.reload.co_applicant_contact_id).to eq(co_buyer.id)
  end

  it 'takes a co-applicant typed in: saved as a contact, made the deal’s Co-Buyer, on the same application' do
    lone = company.deals.create!(name: 'Lone buyer', contact: buyer, account: account)
    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Deal', entity_id: lone.id, template_id: template.id, contact_id: buyer.id, delivery: 'here',
                   co_new: { first_name: 'Sam', last_name: 'Partner', email: 'sam@example.com', phone: '303-555-0142' } },
         headers: app_headers(user)

    body = JSON.parse(response.body)
    expect(response).to have_http_status(:ok)
    sam = company.contacts.find_by!(first_name: 'Sam', last_name: 'Partner')
    expect(sam.account_id).to eq(account.id)
    expect(lone.reload.co_applicant_contact_id).to eq(sam.id)
    expect(body['co_applicant']).to include('name' => 'Sam Partner', 'signer_id' => be_present)
    expect(body['signer_id']).to eq(company.agreements.find(body['agreement_id']).agreement_signers.order(:signing_order).first.id)
  end

  it 'takes a co-applicant typed in with no email, as the form allows, and texts them only' do
    lone = company.deals.create!(name: 'Lone buyer', contact: buyer, account: account)
    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Deal', entity_id: lone.id, template_id: template.id, contact_id: buyer.id, delivery: 'send',
                   co_new: { first_name: 'Sam', last_name: 'Partner', phone: '303-555-0142' } },
         headers: app_headers(user)

    body = JSON.parse(response.body)
    expect(response).to have_http_status(:ok)
    expect(body['co_applicant']['sent']).to eq(['sms'])
  end

  it 'does not keep a typed co-applicant when the application cannot open' do
    deal
    buyer.update!(phone: nil)
    expect do
      post '/api/v1/credit_applications/start',
           params: { entity_type: 'Deal', entity_id: deal.id, template_id: template.id, contact_id: buyer.id, delivery: 'send',
                     co_new: { first_name: 'Sam', last_name: 'Partner', phone: '303-555-0142' } },
           headers: app_headers(user)
    end.not_to change(company.contacts, :count)
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'asks for a mobile number first' do
    buyer.update!(phone: nil)
    body = start(deal, 'Deal', buyer, 'send')
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to include('Add a mobile number for Tom Buyer')
  end

  it 'will not open one for someone who is not on the record, or from a template that is not a credit application' do
    stranger = company.contacts.create!(first_name: 'Sam', last_name: 'Else', phone: '3035550199')
    start(deal, 'Deal', stranger, 'send')
    expect(response).to have_http_status(:unprocessable_entity)

    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Deal', entity_id: deal.id, template_id: other_template.id, contact_id: buyer.id, delivery: 'send' },
         headers: app_headers(user)
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'is refused to someone who cannot make agreements' do
    reader = connector_user(company, { 'agreements' => %w[read] }, connector: nil)
    get '/api/v1/credit_applications/start_options', params: { entity_type: 'Deal', entity_id: deal.id }, headers: app_headers(reader)
    expect(response).to have_http_status(:forbidden)
  end
end

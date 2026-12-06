# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Getting started checklist', type: :request do
  let(:company) { create(:company, use_rbac_system: false) }

  def user(role: nil)
    User.create!(email: "gs-#{SecureRandom.hex(4)}@example.com", password: 'Password123!', company: company,
                 first_name: 'G', last_name: 'S', status: 'active', role: role)
  end

  def headers_for(u)
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: u.id, company_id: company.id)}" }
  end

  before do
    Knowledge::Snapshot.create!(
      source: 'frontend', snapshot_at: Time.current, modules_hash: 'x',
      atlas: { 'entries' => %w[page:/crm page:/contacts page:/deals page:/quotes page:/calendar page:/tasks page:/dashboard].map do |k|
        { 'key' => k, 'kind' => 'page', 'title' => k, 'route' => k.split(':').last, 'requires' => [] }
      end }
    )
  end

  it 'ticks learning path items off by real use, not by clicking done' do
    rep = user
    GuideFeatureUsage.create!(company_id: company.id, user: rep, feature_key: 'page:/deals',
                              first_used_at: Time.current, last_used_at: Time.current, use_count: 1)

    get '/api/v1/guide/checklist', headers: headers_for(rep)
    body = JSON.parse(response.body)

    sales = body['paths'].find { |p| p['key'] == 'sales' }
    expect(body['selected_path']).to eq('sales')
    expect(sales['items'].find { |i| i['feature'] == 'page:/deals' }['done']).to eq(true)
    expect(sales['items'].find { |i| i['feature'] == 'page:/crm' }['done']).to eq(false)
    # Only what this person can open: none of the office reports are in the map.
    expect(body['paths'].map { |p| p['key'] }).not_to include('office')
  end

  it 'shows company setup to admins only, checked against real data' do
    admin = user(role: 'admin')
    company.leads.create!(first_name: 'First', last_name: 'Lead', email: 'lead@example.com') rescue nil

    get '/api/v1/guide/checklist', headers: headers_for(admin)
    setup = JSON.parse(response.body)['setup']
    expect(setup.map { |i| i['key'] }).to include('locations', 'team', 'leads')

    get '/api/v1/guide/checklist', headers: headers_for(user)
    expect(JSON.parse(response.body)['setup']).to be_nil
  end

  it 'asks admins to connect the Facebook Page, and to reconnect it once it expires' do
    admin = user(role: 'admin')
    facebook = -> { JSON.parse(response.body)['setup'].find { |i| i['key'] == 'facebook' } }

    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(facebook.call).to include('done' => false, 'route' => '/settings?tab=integrations')

    page = company.facebook_integrations.create!(page_id: '123', status: 'active', token_expires_at: 30.days.from_now)
    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(facebook.call['done']).to eq(true)

    page.update!(token_expires_at: 1.day.ago)
    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(facebook.call['done']).to eq(false)
  end

  it 'asks for the business description the AI writers use, done once someone has written it' do
    admin = user(role: 'admin')
    about = -> { JSON.parse(response.body)['setup'].find { |i| i['key'] == 'about' } }

    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(about.call).to include('done' => false, 'route' => '/settings?tab=general')

    Setting.set('Company', company.id, 'company_profile', { 'business_description' => 'Family owned manufactured home dealer since 1998.' })
    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(about.call['done']).to eq(true)
  end

  it 'remembers the chosen path and a dismissal' do
    rep = user
    patch '/api/v1/guide/checklist', params: { path: 'manager', dismissed: true }, headers: headers_for(rep), as: :json
    body = JSON.parse(response.body)
    expect(body).to include('selected_path' => 'manager', 'dismissed' => true)
  end

  # Coastal Breeze, 2026-12-06: no bank account, so Record Deposit had nowhere
  # to put the money. Done only once a checking or savings account is linked
  # to the books; a credit card or an unlinked one does not count.
  it 'asks admins with accounting to add a bank account linked to the books' do
    admin = user(role: 'admin')
    allow_any_instance_of(ModuleAccessService).to receive(:has_module?).and_call_original
    allow_any_instance_of(ModuleAccessService).to receive(:has_module?).with('finance.accounting').and_return(true)
    bank = -> { JSON.parse(response.body)['setup'].find { |i| i['key'] == 'bank' } }
    cash = company.chart_of_accounts.where(account_type: 'asset', is_header: [false, nil]).where.not(sub_type: 'accounts_receivable').first ||
           company.chart_of_accounts.create!(account_number: '1015', name: 'Checking', account_type: 'asset', sub_type: 'bank', is_header: false)

    company.bank_accounts.create!(bank_name: 'Visa', account_type: 'credit_card', account_purpose: 'sync_only', chart_of_account: cash)
    company.bank_accounts.create!(bank_name: 'Unlinked', account_type: 'checking', account_purpose: 'sync_only')
    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(bank.call).to include('done' => false, 'route' => '/accounting/bank-transactions', 'label' => 'Add your bank account')

    company.bank_accounts.create!(bank_name: 'Operating', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: cash)
    get '/api/v1/guide/checklist', headers: headers_for(admin)
    expect(bank.call['done']).to eq(true)
  end

end

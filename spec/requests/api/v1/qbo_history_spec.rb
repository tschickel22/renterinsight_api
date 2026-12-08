# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('spec/support/qbo_migration_helpers')

# E123: the screen asks for the year's QuickBooks transactions, and the work
# runs on the jobs worker (QboHistoryJob) while the screen watches `running`.
RSpec.describe 'QuickBooks switch: bring over the year', type: :request do
  include QboMigrationHelpers
  include ActiveJob::TestHelper

  let(:company) { Company.create!(name: "Prairie-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Keeper',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  let!(:books) { build_dealer_books(company) }
  let(:base) { '/api/v1/accounting_imports' }

  around { |ex| with_qbo_fixture { ex.run } }
  before { stub_claude(company) }

  def json = JSON.parse(response.body)

  it 'starts a check only on a posted switch, once at a time, and keeps answers for unmapped accounts' do
    post "#{base}/migrations", params: { cutover_date: '2026-09-30' }, headers: headers, as: :json
    id = json.dig('migration', 'id')
    wizard = drive_to_ready(Accounting::QboMigration::Wizard.new(company.accounting_imports.find(id)), books)

    post "#{base}/#{id}/history/check", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json['error']).to match(/posted first/)

    Accounting::QboMigration::Poster.new(wizard, user).post!

    get "#{base}/#{id}/history", headers: headers
    expect(json['history']).to include('status' => 'not_started', 'running' => nil)
    expect(json['dealertide_accounts']).to be_present

    expect do
      post "#{base}/#{id}/history/check", headers: headers
    end.to have_enqueued_job(QboHistoryJob).with(id, user.id, 'check')
    expect(response).to have_http_status(:accepted)
    expect(json['history']['running']).to eq('check')

    post "#{base}/#{id}/history/post", headers: headers
    expect(json['error']).to eq('Already working on it')

    post "#{base}/#{id}/history/undo", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)

    put "#{base}/#{id}/history", params: { map: { '999' => books[:chart]['1010'].id } }, headers: headers, as: :json
    expect(json['history']['extra_map']).to eq('999' => books[:chart]['1010'].id)
  end
end

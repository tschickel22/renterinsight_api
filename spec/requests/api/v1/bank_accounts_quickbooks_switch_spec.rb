# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('spec/support/qbo_migration_helpers')

# A bank matched in a QuickBooks switch not yet posted shows "Not linked" until
# posting links it; Easy Homesource nearly linked it a second time by hand
# (2026-12-08). The list now says the switch will link it.
RSpec.describe 'Bank accounts: matched in an open QuickBooks switch', type: :request do
  include QboMigrationHelpers

  let(:company) { Company.create!(name: "Prairie-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Keeper',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  let!(:books) { build_dealer_books(company) }

  around { |ex| with_qbo_fixture { ex.run } }
  before { stub_claude(company) }

  it 'names the switch on an unlinked bank it will link, and nothing once linked' do
    chase = books[:banks][:chase]
    chase.update_columns(chart_of_account_id: nil)
    import = Accounting::QboMigration::Wizard.start!(company: company, user: user, cutover_date: QboMigrationHelpers::CUTOVER)
    Accounting::QboMigration::Wizard.new(import).update_banks!([{ qbo_account_id: '1', bank_account_id: chase.id }])

    get '/api/v1/bank_accounts', headers: headers
    row = JSON.parse(response.body)['bank_accounts'].find { |b| b['id'] == chase.id }
    expect(row['quickbooks_switch']).to include('migration_id' => import.id, 'cutover_date' => QboMigrationHelpers::CUTOVER.iso8601)
    expect(row['quickbooks_switch']['qbo_name']).to be_present

    chase.update_columns(chart_of_account_id: books[:chart]['1010'].id)
    get '/api/v1/bank_accounts', headers: headers
    expect(JSON.parse(response.body)['bank_accounts'].find { |b| b['id'] == chase.id }['quickbooks_switch']).to be_nil
  end
end

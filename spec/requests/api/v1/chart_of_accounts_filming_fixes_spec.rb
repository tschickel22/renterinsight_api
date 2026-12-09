# frozen_string_literal: true

require 'rails_helper'

# Found while filming "Your chart of accounts and registers" (2026-12-08).
RSpec.describe 'Chart of accounts: active filter, book balance, bank links, inactive posting', type: :request do
  let(:company) { Company.create!(name: "Coa-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "coa-#{SecureRandom.hex(4)}@example.com", first_name: 'C', last_name: 'A',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  def json = JSON.parse(response.body)

  let(:cash) do
    company.chart_of_accounts.create!(account_number: '1097', name: 'Night Cash', account_type: 'asset',
                                      normal_balance: 'debit', sub_type: 'bank')
  end
  let(:sales) { company.chart_of_accounts.create!(account_number: '4097', name: 'Night Sales', account_type: 'revenue', normal_balance: 'credit') }

  def entry(date, lines)
    je = company.journal_entries.build(entry_date: date, memo: 'Night')
    lines.each_with_index do |(acct, dr, cr), i|
      je.journal_entry_lines.build(chart_of_account: acct, debit_amount: dr, credit_amount: cr, position: i)
    end
    je.save!
    je
  end

  def tree_ids(nodes)
    nodes.flat_map { |n| [n['id']] + tree_ids(n['children'] || []) }
  end

  describe 'tree view' do
    let!(:parent) { company.chart_of_accounts.create!(account_number: '1096', name: 'Night Parent', account_type: 'asset', is_header: true) }
    let!(:old_child) do
      company.chart_of_accounts.create!(account_number: '1095', name: 'test', account_type: 'asset', parent: parent, is_active: false)
    end
    let!(:live_child) { company.chart_of_accounts.create!(account_number: '1094', name: 'Night Live', account_type: 'asset', parent: parent) }

    it 'leaves inactive accounts out of the Active tree, and shows only them (under their parent) in Inactive' do
      get '/api/v1/chart_of_accounts', params: { format: 'tree', is_active: true }, headers: headers
      expect(response).to have_http_status(:ok), response.body
      ids = tree_ids(json['tree'])
      expect(ids).to include(parent.id, live_child.id)
      expect(ids).not_to include(old_child.id)

      get '/api/v1/chart_of_accounts', params: { format: 'tree', is_active: false }, headers: headers
      ids = tree_ids(json['tree'])
      expect(ids).to include(parent.id, old_child.id)
      expect(ids).not_to include(live_child.id)

      get '/api/v1/chart_of_accounts', params: { format: 'tree', is_active: 'all' }, headers: headers
      expect(tree_ids(json['tree'])).to include(old_child.id, live_child.id)
    end
  end

  describe 'Book Balance' do
    it 'counts entries through today, as the register does, not entries dated later' do
      entry(Date.current - 3, [[cash, 100, 0], [sales, 0, 100]])
      entry(Date.current + 400, [[cash, 5000, 0], [sales, 0, 5000]])

      get '/api/v1/chart_of_accounts', params: { per_page: 1000, is_active: 'all' }, headers: headers
      row = json['items'].find { |a| a['id'] == cash.id }
      expect(row['balance'].to_d).to eq(100)

      get '/api/v1/chart_of_accounts', params: { format: 'tree', is_active: true }, headers: headers
      node = json['tree'].find { |a| a['id'] == cash.id }
      expect(node['balance'].to_d).to eq(100)

      get '/api/v1/accounting/register', params: { account_id: cash.id }, headers: headers
      expect(json['closing_balance']).to eq(100.0)
    end
  end

  describe 'bank accounts on one ledger account' do
    def bank(name, type, coa)
      company.bank_accounts.build(bank_name: name, account_type: type, account_purpose: 'sync_only', chart_of_account: coa)
    end

    it 'refuses a card on the ledger account a checking account uses, and the other way round' do
      bank('Operating Checking', 'checking', cash).save!
      card = bank('Company Credit Card', 'credit_card', cash)
      expect(card).not_to be_valid
      expect(card.errors[:chart_of_account_id].join).to include('Operating Checking')

      visa = company.chart_of_accounts.create!(account_number: '2096', name: 'Night Card', account_type: 'liability')
      bank('Store Card', 'credit_card', visa).save!
      expect(bank('Payroll Checking', 'checking', visa)).not_to be_valid
    end

    it 'lets two checking accounts share one, as one per location on a single cash account' do
      bank('Denver Checking', 'checking', cash).save!
      expect(bank('Boulder Checking', 'checking', cash)).to be_valid
    end

    it 'lets cards share one, as an employee card on its company card does' do
      visa = company.chart_of_accounts.create!(account_number: '2097', name: 'Night Visa', account_type: 'liability')
      bank('Company Visa', 'credit_card', visa).save!
      expect(bank('Employee Visa', 'credit_card', visa)).to be_valid
    end

    it 'does not judge a card and a bank already sharing when something else is edited' do
      first = bank('Operating Checking', 'checking', cash).tap(&:save!)
      second = bank('Company Credit Card', 'credit_card', nil).tap(&:save!)
      second.update_column(:chart_of_account_id, cash.id)
      expect(second.reload.update(bank_name: 'Company Card')).to be(true)
      expect(first.reload).to be_valid
    end
  end

  describe 'inactive accounts' do
    let!(:old) do
      company.chart_of_accounts.create!(account_number: '6097', name: 'Night Old Expense', account_type: 'expense', is_active: false)
    end

    it 'refuses a typed journal entry to an inactive account' do
      post '/api/v1/journal_entries', params: {
        journal_entry: { entry_date: Date.current.iso8601, memo: 'Typed',
                         journal_entry_lines_attributes: [
                           { chart_of_account_id: old.id, debit_amount: 10, credit_amount: 0 },
                           { chart_of_account_id: cash.id, debit_amount: 0, credit_amount: 10 }
                         ] }
      }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include('is inactive')
    end

    it 'still lets automatic postings and voids use it' do
      je = entry(Date.current, [[old, 10, 0], [cash, 0, 10]])
      expect(je).to be_persisted
      je.void!(user)
      expect(je.reload.is_void).to be(true)
    end
  end
end

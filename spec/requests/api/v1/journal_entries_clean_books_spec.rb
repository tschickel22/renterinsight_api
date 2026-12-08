# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource after bringing its year over from QuickBooks (2026-12-08):
# the year's expenses and income show among recorded expenses and income but
# cannot be changed one by one, the Journal Entries list shows entries made by
# hand, and a voided entry with its reversal is out of sight unless asked for.
RSpec.describe 'Journal entries read clean', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Book', last_name: 'Keeper', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:accounts) { company.chart_of_accounts.where(is_header: [false, nil]) }
  let(:cash) { accounts.where(account_type: 'asset').order(:account_number).first }
  let(:expense) { accounts.where(account_type: 'expense').order(:account_number).first }
  let(:import) do
    company.accounting_imports.create!(user: user, source_type: 'quickbooks_online', status: 'posted',
                                       cutover_date: Date.new(2026, 11, 30), import_config: { 'mode' => 'migration' })
  end

  def body = JSON.parse(response.body)

  def entry(date, amount, source_type: 'manual', source_entity: nil, memo: 'Entry')
    je = company.journal_entries.build(entry_date: date, memo: memo, source_type: source_type, source_entity: source_entity, posted_by: user)
    je.journal_entry_lines.build(chart_of_account: expense, debit_amount: amount, credit_amount: 0)
    je.journal_entry_lines.build(chart_of_account: cash, debit_amount: 0, credit_amount: amount)
    je.save!
    je
  end

  describe 'an expense brought over from QuickBooks' do
    let!(:imported) { entry(Date.new(2026, 3, 4), 120, source_type: 'quick_entry', source_entity: import, memo: 'QuickBooks Expense') }

    it 'is marked imported and cannot be edited, voided or deleted' do
      get '/api/v1/journal_entries', headers: headers, params: { source_type: 'quick_entry' }
      expect(body['items'].map { |e| [e['id'], e['imported_from_quickbooks']] }).to eq([[imported.id, true]])

      patch "/api/v1/journal_entries/#{imported.id}", headers: headers, params: { journal_entry: { memo: 'changed' } }.to_json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to match(/Imported from QuickBooks/)

      post "/api/v1/journal_entries/#{imported.id}/void", headers: headers
      expect(response).to have_http_status(:unprocessable_entity)

      delete "/api/v1/journal_entries/#{imported.id}", headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(imported.reload.memo).to eq('QuickBooks Expense')
      expect(imported.is_void).to be(false)
    end

    it 'leaves an expense recorded by hand editable' do
      own = entry(Date.new(2026, 12, 2), 50, source_type: 'quick_entry')
      patch "/api/v1/journal_entries/#{own.id}", headers: headers, params: { journal_entry: { memo: 'Fuel' } }.to_json
      expect(response).to have_http_status(:ok)
      expect(own.reload.memo).to eq('Fuel')
    end
  end

  describe 'voided entries' do
    let!(:kept) { entry(Date.new(2026, 11, 3), 75) }
    let!(:voided) { entry(Date.new(2026, 11, 30), 900).tap { |je| je.void!(user, entry_date: Date.new(2026, 11, 30)) } }

    it 'are left out of the list with their reversal when hidden, and shown otherwise' do
      get '/api/v1/journal_entries', headers: headers, params: { hide_voided: true }
      expect(body['items'].map { |e| e['id'] }).to eq([kept.id])

      get '/api/v1/journal_entries', headers: headers
      expect(body['items'].size).to eq(3)
    end

    it 'are left out of the counts and the dashboard, which lists entries made by hand' do
      system = entry(Date.new(2026, 11, 5), 30, source_type: 'auto')
      entry(Date.new(2026, 11, 6), 40, source_type: 'quick_entry')
      get '/api/v1/journal_entries', headers: headers, params: { source_type: 'manual', hide_voided: true }
      expect(body['meta']['stats']).to include('total' => 3, 'manual' => 1, 'auto' => 1, 'voided' => 1)

      recent = Accounting::DashboardService.new(company).send(:recent_entries)
      expect(recent.map { |e| e[:id] }).to eq([kept.id])
      expect(recent.map { |e| e[:id] }).not_to include(system.id)
    end

    it 'are left out of the general ledger when both halves fall in the period' do
      get '/api/v1/accounting/reports/general_ledger', headers: headers,
          params: { account_id: expense.id, start_date: '2026-11-01', end_date: '2026-11-30' }
      expect(body['transactions'].map { |t| t['journal_entry_id'] }).to eq([kept.id])
      expect(body['closing_balance'].to_d - body['opening_balance'].to_d).to eq(75)

      get '/api/v1/accounting/reports/general_ledger', headers: headers,
          params: { account_id: expense.id, start_date: '2026-11-01', end_date: '2026-11-30', show_voided: true }
      expect(body['transactions'].size).to eq(3)
    end
  end
end

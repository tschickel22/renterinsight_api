# frozen_string_literal: true

require 'rails_helper'

# Filming "Journal entries: make one, fix one" (2026-12-08): Delete showed on
# every entry but QuickBooks imports and the server took it. Auto-posted
# entries, void reversals and closed months could be deleted, and deleting a
# reversal brought the voided entry back into the ledger with no trace.
RSpec.describe 'Deleting journal entries', type: :request do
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

  def body = JSON.parse(response.body)

  def entry(date, amount, source_type: 'manual')
    je = company.journal_entries.build(entry_date: date, memo: 'Entry', source_type: source_type, posted_by: user)
    je.journal_entry_lines.build(chart_of_account: expense, debit_amount: amount, credit_amount: 0)
    je.journal_entry_lines.build(chart_of_account: cash, debit_amount: 0, credit_amount: amount)
    je.save!
    je
  end

  def close_october
    company.fiscal_periods.create!(fiscal_year: 2026, period_number: 10, start_date: Date.new(2026, 10, 1),
                                   end_date: Date.new(2026, 10, 31), status: 'closed')
  end

  it 'deletes an entry made by hand in an open month' do
    je = entry(Date.new(2026, 11, 4), 50)
    delete "/api/v1/journal_entries/#{je.id}", headers: headers
    expect(response).to have_http_status(:no_content)
    expect(JournalEntry.exists?(je.id)).to be(false)
  end

  # Tom, 2026-12-09: deleting a voided entry took its reversal with it and
  # erased the record that the void happened.
  it 'refuses a voided entry made by hand and keeps its reversal' do
    je = entry(Date.new(2026, 11, 4), 50)
    je.void!(user, entry_date: Date.new(2026, 11, 5))
    reversal_id = je.reload.reversed_by_id
    delete "/api/v1/journal_entries/#{je.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/voided/)
    expect(JournalEntry.where(id: [je.id, reversal_id]).count).to eq(2)
    expect(je.reload).to have_attributes(is_void: true, reversed_by_id: reversal_id)
  end

  it 'tells the lists which entries Delete works on' do
    open_entry = entry(Date.new(2026, 11, 4), 50)
    voided = entry(Date.new(2026, 11, 6), 20)
    voided.void!(user, entry_date: Date.new(2026, 11, 7))
    october = entry(Date.new(2026, 10, 14), 30)
    close_october
    auto = entry(Date.new(2026, 11, 8), 10, source_type: 'auto')

    get '/api/v1/journal_entries', params: { is_void: '' }, headers: headers
    flags = body['items'].to_h { |i| [i['id'], i['deletable']] }
    expect(flags[open_entry.id]).to be(true)
    expect(flags.values_at(voided.id, voided.reload.reversed_by_id, october.id, auto.id).compact).to all(be(false))

    get "/api/v1/journal_entries/#{voided.id}", headers: headers
    expect(body['deletable']).to be(false)
    get "/api/v1/journal_entries/#{open_entry.id}", headers: headers
    expect(body['deletable']).to be(true)
  end

  it 'refuses an auto-posted entry' do
    je = entry(Date.new(2026, 11, 4), 50, source_type: 'auto')
    delete "/api/v1/journal_entries/#{je.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/posted automatically/)
    expect(JournalEntry.exists?(je.id)).to be(true)
  end

  it 'refuses a reversal and leaves the original voided' do
    je = entry(Date.new(2026, 11, 4), 50)
    je.void!(user, entry_date: Date.new(2026, 11, 5))
    reversal = je.reload.reversed_by
    delete "/api/v1/journal_entries/#{reversal.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(JournalEntry.exists?(reversal.id)).to be(true)
    expect(je.reload).to have_attributes(is_void: true, reversed_by_id: reversal.id)
  end

  it 'refuses a locked entry' do
    je = entry(Date.new(2026, 11, 4), 50)
    je.update_columns(locked: true)
    delete "/api/v1/journal_entries/#{je.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(JournalEntry.exists?(je.id)).to be(true)
  end

  it 'refuses an entry in a closed month even when closing did not lock it' do
    je = entry(Date.new(2026, 10, 14), 50)
    close_october
    delete "/api/v1/journal_entries/#{je.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/closed period/)
    expect(JournalEntry.exists?(je.id)).to be(true)
  end

  it 'refuses a voided entry whose reversal is in a closed month' do
    je = entry(Date.new(2026, 9, 14), 50)
    je.void!(user, entry_date: Date.new(2026, 10, 2))
    close_october
    delete "/api/v1/journal_entries/#{je.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(JournalEntry.where(id: [je.id, je.reload.reversed_by_id]).count).to eq(2)
  end
end

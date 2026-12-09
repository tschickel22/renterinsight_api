# frozen_string_literal: true

require 'rails_helper'

# Filming "Close the month and the year" (2026-12-08): the Period Close page
# never learned a year was closed, a second close could post a second closing
# entry, a closed final month made Close Year fail with no reason, Closed By
# was always a dash, and reopening a month unlocked void reversals.
RSpec.describe 'Period close', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Book', last_name: 'Keeper', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:accounts) { company.chart_of_accounts.active.postable }
  let(:cash)     { accounts.where(account_type: 'asset', normal_balance: 'debit').order(:account_number).first }
  let(:revenue)  { accounts.where(account_type: 'revenue', normal_balance: 'credit').order(:account_number).first }
  let(:expense)  { accounts.where(account_type: 'expense').order(:account_number).first }
  let(:year) { Date.current.year - 1 }

  def body = JSON.parse(response.body)

  def post_entry(debit, credit, amount, date: Date.new(year, 6, 1))
    Accounting::ManualPostingService.new(company).post_simple!(
      debit_account: debit, credit_account: credit, amount: BigDecimal(amount.to_s),
      memo: 'test', entry_date: date
    )
  end

  before do
    skip 'seed has no retained earnings account' unless AccountingSettings.for_company(company)&.retained_earnings_account
  end

  it 'previews each account with its balance for the year' do
    post_entry(cash, revenue, 1000)
    post_entry(expense, cash, 300)

    get '/api/v1/accounting/year_end_close/preview', params: { fiscal_year: year }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(body['isClosed']).to be(false)
    expect(body['netIncome'].to_d).to eq(700)
    lines = body['closingEntries'].index_by { |l| l['accountId'] }
    expect(lines[revenue.id]['balance'].to_d).to eq(1000)
    expect(lines[expense.id]['balance'].to_d).to eq(300)
  end

  it 'reports a closed year and refuses to close it a second time' do
    FiscalPeriod.generate_for_year(company, year)
    post_entry(cash, revenue, 1000)

    post '/api/v1/accounting/year_end_close/execute', params: { fiscal_year: year }.to_json, headers: headers
    expect(response).to have_http_status(:ok)
    je_id = body['closingJournalEntry']['id']
    expect(body['isClosed']).to be(true)

    get '/api/v1/accounting/year_end_close/preview', params: { fiscal_year: year }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(body['isClosed']).to be(true)
    expect(body['closingJournalEntry']['id']).to eq(je_id)
    expect(body['closedAt']).to be_present

    # A month reopened after the close takes new activity; closing again
    # must not post a second closing entry on top of the first.
    company.fiscal_periods.find_by(fiscal_year: year, period_number: 6).reopen!
    post_entry(cash, revenue, 200)
    post '/api/v1/accounting/year_end_close/execute', params: { fiscal_year: year }.to_json, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/already closed/)
    expect(company.journal_entries.where(is_closing: true).count).to eq(1)
  end

  it 'lets a year close again once its closing entry is voided' do
    post_entry(cash, revenue, 1000)
    result = Accounting::YearEndCloseService.new(company).close_year!(year, user: user)
    result[:journal_entry].void!(user, entry_date: Date.new(year, 12, 31))

    expect(Accounting::YearEndCloseService.new(company).closing_entry(year)).to be_nil
  end

  it 'says which closed month stops the year from closing' do
    FiscalPeriod.generate_for_year(company, year)
    post_entry(cash, revenue, 1000)
    company.fiscal_periods.find_by(fiscal_year: year, period_number: 12).close!(user)

    post '/api/v1/accounting/year_end_close/execute', params: { fiscal_year: year }.to_json, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/Period 12 of #{year} is closed/)
  end

  it 'names who closed each period' do
    FiscalPeriod.generate_for_year(company, year)
    company.fiscal_periods.find_by(fiscal_year: year, period_number: 1).close!(user)

    get '/api/v1/fiscal_periods', params: { fiscal_year: year }, headers: headers
    p1 = body['items'].find { |p| p['period_number'] == 1 }
    expect(p1['closed_by']).to include('first_name' => 'Book', 'last_name' => 'Keeper')
    expect(body['items'].find { |p| p['period_number'] == 2 }['closed_by']).to be_nil
  end

  it 'keeps void reversals locked when a month is reopened' do
    company.accounting_settings&.update!(lock_period_on_close: true)
    FiscalPeriod.generate_for_year(company, year)
    je = post_entry(expense, cash, 50, date: Date.new(year, 3, 4))
    je.void!(user, entry_date: Date.new(year, 3, 5))
    reversal = je.reload.reversed_by
    march = company.fiscal_periods.find_by(fiscal_year: year, period_number: 3)
    march.close!(user)

    post "/api/v1/fiscal_periods/#{march.id}/reopen", headers: headers
    expect(response).to have_http_status(:ok)
    expect(reversal.reload.locked).to be(true)
    expect(je.reload.locked).to be(false)
  end
end

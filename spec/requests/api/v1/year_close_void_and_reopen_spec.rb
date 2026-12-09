# frozen_string_literal: true

require 'rails_helper'

# Ledger rules approved by Tom, 2026-12-09:
# - voiding a Year-End Close entry reversed it today, so the closed year kept
#   zero revenue and expense and could never be closed again with its real
#   numbers; the reversal is now dated the closing entry's own day.
# - Profit and Loss counted the closing entry, so a closed year showed no
#   profit. It leaves the close out; the Balance Sheet still counts it.
# - any user with accounting update could reopen a month of a closed year.
RSpec.describe 'Year close: void, reports and reopening', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'Book', last_name: 'Keeper', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:accounts) { company.chart_of_accounts.active.postable }
  let(:cash)     { accounts.where(account_type: 'asset', normal_balance: 'debit').order(:account_number).first }
  let(:revenue)  { accounts.where(account_type: 'revenue', normal_balance: 'credit').order(:account_number).first }
  let(:expense)  { accounts.where(account_type: 'expense').order(:account_number).first }
  let(:re_account) { AccountingSettings.for_company(company)&.retained_earnings_account }
  let(:year) { Date.current.year - 1 }
  let(:fy_end) { Date.new(year, 12, 31) }

  def body = JSON.parse(response.body)

  def auth(user)
    Rails.cache.clear
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end

  def staff_with(grants)
    Resource.seed_defaults
    Action.seed_defaults
    Scope.seed_defaults
    role = Role.create!(company_id: company.id, key: "r-#{SecureRandom.hex(3)}", name: 'Bookkeeper', tier: 'company', active: true)
    grants.each do |resource, actions|
      actions.each do |action|
        RolePermission.create!(role: role, resource: Resource.find_by!(key: resource), action: Action.find_by!(key: action),
                               scope: Scope.find_by!(key: 'all'), granted: true)
      end
    end
    u = company.users.create!(email: "s-#{SecureRandom.hex(4)}@example.com", first_name: 'S', last_name: 'T',
                              password: 'Pass1234!', role: 'user', status: 'active')
    u.user_role_assignments.create!(role: role, company_id: company.id, tier: 'company')
    u
  end

  def post_entry(debit, credit, amount, date: Date.new(year, 6, 1))
    Accounting::ManualPostingService.new(company).post_simple!(
      debit_account: debit, credit_account: credit, amount: BigDecimal(amount.to_s),
      memo: 'test', entry_date: date
    )
  end

  def close_year!
    FiscalPeriod.generate_for_year(company, year)
    post_entry(cash, revenue, 1000)
    post_entry(expense, cash, 300)
    Accounting::YearEndCloseService.new(company).close_year!(year, user: admin)[:journal_entry]
  end

  def pnl(start_date, end_date)
    Reports::ProfitAndLossReportService.new(company).generate(start_date: start_date, end_date: end_date)
  end

  def equity_total(as_of)
    Reports::BalanceSheetReportService.new(company).generate(as_of_date: as_of)
  end

  before do
    skip 'seed has no retained earnings account' unless re_account
  end

  it "shows a closed year's real revenue and expense on the Profit and Loss" do
    close_year!
    year_pnl = pnl(Date.new(year, 1, 1), fy_end)
    expect(year_pnl[:total_revenue]).to eq(1000)
    expect(year_pnl[:total_expenses] + year_pnl[:total_cogs]).to eq(300)
    expect(year_pnl[:net_income]).to eq(700)
    expect(pnl(Date.new(year, 12, 1), fy_end)[:net_income]).to eq(0)
  end

  it 'keeps the Balance Sheet right after the close: the profit is in Retained Earnings once' do
    close_year!
    [fy_end, Date.current].each do |as_of|
      sheet = equity_total(as_of)
      expect(sheet[:is_balanced]).to be(true)
      re_row = sheet[:equity].find { |r| r[:account_id] == re_account.id }
      expect(re_row[:amount]).to eq(700)
      expect(sheet[:equity].select { |r| r[:is_calculated] }.sum { |r| r[:amount] }).to eq(0)
    end
  end

  it 'reverses a voided closing entry on the year end, not today, though the year is closed' do
    closing = close_year!
    post "/api/v1/journal_entries/#{closing.id}/void", headers: auth(admin)
    expect(response).to have_http_status(:ok)
    reversal = closing.reload.reversed_by
    expect(reversal.entry_date).to eq(fy_end)

    # The year's profit is back in the year, not in Retained Earnings and
    # not in the current year.
    expect(pnl(Date.new(year, 1, 1), fy_end)[:net_income]).to eq(700)
    expect(pnl(Date.new(year + 1, 1, 1), Date.current)[:net_income]).to eq(0)
    sheet = equity_total(fy_end)
    expect(sheet[:is_balanced]).to be(true)
    expect(sheet[:equity].find { |r| r[:account_id] == re_account.id }&.dig(:amount).to_d).to eq(0)
    expect(sheet[:equity].find { |r| r[:account_name] == 'Current Year Earnings' }[:amount]).to eq(700)

    # It closes again with what the year earned, fresh activity included.
    company.fiscal_periods.find_by(fiscal_year: year, period_number: 12).reopen!
    post_entry(cash, revenue, 200, date: Date.new(year, 12, 15))
    result = Accounting::YearEndCloseService.new(company).close_year!(year, user: admin)
    expect(result[:net_income]).to eq(900)
  end

  it 'lets only a company admin void a closing entry' do
    closing = close_year!
    staff = staff_with('journal_entries' => %w[read update], 'accounting' => %w[read update])
    post "/api/v1/journal_entries/#{closing.id}/void", headers: auth(staff)
    expect(response).to have_http_status(:forbidden)
    expect(body['error']).to match(/company admin/)
    expect(closing.reload.is_void).to be(false)
  end

  describe 'reopening a month' do
    let(:staff) { staff_with('accounting' => %w[read update]) }

    it 'refuses staff a month of a closed year' do
      close_year!
      june = company.fiscal_periods.find_by(fiscal_year: year, period_number: 6)
      post "/api/v1/fiscal_periods/#{june.id}/reopen", headers: auth(staff)
      expect(response).to have_http_status(:forbidden)
      expect(body['error']).to match(/Only a company admin can reopen a month of a closed year/)
      expect(june.reload.status).to eq('closed')
    end

    it 'lets a company admin reopen a month of a closed year' do
      close_year!
      june = company.fiscal_periods.find_by(fiscal_year: year, period_number: 6)
      post "/api/v1/fiscal_periods/#{june.id}/reopen", headers: auth(admin)
      expect(response).to have_http_status(:ok)
      expect(june.reload.status).to eq('open')
    end

    it 'still lets staff reopen a month of a year that is not closed' do
      FiscalPeriod.generate_for_year(company, year)
      march = company.fiscal_periods.find_by(fiscal_year: year, period_number: 3)
      march.close!(admin)
      post "/api/v1/fiscal_periods/#{march.id}/reopen", headers: auth(staff)
      expect(response).to have_http_status(:ok)
      expect(march.reload.status).to eq('open')
    end
  end
end

# frozen_string_literal: true

require 'rails_helper'

# E78 steps 2 and 3: deposits taken before approval, and the approval screen
# recording the payment plan and money received at closing.
RSpec.describe 'Deal funding at approval', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') } # seeds the chart of accounts
  let(:dealer) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: dealer.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:account) { company.accounts.create!(name: 'Diaz') }
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:ar) do
    company.chart_of_accounts.create!(account_number: '1190', name: 'Accounts Receivable', account_type: 'asset',
                                      sub_type: 'accounts_receivable', normal_balance: 'debit')
  end
  let(:revenue) do
    company.chart_of_accounts.create!(account_number: '4090', name: 'Sales Revenue', account_type: 'revenue', normal_balance: 'credit')
  end
  let(:deposits) { company.chart_of_accounts.find_by!(account_number: '2410') }
  let(:bank_gl) { company.chart_of_accounts.where(account_type: 'asset', is_header: false).order(:account_number).first }
  let(:bank) { company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: bank_gl) }
  let(:deal) do
    company.deals.create!(location: location, name: 'Diaz home', account: account, selling_price: 100_000, home_cost: 1,
                          actual_close_date: Date.current, stage: 'closed_won', payment_type: 'financed',
                          lender_name: 'Triad', financed_amount: 80_000)
  end

  before do
    AccountingSettings.for_company(company).update!(default_ar_account: ar, default_sales_revenue_account: revenue, auto_post_deals: false)
  end

  def body = JSON.parse(response.body)

  def take_deposit(amount)
    post "/api/v1/deals/#{deal.id}/record_payment", headers: headers,
                                                   params: { amount: amount, bank_account_id: bank.id, payment_method: 'check' }.to_json
    expect(response).to have_http_status(:ok), response.body
    company.cash_receipts.find(body.dig('cash_receipt', 'id'))
  end

  def approve(funding)
    post "/api/v1/deal_approvals/#{deal.id}/approve", headers: headers, params: { funding: funding }.to_json
  end

  def balance(account_id, deal_id: nil)
    lines = JournalEntryLine.joins(:journal_entry).merge(JournalEntry.in_ledger)
                            .where(journal_entries: { company_id: company.id }, chart_of_account_id: account_id)
    lines = lines.where(deal_id: deal_id) if deal_id
    lines.sum('debit_amount - credit_amount').to_d
  end

  it 'holds a deposit before approval and applies it to the invoice at approval' do
    receipt = take_deposit(5000)
    expect(body['deposit']).to be(true)
    expect(receipt).to have_attributes(deal_id: deal.id, amount_unapplied: 5000)
    expect(balance(deposits.id, deal_id: deal.id)).to eq(-5000)
    expect(balance(ar.id)).to eq(0)

    get "/api/v1/deal_approvals/#{deal.id}", headers: headers
    expect(body['funding']).to include('deposits_total' => 5000.0,
                                       'default_plan' => include('type' => 'financed', 'lender_amount' => 80_000.0))

    approve(plan: { type: 'financed', lender_amount: 80_000, lender_due_date: (Date.current + 20).to_s },
            receipts: [{ amount: 15_000, payment_date: Date.current.to_s, payment_method: 'wire', bank_account_id: bank.id }])
    expect(response).to have_http_status(:ok), response.body
    expect(body['funding']).to include('total' => 100_000.0, 'received' => 20_000.0, 'owed' => 80_000.0, 'errors' => [])

    invoice = company.invoices.find(deal.reload.deal_invoice_id)
    draws = invoice.draw_schedule['draws']
    expect(draws.map { |d| [d['description'], d['amount'], d['status']] })
      .to eq([['Down payment', 20_000.0, 'paid'], ['Lender funding, Triad', 80_000.0, 'pending']])
    expect(receipt.reload.amount_unapplied).to eq(0)
    expect(balance(deposits.id, deal_id: deal.id)).to eq(0)
    expect(balance(ar.id)).to eq(80_000) # 100,000 booked, 5,000 deposit and 15,000 at closing applied

    get '/api/v1/accounting/reports/deal_funding', headers: headers
    row = body['deals'].find { |r| r['id'] == deal.id }
    expect(row).to include('received' => 20_000.0, 'owed' => 80_000.0, 'books_check' => 'ok', 'status' => 'open')
    expect(row['next_draw']).to include('description' => 'Lender funding, Triad')
  end

  it 'keeps an overpayment at closing on the deal as a deposit' do
    approve(plan: { type: 'single', due_date: Date.current.to_s },
            receipts: [{ amount: 100_500, payment_date: Date.current.to_s, bank_account_id: bank.id }])
    expect(response).to have_http_status(:ok), response.body
    expect(body['funding']).to include('owed' => 0.0)
    expect(company.cash_receipts.where(deal_id: deal.id).sum(:amount_unapplied)).to eq(500)
    expect(company.invoices.find(deal.reload.deal_invoice_id).draw_schedule).to be_blank
  end

  it 'stops the approval before posting when a payment row is wrong' do
    approve(plan: { type: 'single' }, receipts: [{ amount: 1000, bank_account_id: 0 }])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/bank account/)
    expect(deal.reload.gl_posted_at).to be_nil

    approve(plan: { type: 'draws', template_id: 0 })
    expect(response).to have_http_status(:unprocessable_entity)
    expect(deal.reload.gl_posted_at).to be_nil
  end

  it 'undoes an applied deposit when the receipt is voided' do
    receipt = take_deposit(5000)
    approve(plan: { type: 'single' })
    invoice = company.invoices.find(deal.reload.deal_invoice_id)
    expect(invoice.amount_due).to eq(95_000)

    receipt.reload.void!
    expect(invoice.reload.amount_due).to eq(100_000)
    expect(balance(ar.id)).to eq(100_000)
    expect(balance(deposits.id, deal_id: deal.id)).to eq(0)
  end

  it 'invoices an approved deal that has none when a payment is recorded' do
    expect(Accounting::DealAccountingService.new(deal).post_closing_entries!(user: dealer)).to include(success: true)
    take_deposit(1000)
    expect(body['deposit']).to be(false)
    expect(company.invoices.find(deal.reload.deal_invoice_id).amount_paid).to eq(1000)
  end

  it 'refuses a deposits account that is not a liability that takes postings' do
    settings = AccountingSettings.for_company(company)
    expect(settings.update(customer_deposits_account_id: ar.id)).to be(false)
    header = company.chart_of_accounts.find_by!(account_number: '2400')
    expect(settings.update(customer_deposits_account_id: header.id)).to be(false)
    expect(settings.update(customer_deposits_account_id: deposits.id)).to be(true)
  end

  describe 'Record Income for a customer with a deal' do
    let(:contact) { company.contacts.create!(first_name: 'Ana', last_name: 'Diaz', email: "ana-#{SecureRandom.hex(3)}@example.com") }

    def record_income(**extra)
      post '/api/v1/record-transactions', headers: headers, params: {
        type: 'income', amount: 3000, payment_account_id: bank_gl.id, category_account_id: revenue.id
      }.merge(extra).to_json
    end

    before { bank && deal.update!(contact: contact) }

    it 'lists the deal and records the money on it instead of as revenue' do
      get '/api/v1/deals/open_balances', headers: headers, params: { contact_id: contact.id }
      expect(body['deals'].map { |d| [d['id'], d['takes']] }).to eq([[deal.id, 'deposit']])

      record_income(apply_to_deal_id: deal.id, category_account_id: nil)
      expect(response).to have_http_status(:created), response.body
      expect(body['deal_payment']).to include('held' => 3000.0)
      expect(balance(revenue.id)).to eq(0)
      expect(balance(deposits.id, deal_id: deal.id)).to eq(-3000)

      approve(plan: { type: 'single' })
      get '/api/v1/deals/open_balances', headers: headers, params: { contact_id: contact.id }
      expect(body['deals'].first).to include('takes' => 'payment', 'owed' => 97_000.0)

      record_income(apply_to_deal_id: deal.id)
      expect(body['deal_payment']).to include('applied' => 3000.0, 'owed' => 94_000.0)
      expect(balance(revenue.id)).to eq(-100_000) # only the sale, nothing from the payments
    end

    it 'refuses a deposit account that is not a bank account, and another company\'s deal' do
      record_income(apply_to_deal_id: deal.id, payment_account_id: revenue.id)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to match(/bank account/)

      other = create(:company)
      record_income(apply_to_deal_id: other.deals.create!(name: 'X', account: other.accounts.create!(name: 'Y')).id)
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  it 'refuses a bank account linked to receivables' do
    linked_to_ar = company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: ar)
    post "/api/v1/deals/#{deal.id}/record_payment", headers: headers, params: { amount: 500, bank_account_id: linked_to_ar.id }.to_json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/receivables account/)
    expect(company.cash_receipts.where(deal_id: deal.id)).to be_empty
  end

  it 'ages each draw by its own date and totals what lenders owe' do
    approve(plan: { type: 'financed', lender_amount: 80_000, lender_due_date: (Date.current + 20).to_s },
            receipts: [{ amount: 5000, payment_date: Date.current.to_s, bank_account_id: bank.id }])
    expect(response).to have_http_status(:ok), response.body
    invoice = company.invoices.find(deal.reload.deal_invoice_id)
    # The customer's share was due 45 days ago; the lender's is due in 20.
    schedule = invoice.draw_schedule.deep_dup
    schedule['draws'][0]['due_date'] = (Date.current - 45).to_s
    invoice.update_column(:draw_schedule, schedule)

    aging = Reports::ArAgingReportService.new(company).generate
    rows = aging[:buckets].flat_map { |k, b| b[:items].select { |i| i[:id] == invoice.id }.map { |i| [k, i[:draw], i[:balance_due].to_f] } }
    expect(rows).to contain_exactly([:days_31_60, 'Down payment', 15_000.0], [:current, 'Lender funding, Triad', 80_000.0])

    get '/api/v1/accounting/reports/deal_funding', headers: headers
    expect(body['summary']).to include('lender_pending' => 80_000.0, 'lender_pending_deals' => 1, 'lender_overdue' => 0.0)
    expect(body['summary']['lenders']).to eq([{ 'name' => 'Triad', 'pending' => 80_000.0, 'deals' => 1 }])

    get '/api/v1/accounting/reports/deal_funding', headers: headers, params: { lender: 'Someone else' }
    expect(body['deals']).to be_empty
  end

  describe 'an approved deal edited afterwards' do
    before do
      approve(plan: { type: 'single' })
      expect(response).to have_http_status(:ok), response.body
    end

    let(:invoice) { company.invoices.find(deal.reload.deal_invoice_id) }

    it 'posts the difference and bills it when a product is added' do
      expect(invoice.total).to eq(100_000)
      post "/api/crm/deals/#{deal.id}/products", headers: headers,
                                                 params: { product: { product_name: 'Skirting', quantity: 1, unit_price: 3000, notes: 'category:accessory' } }.to_json
      expect(response).to have_http_status(:created), response.body

      expect(invoice.reload.total).to eq(103_000)
      expect(balance(ar.id)).to eq(103_000)
      get '/api/v1/accounting/reports/deal_funding', headers: headers
      expect(body['deals'].find { |r| r['id'] == deal.id }).to include('owed' => 103_000.0, 'books_check' => 'ok')
    end

    it 'posts one entry when Edit Deal replaces the lines, none when they are the same' do
      lines = [{ product_name: 'Skirting', quantity: 1, unit_price: 3000, notes: 'category:accessory' }]
      post "/api/crm/deals/#{deal.id}/products/bulk_create", headers: headers, params: { products: lines, replace: true }.to_json
      expect(response).to have_http_status(:created), response.body
      entries = company.journal_entries.count

      post "/api/crm/deals/#{deal.id}/products/bulk_create", headers: headers, params: { products: lines, replace: true }.to_json
      expect(company.journal_entries.count).to eq(entries)
      expect(deal.reload.deal_products.count).to eq(1)
      expect(invoice.reload.total).to eq(103_000)
    end

    it 'leaves the books and invoice alone when nothing about money changed' do
      entries = company.journal_entries.count
      patch "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { notes: 'Called the buyer' } }.to_json
      expect(response).to have_http_status(:ok), response.body
      expect(company.journal_entries.count).to eq(entries)
      expect(invoice.reload.total).to eq(100_000)
    end
  end

  it "shows the customer's payments on the project and in Project Profitability" do
    project = company.projects.create!(name: 'Diaz set', status: 'active', deal: deal)
    approve(plan: { type: 'single' }, receipts: [{ amount: 25_000, payment_date: Date.current.to_s, bank_account_id: bank.id }])
    expect(response).to have_http_status(:ok), response.body

    get "/api/v1/projects/#{project.id}/cost_items/summary", headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(body['customer_payments']).to include('deal_amount' => 100_000.0, 'received' => 25_000.0, 'owed' => 75_000.0)

    get '/api/v1/accounting/reports/project_profitability', headers: headers
    row = body['projects'].find { |r| r['id'] == project.id }
    expect(row).to include('received' => 25_000.0, 'owed' => 75_000.0)
  end

  describe 'an invoice made by hand on the deal before approval' do
    let(:contact) { company.contacts.create!(first_name: 'Ana', last_name: 'Diaz', email: 'ana@example.com') }

    def hand_invoice(amount)
      AccountingSettings.for_company(company).update!(auto_post_invoices: true)
      inv = company.invoices.create!(location: location, contact: contact, deal: deal, invoice_date: Date.current, status: 'draft')
      inv.invoice_items.create!(description: 'Home', quantity: 1, rate: amount)
      inv.save!
      inv.update!(status: 'sent')
      Accounting::InvoicePostingService.new(inv.reload).post! # after_commit never runs in transactional specs
      inv.reload
    end

    it 'shows it on the approval screen' do
      inv = hand_invoice(100_000)
      get "/api/v1/deal_approvals/#{deal.id}", headers: headers
      expect(body.dig('funding', 'other_invoices'))
        .to match([include('id' => inv.id, 'total' => 100_000.0, 'amount_paid' => 0.0, 'can_replace' => true)])
    end

    it 'cancels it and reverses its entry when approval replaces it, so the sale is booked once' do
      inv = hand_invoice(100_000)
      expect(balance(ar.id)).to eq(100_000)

      approve(plan: { type: 'single', due_date: Date.current.to_s }, replace_invoice_ids: [inv.id])
      expect(response).to have_http_status(:ok), response.body
      expect(body['replaced_invoices']).to eq([inv.invoice_number])
      expect(inv.reload.status).to eq('cancelled')
      expect(deal.reload.deal_invoice_id).not_to eq(inv.id)
      expect(balance(ar.id)).to eq(100_000)
      expect(balance(revenue.id)).to eq(-100_000)
    end

    it 'leaves it alone when approval is not told to replace it' do
      inv = hand_invoice(2_500)
      approve(plan: { type: 'single', due_date: Date.current.to_s })
      expect(response).to have_http_status(:ok), response.body
      expect(inv.reload.status).to eq('sent')
      expect(balance(ar.id)).to eq(102_500)
    end

    it 'refuses to replace an invoice with money on it, before anything posts' do
      inv = hand_invoice(100_000)
      inv.update_columns(amount_paid: 1_000)
      approve(plan: { type: 'single', due_date: Date.current.to_s }, replace_invoice_ids: [inv.id])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to include('has money on it')
      expect(deal.reload.gl_posted?).to be(false)
    end

    # Easy Homesource: INV-001000 (Nieves) and INV-001001 (Williams) were made
    # by hand, posted and paid in part before their deals were approved.
    # Approving booked the sale again with no way out; now the deal takes the
    # invoice over and the sale is booked once.
    it 'takes over a paid invoice that bills the sale, so the sale is booked once and its payment stays' do
      inv = hand_invoice(100_000)
      inv.update_columns(amount_paid: 30_000, amount_due: 70_000, status: 'partial')
      get "/api/v1/deal_approvals/#{deal.id}", headers: headers
      expect(body.dig('funding', 'other_invoices')).to match([include('id' => inv.id, 'can_replace' => false, 'can_adopt' => true)])

      approve(plan: { type: 'single', due_date: Date.current.to_s }, adopt_invoice_id: inv.id)
      expect(response).to have_http_status(:ok), response.body
      expect(body['adopted_invoice']).to eq(inv.invoice_number)
      expect(deal.reload.deal_invoice_id).to eq(inv.id)
      expect(company.invoices.where(deal_id: deal.id).where.not(status: 'cancelled').count).to eq(1)
      expect(inv.reload.amount_paid).to eq(30_000)
      expect(balance(ar.id)).to eq(100_000)
      expect(balance(revenue.id)).to eq(-100_000)
      expect(company.journal_entries.where(source_entity_type: 'Invoice', source_entity_id: inv.id, is_void: true).count).to eq(1)
    end

    it 'books the sale twice when a paid sale invoice is left as it is (the approver was warned)' do
      inv = hand_invoice(100_000)
      inv.update_columns(amount_paid: 30_000)
      approve(plan: { type: 'single', due_date: Date.current.to_s })
      expect(balance(ar.id)).to eq(200_000)
    end

    it 'refuses to take over an invoice it is also cancelling' do
      inv = hand_invoice(100_000)
      approve(plan: { type: 'single', due_date: Date.current.to_s }, replace_invoice_ids: [inv.id], adopt_invoice_id: inv.id)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(deal.reload.gl_posted?).to be(false)
    end
  end
end

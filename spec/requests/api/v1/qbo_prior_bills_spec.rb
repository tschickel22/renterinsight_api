# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('spec/support/qbo_migration_helpers')

# Going live: bills already in DealerTide and dated on or before the cutover,
# each answered before posting (Accounting::QboMigration::PriorBills). Before
# this a bill entered in both systems came over twice and the help told the
# dealer to delete one by hand (2026-12-08).
RSpec.describe 'QuickBooks switch: bills already here before the cutover', type: :request do
  include QboMigrationHelpers

  let(:company) { Company.create!(name: "Prairie-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Keeper',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  let!(:books) { build_dealer_books(company) }
  let(:base) { '/api/v1/accounting_imports' }
  let(:expense) { company.chart_of_accounts.find_by!(account_type: 'expense', is_header: [false, nil]) }
  let(:clayton) { company.vendors.create!(name: 'Clayton Supply Co', quickbooks_id: '201') }
  let(:plumber) { company.vendors.create!(name: 'Local Plumber') }

  around { |ex| with_qbo_fixture { ex.run } }
  before { stub_claude(company) }

  def json = JSON.parse(response.body)

  def bill(vendor, date, amount, ref, status: 'pending')
    b = company.bills.build(vendor: vendor, vendor_name: vendor.name, bill_date: date, status: 'draft', reference_number: ref,
                            ap_account_id: books[:chart]['2010'].id, tax_amount: 0)
    b.bill_line_items.build(chart_of_account_id: expense.id, amount: amount, description: 'Parts')
    b.save!
    b.update!(status: status) unless status == 'draft'
    b.reload
  end

  def start_live
    post "#{base}/migrations", params: { cutover_date: '2026-09-30' }, headers: headers, as: :json
    id = json.dig('migration', 'id')
    drive_to_ready(Accounting::QboMigration::Wizard.new(company.accounting_imports.find(id)), books)
    id
  end

  def entry(b) = b.reload.journal_entry

  it 'asks about each bill, then matches, closes, keeps or voids it when going live, and rolls back' do
    same = bill(clayton, Date.new(2026, 9, 2), 3450, 'CS-88213')     # QuickBooks bill 501
    paid = bill(plumber, Date.new(2026, 9, 10), 300, 'P-1')          # paid in QuickBooks
    kept = bill(plumber, Date.new(2026, 9, 15), 400, 'P-2')          # never entered in QuickBooks
    test = bill(plumber, Date.new(2026, 9, 18), 50, 'TEST')          # not a real bill
    later = bill(plumber, Date.new(2026, 10, 5), 900, 'P-3')         # after the cutover
    expect([same, paid, kept, test, later].map { |b| entry(b) }).to all(be_present)
    id = start_live

    get "#{base}/#{id}/migration", headers: headers
    expect(json['migration']['steps']['prior_bills']).to include('done' => false, 'total' => 4, 'answered' => 0)
    expect(json['migration']['blockers']).to include(match(/4 bills already in .+ and dated on or before the cutover/))

    get "#{base}/#{id}/prior_bills", headers: headers
    rows = json['bills'].index_by { |r| r['bill_id'] }
    expect(rows.keys).to match_array([same, paid, kept, test].map(&:id))
    expect(rows[same.id]['suggestion']).to include('answer' => 'same', 'qbo_external_id' => '501')

    put "#{base}/#{id}/prior_bills", params: { answers: [{ answer: 'accept_suggestions' },
                                                         { bill_id: paid.id, answer: 'paid' },
                                                         { bill_id: kept.id, answer: 'keep' },
                                                         { bill_id: test.id, answer: 'cancel' }] },
                                     headers: headers, as: :json
    expect(json['counts']).to include('answered' => 4, 'problems' => 0)

    get "#{base}/#{id}/preview", headers: headers
    settled = json['settlement']['entries'].map { |e| e['id'] }
    expect(settled).to include(entry(same).id, entry(paid).id, entry(test).id)
    expect(settled).not_to include(entry(kept).id, entry(later).id)

    post "#{base}/#{id}/post", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(json['results']['prior_bills']).to include('matched' => 1, 'paid' => 1, 'cancelled' => 1, 'kept' => 1)

    # Matched: QuickBooks 501 is this bill, not a second one.
    expect(same.reload.quickbooks_id).to eq('501')
    expect(company.bills.where(quickbooks_id: '501').count).to eq(1)
    expect(entry(same).is_void).to be(true)
    # Paid in QuickBooks: closed by a payment that does not post.
    expect(paid.reload).to have_attributes(status: 'paid', balance_due: 0)
    off_books = paid.bill_payments.last
    expect(off_books).to have_attributes(journal_entry_id: nil, payment_method: 'other')
    expect(off_books.memo).to match(/Paid in QuickBooks/)
    expect(entry(paid).is_void).to be(true)
    # Kept and later: untouched.
    expect(entry(kept).is_void).to be(false)
    expect(kept.reload.balance_due).to eq(400)
    expect(entry(later).is_void).to be(false)
    # Voided.
    expect(test.reload.status).to eq('void')

    post "#{base}/#{id}/rollback", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(same.reload.quickbooks_id).to be_nil
    expect(paid.reload).to have_attributes(status: 'pending', balance_due: 300)
    expect(paid.bill_payments.count).to eq(0)
    expect(test.reload.status).to eq('pending')
    expect(entry(paid).is_void).to be(false)
  end

  it 'takes a matched bill down to what QuickBooks owed when it owed more here' do
    mine = bill(clayton, Date.new(2026, 9, 2), 3600, 'CS-88213')
    id = start_live
    put "#{base}/#{id}/prior_bills", params: { answers: [{ bill_id: mine.id, answer: 'same', qbo_external_id: '501' }] },
                                     headers: headers, as: :json
    # QuickBooks 501 owes 3,450 less Clayton's 500 vendor credit: 2,950.
    expect(json['bills'].first['difference']).to eq(650.0)
    get "#{base}/#{id}/preview", headers: headers
    post "#{base}/#{id}/post", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(mine.reload).to have_attributes(quickbooks_id: '501', balance_due: 2950, status: 'partially_paid')
  end

  it 'will not settle a draft as QuickBooks\', and has no step when nothing is dated before the cutover' do
    draft = bill(plumber, Date.new(2026, 9, 20), 75, 'D-1', status: 'draft')
    id = start_live
    put "#{base}/#{id}/prior_bills", params: { answers: [{ bill_id: draft.id, answer: 'paid' }] }, headers: headers, as: :json
    expect(json['bills'].first['problems']).to include(match(/Approve it first/))

    draft.update_columns(bill_date: Date.new(2026, 10, 2))
    get "#{base}/#{id}/migration", headers: headers
    expect(json['migration']['steps']).not_to have_key('prior_bills')
  end
end

# frozen_string_literal: true

require 'rails_helper'

# A stand-alone invoice used to credit every line without a mapping to the
# default sales revenue account, so setup, skirting and a doc fee billed on
# their own were booked as home sales. Each line now goes where deal closing
# would put it (Tom, 2026-12-09).
RSpec.describe Accounting::InvoicePostingService, 'line revenue accounts' do
  let(:company)  { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:location) { company.locations.create!(name: "Loc-#{SecureRandom.hex(3)}", timezone: 'UTC') }
  let(:contact)  { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(3)}@example.com") }
  let(:accounts) { company.chart_of_accounts.where(is_header: [false, nil]) }
  let(:settings) { AccountingSettings.for_company(company) }
  let(:default_revenue) { accounts.find_by!(account_number: '4010') }

  before do
    ar = settings.default_ar_account || accounts.where('name ILIKE ?', '%receivable%').first
    settings.update!(default_ar_account: ar, default_sales_revenue_account: default_revenue, auto_post_invoices: true)
  end

  def acct(number) = company.chart_of_accounts.find_by!(account_number: number)

  def credited(je, number)
    je.journal_entry_lines.select { |l| l.chart_of_account_id == acct(number).id }.sum { |l| l.credit_amount.to_d - l.debit_amount.to_d }
  end

  def posted(lines, **attrs)
    inv = company.invoices.create!({ location: location, contact: contact, invoice_date: Date.current, status: 'draft' }.merge(attrs))
    lines.each { |l| inv.invoice_items.create!({ quantity: 1 }.merge(l)) }
    inv.save!
    inv.update_columns(status: 'sent')
    Accounting::InvoicePostingService.new(inv.reload).post!
  end

  it 'credits setup, skirting and labor to delivery income, land to land sales and a doc fee to document fees' do
    je = posted([
      { description: 'Delivery and set', rate: 6500, category: 'service' },
      { description: 'Vinyl skirting', rate: 2400, category: 'accessory' },
      { description: 'Setup labor', rate: 600, item_type: 'labor' },
      { description: 'Lot 14', rate: 30_000, category: 'land' },
      { description: 'Doc Fee', rate: 300, category: 'fee' }
    ])

    expect(je).to be_present
    expect(credited(je, '4300')).to eq(9500)    # Delivery & Setup Income
    expect(credited(je, '4030')).to eq(30_000)  # Land/Lot Sales
    expect(credited(je, '4520')).to eq(300)     # Document Fees
    expect(credited(je, '4010')).to eq(0)
  end

  it 'keeps the home itself and F&I products on the default sales revenue account' do
    je = posted([
      { description: '2026 Champion 3 bed', rate: 90_000, category: 'home' },
      { description: '5 year service contract', rate: 1200 }
    ])

    expect(credited(je, '4010')).to eq(91_200)
  end

  it 'still lets a Location mapping win over the name lookup' do
    mapped = acct('4510') # Late Fees: any revenue account the name lookup would never pick
    company.account_links.create!(linkable_type: 'Location', linkable_id: location.id, link_purpose: 'revenue', chart_of_account: mapped)

    je = posted([{ description: 'Delivery and set', rate: 6500, category: 'service' }])

    expect(je.journal_entry_lines.find { |l| l.credit_amount.to_d == 6500 }.chart_of_account_id).to eq(mapped.id)
  end

  it 'leaves a service ticket invoice on its mapping or the default' do
    je = posted([{ description: 'Setup labor', rate: 400, item_type: 'labor' }], source_type: 'ServiceTicket', source_id: 0)

    expect(credited(je, '4010')).to eq(400)
  end
end

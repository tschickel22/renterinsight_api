# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource's deal 600 (2026-12-07): saving Edit Deal recreates every
# line, and the closed deal's draft invoice was then summed from the deleted
# lines and the new ones together, so INV-001002 billed 172,200 on a 158,200
# deal (Delivery twice). Four of their drafts were off the same evening.
RSpec.describe 'A closed deal saved again keeps its draft invoice right', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Walker', email: "pat-#{SecureRandom.hex(3)}@example.com") }
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:deal) { company.deals.create!(name: 'Tumblebrook', contact_id: buyer.id, location: location) }

  def lines
    [{ product_name: 'Clayton Boujee XL 2', quantity: 1, unit_price: 140_000, tax: 4200, notes: 'category:home, source:home' },
     { product_name: 'Delivery', quantity: 1, unit_price: 14_000, notes: 'category:fee' }]
  end

  def save_lines
    post "/api/crm/deals/#{deal.id}/products/bulk_create", headers: headers, params: { products: lines, replace: true }.to_json
    expect(response).to have_http_status(:created), response.body
  end

  it 'bills what the deal adds up to after every save' do
    AccountingSettings.for_company(company).update!(auto_post_deals: false)
    save_lines
    deal.reload.update!(stage: 'closed_won')
    invoice = company.invoices.find_by!(source_type: 'Deal', source_id: deal.id, status: 'draft')
    expected = DealInvoiceService.new(Deal.find(deal.id)).send(:pending_total)
    expect(invoice.reload.total).to eq(expected)

    save_lines
    save_lines

    expect(invoice.reload.total).to eq(expected)
    expect(invoice.invoice_items.sole.amount).to eq(expected)
  end

  # D-000008, D-000009 and D-000021: closed first, home line added after. The
  # price froze blank, and approval would have booked 0 (or only the fee line).
  it 'takes the price from a home line added after the deal closed' do
    AccountingSettings.for_company(company).update!(auto_post_deals: false)
    deal.update!(stage: 'closed_won')
    expect(deal.reload.selling_price.to_d).to eq(0)

    save_lines

    expect(deal.reload.selling_price).to eq(140_000)
    invoice = company.invoices.find_by!(source_type: 'Deal', source_id: deal.id, status: 'draft')
    expect(invoice.total).to be >= 154_000
  end

  it 'keeps a closed price when the home line changes' do
    AccountingSettings.for_company(company).update!(auto_post_deals: false)
    save_lines
    deal.reload.update!(stage: 'closed_won')
    post "/api/crm/deals/#{deal.id}/products/bulk_create", headers: headers,
         params: { products: [lines.first.merge(unit_price: 150_000), lines.last], replace: true }.to_json
    expect(deal.reload.selling_price).to eq(140_000)
  end

  # D-000030 Nieves: INV-001000 was made by hand on the deal, and closing it
  # added INV-001005 beside it.
  it 'makes no draft when the deal already has its sale invoice' do
    AccountingSettings.for_company(company).update!(auto_post_deals: false)
    save_lines
    manual = company.invoices.create!(location: location, contact: buyer, deal: deal, invoice_number: "INV-#{SecureRandom.hex(3)}",
                                      invoice_date: Date.current, due_date: Date.current + 30, status: 'sent')
    deal.reload.update!(stage: 'closed_won')

    expect(company.invoices.where(deal_id: deal.id).where.not(id: manual.id)).to be_empty
  end
end

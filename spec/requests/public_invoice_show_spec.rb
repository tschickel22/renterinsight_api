# frozen_string_literal: true

require 'rails_helper'

# GET /invoice/:token failed on every call: it asked the company for a
# logo_url it did not have (found 2026-12-09).
RSpec.describe 'Public invoice page', type: :request do
  let(:company) { create(:company) }
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }

  it 'shows the invoice with the company logo and no pay link' do
    Setting.set('Company', company.id, 'branding', { 'logo' => 'https://example.com/logo.png' })
    inv = company.invoices.create!(location: location, invoice_number: 'INV-PUB1', invoice_date: Date.current,
                                   due_date: Date.current + 30, status: 'sent',
                                   invoice_items_attributes: [{ description: 'Home', quantity: 1, rate: 1000 }])
    get "/invoice/#{inv.public_token}"
    expect(response).to have_http_status(:ok), response.body
    data = JSON.parse(response.body)['invoice']
    expect(data['company']['logo_url']).to eq('https://example.com/logo.png')
    expect(data['payment_url']).to be_nil
  end
end

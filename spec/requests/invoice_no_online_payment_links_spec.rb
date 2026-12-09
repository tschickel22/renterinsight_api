# frozen_string_literal: true

require 'rails_helper'

# DealerTide has no live payment processor (Zego/PayLease is wired up but not
# live). Until one is, no invoice offers the customer a way to pay online: not
# the invoice email, not the receipt, not a text, not the public invoice page,
# not the buyer portal. OnlinePayments is the one switch (Tom, 2026-12-09).
RSpec.describe 'Invoices offer no online payment link', type: :request do
  let(:company)  { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing', external_payments_id: 'PM-123') }
  let(:location) { company.locations.create!(name: "Loc-#{SecureRandom.hex(3)}", timezone: 'UTC') }
  let(:contact)  { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(3)}@example.com", phone: '5555550100') }
  let(:invoice) do
    inv = company.invoices.create!(location: location, contact: contact, invoice_date: Date.current, due_date: Date.current + 14, status: 'draft')
    inv.invoice_items.create!(description: 'Vinyl skirting', quantity: 1, rate: 2400)
    inv.save!
    inv.update_columns(status: 'sent')
    inv.reload
  end

  around do |ex|
    saved = ENV['ONLINE_PAYMENTS_LIVE']
    ENV.delete('ONLINE_PAYMENTS_LIVE')
    ex.run
  ensure
    saved.nil? ? ENV.delete('ONLINE_PAYMENTS_LIVE') : ENV['ONLINE_PAYMENTS_LIVE'] = saved
  end

  it 'is off even for a company that has a processor account, until a processor is live' do
    expect(OnlinePayments.enabled?(company)).to be(false)
    expect(OnlinePayments.for_invoice?(invoice)).to be(false)

    ENV['ONLINE_PAYMENTS_LIVE'] = 'true'
    expect(OnlinePayments.for_invoice?(invoice)).to be(true)
  end

  it 'sends an invoice email with no pay button or pay wording' do
    mail = InvoiceMailer.invoice_email(invoice)
    html = mail.html_part&.body&.decoded || mail.body.decoded
    text = mail.text_part&.body&.decoded || ''

    [html, text].each do |body|
      expect(body).not_to match(/pay invoice|pay online|make a payment|pay now/i)
    end
    expect(html).to include('View Invoice')
  end

  it 'sends a receipt with no link to make another payment' do
    payment = company.payments.create!(amount: 100, payment_date: Date.current, payment_type: 'one_time', status: 'completed', payer: contact, processed_at: Time.current)
    allow(payment).to receive(:payment_method).and_return(instance_double(PaymentMethod, method_type: 'ach', present?: true))
    mail = InvoiceMailer.payment_receipt(invoice, payment)
    expect(mail.body.encoded).not_to match(/make another payment/i)
  end

  it 'texts a link to view the invoice, never to pay it' do
    message = SmsService.new(company: company).send(:invoice_template, invoice)
    expect(message).to include('View it:')
    expect(message).not_to include('Pay online')
  end

  it 'shows the public invoice page without a payment form and refuses a payment posted to it' do
    get "/api/v1/public/invoice_payments/#{invoice.payment_token}"
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)['payments_enabled']).to be(false)

    post "/api/v1/public/invoice_payments/#{invoice.payment_token}/process_payment",
         params: { amount: 100, payment_method: { payment_type: 'credit_card', credit_card_number: '4111111111111111' } }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(JSON.parse(response.body)['error']).to match(/not available/i)
    expect(invoice.payments.count).to eq(0)
  end
end

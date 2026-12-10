# frozen_string_literal: true

require 'rails_helper'

# Coastal Breeze, 2026-12-10 (prod deal 2648): a $165,000 home with a $20,000
# trade and no Deal Sheet read $0 owed on the deal while the purchase
# agreement printed $149,950. A deal with no sheet now keeps its contract
# total and unpaid balance, the payoff still owed on a trade comes off the
# allowance (as the Form 500's net allowance does), and the Deal Sheet takes
# the payoff the same way.
RSpec.describe Deals::ContractTotals do
  let(:company) { Company.create!(name: "Coastal #{SecureRandom.hex(3)}") }
  let(:contact) { company.contacts.create!(first_name: 'Pat', last_name: 'Lee', email: "pat-#{SecureRandom.hex(3)}@example.com") }
  let(:deal) { company.deals.create!(name: 'Lee Home', contact_id: contact.id) }

  def home!(price, tax)
    deal.deal_products.create!(product_name: '2027 Live Oak Elevation', product_sku: 'X', quantity: 1, unit_price: price,
                               cost: 0, tax: tax, discount: 0, discount_type: 'fixed', notes: 'category:home, source:home')
  end

  it 'takes the trade, less the payoff owed on it, and the down payment off what the buyer owes' do
    home!(165_000, 4_950)
    deal.update!(trade_allowance: 20_000, trade_payoff: 5_000, contract_down_payment: 10_000)

    described_class.refresh!(deal)

    deal.reload
    expect(deal.total_amount.to_d).to eq(154_950)   # 169,950 less the 15,000 net trade
    expect(deal.unpaid_balance.to_d).to eq(144_950) # less the 10,000 down
  end

  it 'is the 2648 case: $20,000 trade, no payoff, no down payment' do
    home!(165_000, 4_950)
    deal.update!(trade_allowance: 20_000)
    described_class.refresh!(deal)
    expect(deal.reload.unpaid_balance.to_d).to eq(149_950)
  end

  # Demo deals in production carry a total and no lines (2026-12-10 dry run).
  it 'keeps the total on a deal with no lines' do
    deal.update!(trade_allowance: 5_000)
    deal.update_columns(total_amount: 124_900, unpaid_balance: 124_900)
    expect(described_class.refresh!(deal)).to be_nil
    expect(deal.reload.total_amount.to_d).to eq(124_900)
  end

  it 'leaves a won deal with what it closed with' do
    home!(100_000, 0)
    deal.update_columns(total_amount: 1, unpaid_balance: 1)
    allow(deal).to receive(:cost_snapshotted?).and_return(true)
    expect(described_class.new(deal).refresh!).to be_nil
    expect(deal.reload.total_amount.to_d).to eq(1)
  end

  it 'follows a trade typed on the deal' do
    home!(100_000, 0)
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    headers = { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.host! 'localhost'
    session.https!
    session.patch "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { trade_allowance: 20_000, trade_payoff: 5_000 } }.to_json
    expect(session.response.status).to eq(200)
    expect(deal.reload.unpaid_balance.to_d).to eq(85_000)
  end
end

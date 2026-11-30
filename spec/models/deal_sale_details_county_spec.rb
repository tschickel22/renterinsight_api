# frozen_string_literal: true

require 'rails_helper'

# E119: the Deal Sheet's step 4 County (the agreement's site county) comes
# from the site address's ZIP until someone types one.
RSpec.describe DealSaleDetails do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }

  it "fills the county from the site ZIP, and a typed county wins" do
    deal = company.deals.create!(name: 'Sale', contact_id: buyer.id, delivery_state: 'FL', delivery_zip: '34601')
    expect(described_class.new(deal).values['county']).to eq('Hernando')

    described_class.new(deal).update!('county' => 'Citrus')
    expect(described_class.new(deal.reload).values['county']).to eq('Citrus')
  end

  it 'leaves it blank with no ZIP, or a ZIP outside the site state' do
    expect(described_class.new(company.deals.create!(name: 'A', contact_id: buyer.id, delivery_state: 'FL')).values['county']).to be_nil
    expect(described_class.new(company.deals.create!(name: 'B', contact_id: buyer.id, delivery_state: 'GA', delivery_zip: '34601')).values['county']).to be_nil
  end
end

# frozen_string_literal: true

require 'rails_helper'

# Coastal Breeze, 2026-12-07: the few homes on the lot (In Stock) first, then
# the biggest. 7 In Stock among 199 to order, so without this a buyer paged
# past homes to order before seeing one they could move into.
RSpec.describe 'Public inventory: In Stock first', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end

  def home(status, sqft)
    Vehicle.create!(company: company, year: 2025, make: 'Clayton', model: "M#{SecureRandom.hex(2)}",
                    vin: "VIN#{SecureRandom.hex(6).upcase}", status: status,
                    square_feet: sqft, is_deleted: false)
  end

  def listing(params = {})
    get '/public/inventory', params: { token: company.public_inventory_token, company_id: company.id,
                                       statuses: 'available,available_to_order',
                                       sort_by: 'square_feet', sort_order: 'desc' }.merge(params)
    JSON.parse(response.body)['items'].map { |i| i['id'] }
  end

  let!(:big_to_order)   { home('available_to_order', 2400) }
  let!(:small_in_stock) { home('available', 900) }
  let!(:unmeasured)     { home('available_to_order', nil) }
  let!(:big_in_stock)   { home('available', 1800) }

  it 'puts In Stock homes first, each group largest first' do
    expect(listing(in_stock_first: 'true'))
      .to eq([big_in_stock.id, small_in_stock.id, big_to_order.id, unmeasured.id])
  end

  it 'keeps the plain size order when not asked' do
    expect(listing).to eq([big_to_order.id, big_in_stock.id, small_in_stock.id, unmeasured.id])
  end

  # Postgres sorts NULL first when descending: "Largest first" used to open
  # with the homes nobody had measured.
  it 'puts a home with no size last, not first' do
    expect(listing.last).to eq(unmeasured.id)
  end

  it 'still holds In Stock first when the visitor sorts by price' do
    ids = listing(in_stock_first: 'true', sort_by: 'sale_price', sort_order: 'asc')
    expect(ids.first(2)).to contain_exactly(big_in_stock.id, small_in_stock.id)
  end
end

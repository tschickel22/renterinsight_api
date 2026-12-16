# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource (2026-12-16): their site keeps asking prices off and 1 of
# 280 homes carries a price, so a shopper's price limit found no homes at all.
# A site with prices off has no price filter or price sort; the listing tells
# the page so it can hide them, and ignores them if they arrive anyway.
RSpec.describe 'Public inventory on a site with prices off', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8), public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end
  let!(:site) do
    location = company.locations.create!(name: 'Main Lot')
    Website.create!(company_id: company.id, location_id: location.id, name: 'EHS', slug: "s-#{SecureRandom.hex(4)}",
                    status: 'published', inventory_settings: { 'show_prices' => false })
  end
  let(:auth) { { token: company.public_inventory_token, company_id: company.id, website_id: site.id, per_page: 50 } }

  def home(model, attrs = {})
    Vehicle.create!({ company: company, year: 2026, make: 'Cavco', model: model, vin: "VIN#{SecureRandom.hex(6).upcase}",
                      status: 'available', is_deleted: false }.merge(attrs))
  end

  before do
    home('Priced', sale_price: 90_000, created_at: 2.days.ago)
    home('Unpriced', created_at: 1.day.ago)
  end

  def listing(extra = {})
    get '/public/inventory', params: auth.merge(extra)
    JSON.parse(response.body)
  end

  it 'Easy Homesource: ignores a price limit and the price sort, and says prices are off' do
    body = listing(max_price: 150_000, min_price: 1, sort_by: 'sale_price', sort_order: 'desc')
    expect(body['items'].map { |i| i['model'] }).to eq(%w[Unpriced Priced]) # newest first; by price, Priced would lead
    expect(body['meta']['prices_shown']).to be(false)

    get '/public/inventory/filters', params: auth
    filters = JSON.parse(response.body)
    expect(filters['prices_shown']).to be(false)
    expect(filters['price_range']).to eq('min' => 0, 'max' => 0)
  end

  it 'filters by price once the site shows prices' do
    site.update!(inventory_settings: { 'show_prices' => true })
    body = listing(max_price: 150_000)
    expect(body['items'].map { |i| i['model'] }).to eq(['Priced'])
    expect(body['meta']['prices_shown']).to be(true)
  end

  it "filters by price on the dealer's own website (no site id), where the embed decides" do
    get '/public/inventory', params: auth.except(:website_id).merge(max_price: 150_000)
    expect(JSON.parse(response.body)['items'].map { |i| i['model'] }).to eq(['Priced'])
  end
end

# frozen_string_literal: true

require 'rails_helper'

# Best Buy Homes (prod co 31, 2026-12-15): four Paulden homes are sold with
# their lots as land + home packages at $379,900. The listings carried nothing
# of it, so the site showed plain homes with no price, since the price lives on
# the package and the homes have none of their own.
RSpec.describe 'Public inventory land + home listings', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end

  def home(attrs = {})
    Vehicle.create!({ company: company, year: 2025, make: 'Clayton', model: 'Believe',
                      vin: "VIN#{SecureRandom.hex(6).upcase}", status: 'available',
                      is_deleted: false }.merge(attrs))
  end

  def lot(attrs = {})
    LandParcel.create!({ company_id: company.id, parcel_number: "APN-#{SecureRandom.hex(3)}",
                         name: '2735 W Silverado Trl', address: '2735 W Silverado Trl',
                         city: 'Paulden', state: 'AZ', acreage: 1.99, status: 'available' }.merge(attrs))
  end

  def listings
    get '/public/inventory', params: { token: company.public_inventory_token, company_id: company.id, per_page: 50 }
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)['items'].index_by { |i| i['model'] }
  end

  it 'lists a packaged home as land + home, with the lot and the package price' do
    believe = home
    LandHomePackage.create!(company: company, land_parcel: lot, vehicle: believe, price: 379_900)
    home(model: 'Plain')

    items = listings
    expect(items['Believe']['land_home']).to include(
      'price' => 379_900.0, 'lot_size' => '1.99 acres', 'address' => '2735 W Silverado Trl', 'city' => 'Paulden'
    )
    expect(items['Plain']['land_home']).to be_nil
  end

  it 'drops the package once the lot is sold or the package is off the website' do
    sold = home(model: 'Sold Lot')
    LandHomePackage.create!(company: company, land_parcel: lot(status: 'sold'), vehicle: sold, price: 1)
    hidden = home(model: 'Hidden')
    LandHomePackage.create!(company: company, land_parcel: lot, vehicle: hidden, price: 1, show_on_website: false)

    items = listings
    expect(items['Sold Lot']['land_home']).to be_nil
    expect(items['Hidden']['land_home']).to be_nil
  end

  it 'keeps the lot but not the price when the site hides prices' do
    believe = home
    LandHomePackage.create!(company: company, land_parcel: lot, vehicle: believe, price: 379_900)
    allow_any_instance_of(Websites::PublicPrice).to receive(:prices_shown?).and_return(false)

    expect(listings['Believe']['land_home']).to include('price' => nil, 'lot_size' => '1.99 acres')
  end

  it 'reaches the hand-picked Featured Homes too' do
    believe = home
    LandHomePackage.create!(company: company, land_parcel: lot, vehicle: believe, price: 379_900)

    get '/public/inventory/featured', params: { token: company.public_inventory_token, company_id: company.id }
    item = JSON.parse(response.body)['items'].first
    expect(item['land_home']).to include('price' => 379_900.0)
  end
end

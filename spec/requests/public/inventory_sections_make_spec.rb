# frozen_string_literal: true

require 'rails_helper'

# Northern Mobile Homes (prod co 32, 2026-12-11): the Skyline logo linked to
# /floor-plans?make=Skyline while the feed stores "Skyline Homes", so the link
# found nothing. And Single-Section and Multi-Section matched only homes whose
# record states its sections; 1,250 production homes leave it blank and give a
# width or a "Double Wide" home type instead (HomeSections).
RSpec.describe 'Public inventory make and sections filters', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end

  def home(attrs = {})
    Vehicle.create!({ company: company, year: 2026, make: 'Skyline Homes', model: 'Lake Manor',
                      vin: "VIN#{SecureRandom.hex(6).upcase}", status: 'available',
                      is_deleted: false }.merge(attrs))
  end

  def models(params = {})
    get '/public/inventory', params: { token: company.public_inventory_token,
                                       company_id: company.id, per_page: 50 }.merge(params)
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)['items'].map { |i| i['model'] }.sort
  end

  describe 'make from a logo link' do
    before do
      home(model: 'Sky')
      home(make: 'Clayton', model: 'Gem')
      home(make: 'Skylark', model: 'Not Skyline')
    end

    it 'matches the stored make by its first word' do
      expect(models(make: 'Skyline')).to eq(['Sky'])
    end

    it 'matches the full make, in any case' do
      expect(models(make: 'skyline homes')).to eq(['Sky'])
      expect(models(make: 'Clayton')).to eq(['Gem'])
    end
  end

  describe 'single and multi-section' do
    before do
      home(model: 'Stated Single', sections: 1, width: 28)            # stated wins over width
      home(model: 'Typed Double', home_type: 'Double Wide')
      home(model: 'Typed Single', home_type: 'single_wide')
      home(model: 'Wide 16', width: 16, length: 76)
      home(model: 'Wide 32', width: 32, length: 60)
      home(model: 'Swapped', width: 76, length: 15)                   # "The Cahaba"
      home(model: 'Two Widths', width1: 14, width2: 14)
      home(model: 'Aspire DAP1676H32222', square_feet: 1155)          # 16 x 76
      home(model: 'RM4068A', square_feet: 2040)                       # not 40 wide
      home(model: 'Twenty', width: 20, length: 52)                    # either way
    end

    it 'Single-Section finds stated, typed, width and model-number singles' do
      expect(models(sections: '1')).to eq(['Aspire DAP1676H32222', 'Stated Single', 'Swapped', 'Typed Single', 'Wide 16'])
    end

    it 'Multi-Section finds doubles the same ways' do
      expect(models(sections: '2')).to eq(['Two Widths', 'Typed Double', 'Wide 32'])
    end

    it 'sends the placed count with each home and offers it as a filter' do
      get '/public/inventory', params: { token: company.public_inventory_token, company_id: company.id, per_page: 50 }
      by_model = JSON.parse(response.body)['items'].to_h { |i| [i['model'], i['sections']] }
      expect(by_model).to include('Wide 16' => 1, 'Typed Double' => 2, 'RM4068A' => nil, 'Twenty' => nil)

      get '/public/inventory/filters', params: { token: company.public_inventory_token, company_id: company.id }
      expect(JSON.parse(response.body)['sections']).to eq([1, 2])
    end

    it 'agrees with the Ruby rules for every home' do
      sql = company.vehicles.pluck(:id, Arel.sql(HomeSections::SQL)).to_h
      company.vehicles.each { |v| expect(HomeSections.for(v)).to eq(sql[v.id]), v.model }
    end
  end
end

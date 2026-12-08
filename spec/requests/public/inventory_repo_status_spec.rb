# frozen_string_literal: true

require 'rails_helper'

# A repo (a repossessed home the dealer resells) is in stock: it shows wherever
# a website, embed or filter asks for In Stock, without anyone re-saving their
# blocks (Tom, 2026-12-08).
RSpec.describe 'Repo homes count as In Stock', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end

  def home(status, sqft = 1000)
    Vehicle.create!(company: company, year: 2025, make: 'Clayton', model: "M#{SecureRandom.hex(2)}",
                    vin: "VIN#{SecureRandom.hex(6).upcase}", status: status,
                    square_feet: sqft, is_deleted: false)
  end

  def listing(params = {})
    get '/public/inventory', params: { token: company.public_inventory_token, company_id: company.id }.merge(params)
    JSON.parse(response.body)['items']
  end

  let!(:in_stock) { home('available', 900) }
  let!(:repo)     { home('repo', 1800) }
  let!(:to_order) { home('available_to_order', 2400) }
  let!(:sold)     { home('sold') }

  it 'lists a repo on a website block set to In Stock' do
    ids = listing(statuses: 'available').map { |i| i['id'] }
    expect(ids).to contain_exactly(in_stock.id, repo.id)
  end

  it 'lists a repo when the site uses the company defaults' do
    company.update!(public_inventory_settings: company.public_inventory_settings.merge('public_statuses' => ['available']))
    expect(listing.map { |i| i['id'] }).to include(repo.id)
  end

  it 'labels it Repo' do
    item = listing(statuses: 'available').find { |i| i['id'] == repo.id }
    expect(item['status_label']).to eq('Repo')
  end

  it 'puts a repo with the In Stock homes when In Stock comes first' do
    ids = listing(statuses: 'available,available_to_order', in_stock_first: 'true',
                  sort_by: 'square_feet', sort_order: 'desc').map { |i| i['id'] }
    expect(ids).to eq([repo.id, in_stock.id, to_order.id])
  end

  it 'opens a repo home page' do
    get "/public/inventory/#{repo.id}", params: { token: company.public_inventory_token, company_id: company.id,
                                                  statuses: 'available' }
    expect(response).to have_http_status(:ok)
  end

  it 'counts a repo in stock in the app, and the In Stock filter finds it' do
    expect(company.vehicles.available).to contain_exactly(in_stock, repo)
    expect(company.vehicles.by_status('available')).to contain_exactly(in_stock, repo)
    expect(company.vehicles.by_status('repo')).to contain_exactly(repo)
  end

  it 'reads Repossessed in an import as repo' do
    expect(Vehicle.new.send(:normalize_status, 'Repossessed')).to eq('repo')
  end
end

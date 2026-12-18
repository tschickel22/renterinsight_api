# frozen_string_literal: true

require 'rails_helper'

# www.dealertide.com listed 165 test homes from a catalog import (2026-12-18).
RSpec.describe 'Homes on a software company\'s own site', type: :request do
  let(:industry) { 'saas' }
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(3)}", industry: industry) }
  let(:location) { company.locations.create!(name: 'Office') }
  let(:website) do
    Website.create!(company_id: company.id, location_id: location.id, name: 'Marketing', slug: "s-#{SecureRandom.hex(4)}", status: 'published')
  end
  let!(:vehicle) { company.vehicles.create!(year: 2026, make: 'Kabco', model: 'Tiger Kat', status: 'available_to_order',
                             vin: SecureRandom.hex(6), location: location) }
  let(:home_path) { Websites::HomeUrl.path_for(vehicle) }

  before do
    Rails.cache.clear
    website.website_pages.create!(title: 'Home', path: '/', order: 0, blocks: [])
    company.company_domains.create!(hostname: 'marketing.test', website_id: website.id, verification_status: 'active')
    allow(Websites::SpaShell).to receive(:fetch)
      .and_return('<html><head></head><body><div id="root"></div></body></html>')
  end

  def get_site(path)
    get path, headers: { 'HTTP_HOST' => 'marketing.test' }
  end

  it 'lists none in the sitemap or llms.txt, and serves no page for one' do
    get_site('/sitemap.xml')
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include('/homes/')

    get_site('/llms.txt')
    expect(response.body).not_to include('/homes/')

    get_site(home_path)
    expect(response).to have_http_status(:not_found)
  end

  context 'when the company is a dealer' do
    let(:industry) { 'manufactured_housing' }

    it 'still lists and serves its homes' do
      get_site('/sitemap.xml')
      expect(response.body).to include(home_path)

      get_site(home_path)
      expect(response).to have_http_status(:ok)
    end
  end
end

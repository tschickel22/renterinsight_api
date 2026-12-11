# frozen_string_literal: true

require 'rails_helper'

# Northern Mobile Homes asked for their Google rating and reviews on their
# site. Google's terms let us keep only the place id, so the reviews are read
# live per visit, and the Places API bills per call: the public read must
# answer only for a site that really shows that listing.
RSpec.describe 'Google reviews', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:location) do
    company.locations.create!(name: 'Rochester', address_line1: '1 Main St', city: 'Rochester',
                              state: 'NH', zip_code: '03867', timezone: 'America/New_York')
  end
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:auth_headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  let(:website) { company.websites.create!(location_id: location.id, name: 'Northern', slug: "s-#{SecureRandom.hex(4)}") }
  let(:place_id) { 'ChIJ5ZIuZF_J44kR4DtE__KgQ_M' }
  let(:google) do
    { place_id: place_id, name: 'Northern Mobile Homes', rating: 4.9, review_count: 58,
      reviews_url: 'https://www.google.com/maps/place/?q=place_id:x', reviews: [{ text: 'Great people', rating: 5, author: 'Shirley C' }] }
  end

  before do
    allow(GooglePlaces).to receive(:configured?).and_return(true)
    allow(GooglePlaces).to receive(:reviews).and_return(google)
  end

  def show_on_page(id)
    website.website_pages.create!(title: 'Home', path: "/h-#{SecureRandom.hex(3)}",
                                  blocks: [{ id: 'r', type: 'testimonials', content: { googlePlaceId: id } }])
  end

  def read(website_id: website.id, place: place_id)
    get '/public/google_reviews', params: { website_id: website_id, place_id: place }
    JSON.parse(response.body)
  end

  it "returns the listing's rating and reviews for a site that shows it, and tells nothing to cache it" do
    show_on_page(place_id)

    body = read
    expect(body['available']).to be(true)
    expect(body['rating']).to eq(4.9)
    expect(body['reviews'].first['author']).to eq('Shirley C')
    expect(response.headers['Cache-Control']).to include('no-store')
  end

  it 'will not read a listing the site does not show (not an open window onto a billed API)' do
    show_on_page(place_id)

    expect(read(place: 'ChIJsomeoneElsesListing00')['available']).to be(false)
    expect(GooglePlaces).not_to have_received(:reviews)
  end

  it 'ignores a listing left on a deleted page' do
    show_on_page(place_id).update!(is_deleted: true)

    expect(read['available']).to be(false)
  end

  it 'refuses a malformed place id before looking anything up' do
    expect(read(place: "x' OR 1=1 --")['available']).to be(false)
    expect(GooglePlaces).not_to have_received(:reviews)
  end

  it 'answers plainly when Google cannot be read, so the typed reviews show' do
    show_on_page(place_id)
    allow(GooglePlaces).to receive(:reviews).and_return(nil)

    expect(read['available']).to be(false)
  end

  it 'stops reading past the daily limit' do
    show_on_page(place_id)
    stub_const('Public::GoogleReviewsController::DAILY_LIMIT', 1)
    store = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(store)

    expect(read['available']).to be(true)
    expect(read['available']).to be(false)
    expect(GooglePlaces).to have_received(:reviews).once
  end

  describe 'finding the listing in the editor' do
    it "lists Google's matches" do
      allow(GooglePlaces).to receive(:search).and_return([{ place_id: place_id, name: 'Northern Mobile Homes' }])

      get "/api/v1/websites/#{website.id}/google_places", params: { q: 'Northern Mobile Homes' }, headers: auth_headers

      expect(JSON.parse(response.body)['places'].first['place_id']).to eq(place_id)
    end

    it "will not search from another company's site" do
      other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")
      other_loc = other.locations.create!(name: 'X', address_line1: '1 A', city: 'B', state: 'NH', zip_code: '03867', timezone: 'America/New_York')
      theirs = other.websites.create!(location_id: other_loc.id, name: 'Theirs', slug: "s-#{SecureRandom.hex(4)}")

      get "/api/v1/websites/#{theirs.id}/google_places", params: { q: 'x' }, headers: auth_headers

      expect(response).to have_http_status(:not_found)
    end

    it 'says so when the server has no key' do
      allow(GooglePlaces).to receive(:configured?).and_return(false)

      get "/api/v1/websites/#{website.id}/google_places", params: { q: 'x' }, headers: auth_headers

      expect(response).to have_http_status(:service_unavailable)
    end
  end
end

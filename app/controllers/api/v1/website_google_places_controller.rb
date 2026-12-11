# frozen_string_literal: true

# Finds a dealer's Google listing by name, so the reviews section on their
# website can show their Google rating and reviews. Only the chosen place id
# is saved (in the block), which is all Google's terms let us keep.
class Api::V1::WebsiteGooglePlacesController < ApplicationController
  before_action :set_company_scope
  before_action :set_website

  # GET /api/v1/websites/:website_id/google_places?q=Northern Mobile Homes Rochester NH
  def index
    return unless authorize_action!('websites', 'update')
    return render json: { error: 'Google reviews are not set up on this server yet.' }, status: :service_unavailable unless GooglePlaces.configured?

    places = GooglePlaces.search(params[:q])
    return render json: { error: 'Google could not be reached. Try again in a minute.' }, status: :bad_gateway if places.nil?

    render json: { places: places }
  end

  private

  def set_website
    # CRITICAL: Always use @company scope
    @website = @company.websites.find(params[:website_id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: 'Website not found' }, status: :not_found
  end
end

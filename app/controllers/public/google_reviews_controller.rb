# frozen_string_literal: true

# A website's Google rating and newest reviews, read live for each visitor.
#
# Public because the visitor is anonymous. It is not an open window onto the
# Places API, which bills per call: it answers only for a place id that one
# of the asking website's own pages names, and a site gets at most
# DAILY_LIMIT reads a day (the reviews section falls back to the dealer's
# typed reviews past that). See GooglePlaces for what Google's terms allow.
class Public::GoogleReviewsController < ApplicationController
  skip_before_action :authenticate, raise: false
  skip_before_action :set_company_scope, raise: false
  skip_before_action :set_current_attributes, raise: false

  DAILY_LIMIT = ENV.fetch('GOOGLE_REVIEWS_DAILY_LIMIT', 1000).to_i

  # GET /public/google_reviews?website_id=21&place_id=ChIJ...
  def show
    # Google does not allow its review content to be cached anywhere.
    response.headers['Cache-Control'] = 'no-store'

    place_id = params[:place_id].to_s
    website = Website.find_by(id: params[:website_id]) if GooglePlaces.valid_place_id?(place_id)
    return render json: { available: false } unless website && names_place?(website, place_id)
    return render json: { available: false } unless GooglePlaces.configured? && within_daily_limit?(website)

    result = GooglePlaces.reviews(place_id)
    render json: result ? result.merge(available: true) : { available: false }
  end

  private

  def names_place?(website, place_id)
    pattern = "%#{ActiveRecord::Base.sanitize_sql_like(place_id)}%"
    website.website_pages.where(is_deleted: [false, nil]).where('blocks::text LIKE ?', pattern).exists?
  end

  # A count, not content: no Google data is kept.
  def within_daily_limit?(website)
    key = "google_reviews:reads:#{website.id}:#{Date.current.iso8601}"
    count = Rails.cache.increment(key, 1, expires_in: 2.days)
    if count.nil?
      Rails.cache.write(key, 1, expires_in: 2.days, raw: true)
      count = 1
    end
    count <= DAILY_LIMIT
  end
end

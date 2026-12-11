# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'json'

# A dealer's Google rating and newest reviews, for the reviews section of
# their DealerTide website, read from the Places API (New).
#
# Google's terms for this API (checked 2026-12-11):
# - Only the place id may be stored. The rating, count and review text are
#   read fresh for every page view and never cached here or in Rails.cache.
#   The response we send on is marked no-store for the same reason.
# - Google returns at most 5 reviews, chosen by Google.
# - Each review shows its author's name, linked to their Google profile when
#   Google gives one, and the section names Google Maps as the source. The
#   frontend draws that; this class passes the attribution fields through.
#
# The key (GOOGLE_PLACES_API_KEY) is restricted in Google Cloud to Render's
# outbound IPs and to Places API (New) only. It is never sent to a browser.
#
# Failures return nil rather than raising: Google being slow must cost the
# visitor the live reviews (the dealer's typed reviews show instead), never
# the page.
class GooglePlaces
  BASE_URL = 'https://places.googleapis.com/v1'
  TIMEOUT = 6
  # Google place ids are URL-safe base64 style strings ("ChIJ...").
  PLACE_ID = /\A[A-Za-z0-9_-]{10,300}\z/
  MAX_QUERY = 200

  SEARCH_FIELDS = %w[places.id places.displayName places.formattedAddress
                     places.rating places.userRatingCount].join(',').freeze
  REVIEW_FIELDS = %w[id displayName rating userRatingCount googleMapsUri
                     googleMapsLinks reviews].join(',').freeze

  class << self
    def configured?
      api_key.present?
    end

    def valid_place_id?(place_id)
      place_id.to_s.match?(PLACE_ID)
    end

    # Listings matching what the dealer typed, for the block editor.
    # @return [Array<Hash>, nil] nil when Google could not be asked
    def search(query)
      text = query.to_s.strip.first(MAX_QUERY)
      return [] if text.blank?

      body = request(:post, "#{BASE_URL}/places:searchText", SEARCH_FIELDS,
                     { textQuery: text, languageCode: 'en', pageSize: 5 })
      return nil unless body

      Array(body['places']).map do |p|
        {
          place_id: p['id'],
          name: p.dig('displayName', 'text'),
          address: p['formattedAddress'],
          rating: p['rating'],
          review_count: p['userRatingCount']
        }
      end
    end

    # @return [Hash, nil] the rating, the count, a link to every review and
    #   Google's reviews, or nil when the id is bad or Google could not be read
    def reviews(place_id)
      return nil unless valid_place_id?(place_id)

      body = request(:get, "#{BASE_URL}/places/#{place_id}?languageCode=en", REVIEW_FIELDS)
      return nil unless body

      {
        place_id: body['id'],
        name: body.dig('displayName', 'text'),
        rating: body['rating'],
        review_count: body['userRatingCount'],
        reviews_url: body.dig('googleMapsLinks', 'reviewsUri') || body['googleMapsUri'],
        write_review_url: body.dig('googleMapsLinks', 'writeAReviewUri'),
        reviews: Array(body['reviews']).filter_map { |r| review_json(r) }
      }
    end

    private

    def api_key
      ENV['GOOGLE_PLACES_API_KEY']
    end

    # Names every field that leaves this class, so a change on Google's side
    # cannot widen what a public website shows.
    def review_json(review)
      text = review.dig('text', 'text').presence || review.dig('originalText', 'text').presence
      return nil unless text

      author = review['authorAttribution'] || {}
      {
        text: text,
        rating: review['rating'],
        when: review['relativePublishTimeDescription'],
        published_at: review['publishTime'],
        author: author['displayName'],
        author_url: author['uri'],
        author_photo: author['photoUri'],
        review_url: review['googleMapsUri']
      }
    end

    def request(method, url, field_mask, payload = nil)
      return nil unless configured?

      uri = URI(url)
      req = method == :post ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
      req['X-Goog-Api-Key'] = api_key
      req['X-Goog-FieldMask'] = field_mask
      if payload
        req['Content-Type'] = 'application/json'
        req.body = payload.to_json
      end

      res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: TIMEOUT, read_timeout: TIMEOUT) do |http|
        http.request(req)
      end
      unless res.is_a?(Net::HTTPSuccess)
        # Status only: Google's error body can echo request details.
        Rails.logger.warn("[GooglePlaces] #{uri.path} answered #{res.code}")
        return nil
      end
      JSON.parse(res.body)
    rescue StandardError => e
      Rails.logger.warn("[GooglePlaces] #{e.class}: #{e.message}")
      nil
    end
  end
end

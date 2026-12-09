# frozen_string_literal: true

module Vehicles
  # Keeps a home's photos whole when a save sends them cut short.
  #
  # Until 2026-12-09 the edit form cut every photo URL at "/uploads/", so a
  # manufacturer's WordPress photo
  #   https://liveoakmanufacturedhomes.com/wp-content/uploads/2025/04/DSC05114_1000.jpg
  # was saved as /uploads/2025/04/DSC05114_1000.jpg, a path on our API where no
  # such file exists, and the home lost every photo. The form is fixed, but a
  # tab opened before the fix still sends the short paths (Coastal Breeze home
  # 2855 lost its 24 photos twice). So the server checks: a relative
  # /uploads/... path that is the tail of a full URL the home already has is
  # that photo, and the full URL is kept.
  #
  # Anything else passes through unchanged: new photos, removed photos, our own
  # uploads with no full URL on record, and the order the dealer chose.
  module ImageUrlGuard
    FIELDS = %w[images floor_plan_images].freeze

    module_function

    # @param vehicle [Vehicle] the home as stored, before the save
    # @param attrs [Hash, ActionController::Parameters] what the save will write
    # @return [Hash] attrs, with any cut-short photo path given back its full URL
    def keep_full_urls(vehicle, attrs)
      hash = attrs.respond_to?(:to_unsafe_h) ? attrs.to_unsafe_h : attrs.to_h
      hash = hash.with_indifferent_access
      known = known_full_urls(vehicle)
      return hash if known.empty?

      FIELDS.each do |field|
        next unless hash.key?(field) && hash[field].is_a?(Array)

        hash[field] = hash[field].map { |entry| restore(entry, known) }
      end
      hash
    end

    def restore(entry, known)
      url = entry.is_a?(Hash) ? (entry['url'] || entry[:url]) : entry
      return entry unless url.is_a?(String) && url.start_with?('/uploads/')

      full = known.find { |k| k.end_with?(url) }
      return entry unless full

      entry.is_a?(Hash) ? entry.merge('url' => full) : full
    end

    def known_full_urls(vehicle)
      values = FIELDS.flat_map { |f| Array(vehicle.try(f)) } + [vehicle.try(:photo_url)]
      values.filter_map do |v|
        url = v.is_a?(Hash) ? (v['url'] || v[:url]) : v
        url if url.is_a?(String) && url.start_with?('http')
      end.uniq
    end
  end
end

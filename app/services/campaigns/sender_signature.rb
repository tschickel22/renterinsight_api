# frozen_string_literal: true

module Campaigns
  # The sign-off a campaign carries when it is sent as the dealership or as one of
  # its locations rather than as a person.
  #
  # A person's campaign ends with their own card (name, title, phone). A Company or
  # Location send has no person, so the card was assembled from the company record,
  # which dealers could not word themselves. This is the text they write instead.
  # Plain text, one line per line; the renderer escapes it.
  #
  # Stored in Settings under the scope it belongs to. A location without its own
  # falls back to the company's.
  class SenderSignature
    KEY = 'campaign_signature'
    MAX_LENGTH = 1000

    def self.resolve(company:, location: nil)
      (location && read('Location', location.id)).presence || read('Company', company&.id)
    end

    def self.read(scope_type, scope_id)
      return nil if scope_id.blank?

      value = Setting.get(scope_type, scope_id, KEY)
      text = value.is_a?(Hash) ? value['text'] : nil
      text.to_s.strip.presence
    end

    def self.write(scope_type, scope_id, text)
      cleaned = text.to_s.gsub("\r\n", "\n").strip[0, MAX_LENGTH]
      Setting.set(scope_type, scope_id, KEY, { 'text' => cleaned })
      cleaned.presence
    end
  end
end

# frozen_string_literal: true

module Agreements
  # The dealer's license number for an agreement's `company.license_number`
  # merge field. Licenses are issued per state, so Company Settings (States of
  # Operation) keeps one per state, and the agreement prints the one for the
  # form's own state (a Maine Form 500 prints the Maine license). A form with no
  # state uses the location's state, then the company's, then the only license
  # on file. A state form with no license for its state prints blank.
  module DealerLicense
    SETTING_KEY = 'dealer_license_numbers'

    module_function

    # { "MS" => "12345" }, blank numbers left out.
    def numbers(company)
      raw = Setting.get('Company', company.id, SETTING_KEY)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(state, number), out|
        code = state.to_s.strip.upcase
        value = number.to_s.strip
        out[code] = value if code.match?(/\A[A-Z]{2}\z/) && value.present?
      end
    end

    def save(company, given)
      cleaned = (given.respond_to?(:to_unsafe_h) ? given.to_unsafe_h : given.to_h).each_with_object({}) do |(state, number), out|
        code = state.to_s.strip.upcase
        value = number.to_s.strip[0, 50]
        out[code] = value if code.match?(/\A[A-Z]{2}\z/) && value.present?
      end
      Setting.set('Company', company.id, SETTING_KEY, cleaned)
      cleaned
    end

    def for_agreement(company, form_state: nil, location_id: nil)
      licenses = numbers(company)
      return nil if licenses.empty?

      # A state form prints only that state's license, never another state's.
      return licenses[form_state.to_s.strip.upcase] if form_state.present?

      location = location_id.present? ? company.locations.find_by(id: location_id) : nil
      [location&.state, company.state].each do |state|
        code = state.to_s.strip.upcase
        return licenses[code] if code.present? && licenses[code]
      end
      licenses.values.first if licenses.size == 1
    end
  end
end

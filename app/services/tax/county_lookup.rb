# frozen_string_literal: true

module Tax
  # The county that taxes a home sale, found from an address's ZIP (backlog
  # E119), so the rep does not have to know it. Which address is the state's
  # rule ("County tax follows", rules['county_from']): Florida taxes by the
  # buyer's county of residence ('buyer_home'); most states by where the home
  # goes ('homesite'). When that address has no ZIP in the taxing state, the
  # other one is used, and the result says so.
  #
  # A ZIP can reach more than one county: the county with the largest share
  # is used and the others are offered (also:) for the rep to switch to.
  class CountyLookup
    SOURCES = %w[buyer_home homesite].freeze

    # subject: a deal, a quote or a stand-alone invoice. Nil state or rules: worked out from it.
    def initialize(subject, state: nil, rules: nil)
      @subject = subject
      @state = state || (subject.is_a?(Deal) ? Tax::DealTax.taxing_state(subject) : subject.tax_state)
      @rules = rules || (@state && Tax::DealTax.rules_for(subject.company, @state))
    end

    # Whether the state keeps county rates, so a county matters at all.
    def needed?
      @state.present? && @rules && Tax::DealTax.county_rows(@rules).any?
    end

    def preferred
      @rules && SOURCES.include?(@rules['county_from']) ? @rules['county_from'] : 'homesite'
    end

    # { county:, also: [], source:, zip:, fell_back: } or nil when no address
    # with a ZIP in the taxing state.
    def call
      return nil unless @state

      order = [preferred, (SOURCES - [preferred]).first]
      order.each_with_index do |source, i|
        zip = zip_for(source)
        counties = ZipCounties.for(zip).select { |c| c[:state] == @state }.map { |c| c[:county] }
        # The homesite's county picked on the sheet (step 4 or by the address) wins over its ZIP.
        if source == 'homesite' && (picked = site_county_picked)
          return { county: picked, also: [], source: source, zip: zip.to_s[/\d{5}/], fell_back: i.positive?, site_picked: true }
        end
        next if counties.empty?

        return { county: counties.first, also: counties.drop(1), source: source, zip: zip.to_s[/\d{5}/], fell_back: i.positive? }
      end
      nil
    end

    # Puts the looked-up county on a deal that has none, or one an earlier
    # lookup put there. A county the rep picked stays. Nothing changes on a
    # won or posted deal. Returns the lookup.
    def self.sync!(deal)
      lookup = new(deal)
      return nil unless lookup.needed?

      found = lookup.call
      return found if deal.try(:tax_county_source) == 'rep' || deal.cost_snapshotted? || deal.try(:gl_posted?)
      # A county set before the lookup existed was picked by hand: keep it.
      return found if deal.try(:tax_county_source).nil? && deal.tax_county.present?

      county = found&.dig(:county)
      if county.to_s != deal.tax_county.to_s
        deal.update_columns(tax_county: county, tax_county_source: county ? 'lookup' : nil, updated_at: Time.current)
      end
      found
    end

    private

    # A deal, quote or invoice's picked site county, when the home goes to a
    # site in the taxing state. No delivery state yet counts as the taxing
    # state: the tax is worked out for that state (from the billing address or
    # the lot) and the county was picked for it (Easy Homesource, 2026-12-09:
    # a picked county was ignored until someone chose the state too).
    def site_county_picked
      s = @subject
      return nil if s.try(:delivery_point) == 'lot'

      raw = s.try(:delivery_state)
      return nil if raw.present? && Tax::DealTax.state_code(raw) != @state

      s.try(:site_county_picked).presence
    end

    def zip_for(source)
      s = @subject
      if source == 'buyer_home'
        contact = s.try(:contact)
        contact&.zip.presence || s.try(:billing_zip).presence
      elsif s.try(:delivery_point) == 'lot'
        s.try(:location)&.zip_code.presence
      else
        s.try(:delivery_zip).presence || s.try(:contact)&.delivery_zip.presence
      end
    end
  end
end

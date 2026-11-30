# frozen_string_literal: true

module Tax
  # What the "Deliver to" block shows for a deal, quote or invoice (backlog
  # E119): where the buyer takes the home, the homesite address, and the
  # site's county. The same block on the Deal Sheet, Edit Deal, quotes and
  # invoices, so a home sale is taxed the same everywhere.
  module DeliverTo
    def self.for(subject)
      point = subject.try(:delivery_point).presence || 'deliver'
      fallback = subject.is_a?(Deal) ? subject.vehicle&.try(:county_name) : nil
      { delivery_point: point, delivery_street: subject.delivery_street, delivery_city: subject.delivery_city,
        delivery_state: subject.delivery_state, delivery_zip: subject.delivery_zip,
        location_state: subject.try(:location)&.state,
        site_county: SiteCounty.info(state: subject.delivery_state, zip: subject.delivery_zip,
                                     picked: subject.try(:site_county_picked), fallback: fallback) }
    end
  end
end

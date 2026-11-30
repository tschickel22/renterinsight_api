# frozen_string_literal: true

# Where the buyer takes the home, on a quote or a stand-alone invoice (backlog
# E119): delivery_point ('deliver' to the homesite, or 'lot' when the buyer
# picks it up) and the site's county, picked from the state's list or found
# from the site ZIP. A new site address lets go of a county picked for the
# old one. Deals keep the same things in their own columns and sale_details.
module DeliverToFields
  extend ActiveSupport::Concern

  included do
    validates :delivery_point, inclusion: { in: %w[deliver lot] }, allow_blank: true
    before_validation :spell_site_county, if: -> { will_save_change_to_site_county? && site_county.present? }
    before_validation :forget_site_county_on_move,
                      if: -> { (will_save_change_to_delivery_zip? || will_save_change_to_delivery_state?) && !will_save_change_to_site_county? }
    validate :site_county_in_state, if: -> { will_save_change_to_site_county? && site_county.present? }
  end

  def site_county_picked = site_county.presence

  private

  def spell_site_county
    self.site_county = SiteCounty.canonical(delivery_state, site_county)
  rescue ArgumentError
    nil # site_county_in_state says so
  end

  def site_county_in_state
    SiteCounty.canonical(delivery_state, site_county)
  rescue ArgumentError => e
    errors.add(:base, e.message)
  end

  def forget_site_county_on_move
    self.site_county = nil if persisted?
  end
end

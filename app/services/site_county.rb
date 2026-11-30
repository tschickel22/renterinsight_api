# frozen_string_literal: true

# The county a home is delivered to (backlog E119): filled from the site
# address's ZIP, or picked from the state's county list (never typed). Deals
# keep a pick in sale_details['county'], quotes and invoices in site_county.
# The Deal Sheet, Edit Deal, quotes and invoices all show it the same way.
module SiteCounty
  # Every county the ZIP reaches in the state, largest share first.
  def self.zip_counties(state, zip)
    st = state.to_s.upcase.presence
    ZipCounties.for(zip).select { |c| st.nil? || c[:state] == st }.map { |c| c[:county] }
  end

  # { county:, source: 'picked'|'zip'|'home'|nil, zip_county:, also:, zip:, state:, choices: }
  # fallback: a county known some other way (the home's county on record).
  def self.info(state:, zip:, picked: nil, fallback: nil)
    st = state.to_s.upcase.presence
    found = zip_counties(st, zip)
    source = if picked.present? then 'picked'
             elsif found.any? then 'zip'
             elsif fallback.present? then 'home'
             end
    { county: picked.presence || found.first || fallback.presence, source: source, zip_county: found.first,
      also: found.drop(1), zip: zip.to_s[/\d{5}/], state: st, choices: st ? UsCounties.for(st) : [] }
  end

  # The county as the state's list spells it; nil for blank. Raises
  # ArgumentError for a name that is not a county in the state.
  def self.canonical(state, name)
    return nil if name.to_s.strip.empty?

    list = state.present? ? UsCounties.for(state) : []
    return name.to_s.strip if list.empty?

    key = Tax::DealTax.normalize_county(name)
    list.find { |c| Tax::DealTax.normalize_county(c) == key } or
      raise ArgumentError, "#{name.to_s.strip} is not a county in #{state.to_s.upcase}"
  end
end

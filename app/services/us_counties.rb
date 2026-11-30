# frozen_string_literal: true

# Every county (and county equivalent: parish, borough, independent city) in
# each state, from the US Census Bureau's 2020 county codes, with "County"
# dropped from the name ("Pasco", "Orleans Parish"). The county picker on a
# deal and a quote offers the whole list, so the rep chooses rather than
# types (backlog E119). The dealer's rates are their own table in
# Accounting settings; a county with no rate there has no county tax.
module UsCounties
  FILE = Rails.root.join('db/reference/us_counties.json')

  def self.all
    @all ||= JSON.parse(File.read(FILE)).fetch('counties').freeze
  end

  # Alphabetical; [] for a state not listed.
  def self.for(state)
    all.fetch(state.to_s.upcase, [])
  end

  def self.include?(state, name)
    key = Tax::DealTax.normalize_county(name)
    self.for(state).any? { |c| Tax::DealTax.normalize_county(c) == key }
  end
end

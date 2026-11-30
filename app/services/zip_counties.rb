# frozen_string_literal: true

# The county (or counties) each ZIP code covers, from the US Census Bureau's
# 2020 ZIP code tabulation area to county relationship file, largest land
# share first; a county under 5% of a ZIP's area is left out. Read from
# db/reference/zip_counties.json, so the lookup needs no outside service
# (backlog E119).
module ZipCounties
  FILE = Rails.root.join('db/reference/zip_counties.json')

  def self.all
    @all ||= JSON.parse(File.read(FILE)).fetch('zips').freeze
  end

  # [{ state: 'FL', county: 'Pasco' }, ...]; [] for a ZIP not listed.
  def self.for(zip)
    key = zip.to_s[/\d{5}/]
    return [] unless key

    Array(all[key]).map { |pair| state, county = pair.split('|', 2); { state: state, county: county } }
  end
end

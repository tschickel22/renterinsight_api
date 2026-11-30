# frozen_string_literal: true

# Where a deal's county came from (E119): 'lookup' (the ZIP of the address
# the state's rule names) or 'rep' (picked by hand, which a later address
# change does not overwrite). Nil: not set yet.
class AddTaxCountySourceToDeals < ActiveRecord::Migration[8.0]
  def change
    add_column :deals, :tax_county_source, :string
  end
end

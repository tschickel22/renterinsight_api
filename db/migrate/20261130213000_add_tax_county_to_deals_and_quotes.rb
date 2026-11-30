# frozen_string_literal: true

# County tax (backlog E119): the buyer's county picks the county rate from the
# dealer's table for the state. Quotes keep the tax they worked out (state and
# county lines) so the PDF and the buyer's page can show both.
class AddTaxCountyToDealsAndQuotes < ActiveRecord::Migration[8.0]
  def change
    add_column :deals, :tax_county, :string
    add_column :quotes, :tax_county, :string
    add_column :quotes, :tax_detail, :jsonb
  end
end

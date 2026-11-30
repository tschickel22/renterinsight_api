# frozen_string_literal: true

# One "Deliver to" on deals, quotes and stand-alone invoices (backlog E119):
# where the buyer takes the home and the site's county, so a home sale is
# taxed the same on every screen, Deal Sheet or not. Columns only.
class AddDeliverToFieldsToQuotesAndInvoices < ActiveRecord::Migration[8.0]
  def change
    add_column :quotes, :delivery_point, :string
    add_column :quotes, :site_county, :string
    add_column :invoices, :delivery_point, :string
    add_column :invoices, :tax_county, :string
    add_column :invoices, :site_county, :string
    add_column :invoices, :tax_detail, :jsonb
  end
end

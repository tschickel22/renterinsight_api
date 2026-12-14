# frozen_string_literal: true

# One sale over the whole lot (Northern Mobile Homes, 2026-12-14): a percent or
# dollar amount off every home for sale, or off chosen builders.
#
# vehicles.special_discount_source says whose sale a home's discount fields
# hold: 'storewide' (this one fills them), 'home' (typed on the home), or
# 'excluded' (taken out of the storewide sale). Null is a home with no sale, or
# one whose sale was typed before this column.
class CreateStorewideSales < ActiveRecord::Migration[8.0]
  def change
    create_table :storewide_sales do |t|
      t.references :company, null: false, foreign_key: true, index: { unique: true }
      t.boolean :active, null: false, default: false
      t.string :discount_type, null: false, default: '% of Home Price'
      t.decimal :discount_value, precision: 10, scale: 2
      t.date :starts_on
      t.date :ends_on
      t.string :label
      t.jsonb :makes, null: false, default: []
      t.bigint :updated_by_id
      t.timestamps
    end

    add_column :vehicles, :special_discount_source, :string
  end
end

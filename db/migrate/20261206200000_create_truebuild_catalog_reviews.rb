# frozen_string_literal: true

# A model the catalog feeds brought to, or took from, a TrueBuild dealer's
# lot, waiting for a platform admin: build it in TrueBuild or not, and take a
# model no feed carries any more out of TrueBuild or keep it
# (Truebuild::CatalogReviews).
class CreateTruebuildCatalogReviews < ActiveRecord::Migration[8.0]
  def change
    create_table :truebuild_catalog_reviews do |t|
      t.string :kind, null: false # new | removed
      t.string :subject_key, null: false # variant:<id>, or home:<source id>:<name> for a home no model matched
      t.bigint :catalog_plan_variant_id
      t.bigint :catalog_source_id
      t.string :name, null: false
      t.jsonb :company_ids, null: false, default: []
      t.jsonb :vehicle_ids, null: false, default: []
      t.jsonb :details, null: false, default: {}
      t.string :status, null: false, default: 'pending'
      t.bigint :decided_by_id
      t.datetime :decided_at
      t.bigint :factory_run_id
      t.timestamps
    end
    add_index :truebuild_catalog_reviews, %i[status kind]
    add_index :truebuild_catalog_reviews, :subject_key
    add_index :truebuild_catalog_reviews, :catalog_plan_variant_id
  end
end

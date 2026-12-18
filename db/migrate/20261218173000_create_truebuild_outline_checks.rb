# frozen_string_literal: true

# Outlines waiting for a Claude Code session to check them
# (Truebuild::Trueview::OutlineChecks), and the verdicts given.
class CreateTruebuildOutlineChecks < ActiveRecord::Migration[8.0]
  def change
    create_table :truebuild_outline_checks do |t|
      t.bigint :truebuild_factory_run_id, null: false
      t.string :source_url, null: false
      t.string :surface, null: false
      t.integer :step, null: false
      t.string :stage, null: false, default: 'first'
      t.string :status, null: false, default: 'traced'
      t.string :mask_url
      t.string :sheet_url
      t.string :model
      t.decimal :cost_usd, precision: 8, scale: 4, null: false, default: 0
      t.jsonb :attempt
      t.text :question
      t.jsonb :verdict
      t.datetime :asked_at
      t.timestamps
    end
    add_index :truebuild_outline_checks, %i[source_url surface step stage], unique: true, name: 'idx_truebuild_outline_checks_unique'
    add_index :truebuild_outline_checks, %i[truebuild_factory_run_id status], name: 'idx_truebuild_outline_checks_run'
  end
end

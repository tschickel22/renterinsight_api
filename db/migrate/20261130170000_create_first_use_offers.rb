# frozen_string_literal: true

# The first time someone opens a screen, help offers its tour or video
# (backlog E120 phase 2). One row per person and screen: when it was offered
# and what they chose. New table only.
class CreateFirstUseOffers < ActiveRecord::Migration[8.0]
  def change
    create_table :first_use_offers do |t|
      t.bigint :user_id, null: false
      t.bigint :company_id
      # The screen: "path|settings tab", as the Learn icon keys it.
      t.string :screen_key, null: false
      t.string :feature_key
      t.datetime :offered_at
      t.integer :times_offered, null: false, default: 0
      # tour | video | article | ask | later | never
      t.string :answer
      t.datetime :answered_at
      t.timestamps
    end
    add_index :first_use_offers, %i[user_id screen_key], unique: true
    add_index :first_use_offers, :company_id
    add_index :first_use_offers, :screen_key
  end
end

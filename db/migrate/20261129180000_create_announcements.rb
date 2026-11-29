# frozen_string_literal: true

# In-app announcements shown after sign-in (backlog E120), and each person's
# answer to one. New tables only, so old and new code can run side by side.
class CreateAnnouncements < ActiveRecord::Migration[8.0]
  def change
    create_table :announcements do |t|
      t.uuid :uid, null: false, default: -> { 'gen_random_uuid()' }
      t.string :title, null: false
      t.text :body
      # A training video, by uid so the link survives the copy to production.
      t.uuid :training_video_uid
      t.string :link_label
      t.string :link_url
      t.datetime :starts_at
      t.datetime :ends_at
      # {} is everyone. Optional: roles [..], module_key, admins_only.
      t.jsonb :audience, null: false, default: {}
      t.boolean :is_published, null: false, default: false
      t.datetime :published_at
      t.jsonb :source, null: false, default: {}
      t.timestamps
    end
    add_index :announcements, :uid, unique: true
    add_index :announcements, %i[is_published starts_at]

    create_table :announcement_receipts do |t|
      t.references :announcement, null: false, foreign_key: true
      t.bigint :user_id, null: false
      t.bigint :company_id
      t.datetime :shown_at
      t.integer :times_shown, null: false, default: 0
      t.datetime :opened_at
      t.datetime :later_at
      t.datetime :dismissed_at
      t.timestamps
    end
    add_index :announcement_receipts, %i[user_id announcement_id], unique: true
    add_index :announcement_receipts, :company_id
  end
end

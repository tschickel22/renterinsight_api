# frozen_string_literal: true

# Whether a staff user agreed to alerts by text and by email. Empty means it was
# never asked, and alerts go out as they did before.
class AddContactConsentToUsers < ActiveRecord::Migration[8.0]
  def change
    add_column :users, :sms_opt_in, :boolean
    add_column :users, :email_opt_in, :boolean
    add_column :users, :contact_consent_recorded_at, :datetime
    add_column :users, :contact_consent_recorded_by_id, :bigint
  end
end

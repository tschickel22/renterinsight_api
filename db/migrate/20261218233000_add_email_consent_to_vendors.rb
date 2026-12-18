# frozen_string_literal: true

# Whether a vendor agreed to work emails, recorded when they are added or later.
# Null means nobody has answered: emails go out as they always have. False holds them.
class AddEmailConsentToVendors < ActiveRecord::Migration[8.0]
  def change
    add_column :vendors, :email_opt_in, :boolean
    add_column :vendors, :email_consent_recorded_at, :datetime
    add_column :vendors, :email_consent_recorded_by_id, :bigint
  end
end

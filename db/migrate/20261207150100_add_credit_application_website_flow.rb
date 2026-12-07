# frozen_string_literal: true

# A credit application a buyer starts from a dealer's website (2026-12-07).
#
# intake_forms.credit_application_template_id: the form that, once a buyer
#   sends name, phone and email, opens this agreement template for them to fill.
# agreement_signers phone_code_*: the 6-digit code texted to the signer's own
#   phone before a website application shows or takes any answers. Stored as a
#   digest only.
# agreement_signers.draft_values: answers saved part-way, encrypted, so a buyer
#   can finish later. Cleared when they sign.
#
# Columns only, nothing renamed or dropped, so old and new code can run side
# by side during the release.
class AddCreditApplicationWebsiteFlow < ActiveRecord::Migration[8.0]
  def change
    add_column :intake_forms, :credit_application_template_id, :bigint

    add_column :agreement_signers, :phone_code_digest, :string
    add_column :agreement_signers, :phone_code_sent_at, :datetime
    add_column :agreement_signers, :phone_code_attempts, :integer, default: 0, null: false
    add_column :agreement_signers, :phone_verified_at, :datetime
    add_column :agreement_signers, :draft_values, :text
  end
end

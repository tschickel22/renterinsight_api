# frozen_string_literal: true

# A credit application a lead started on the website is filed on that lead
# (Tom, 2026-12-08): the lead page links to it, and when it is finished the lead
# is converted and the application moves to the new contact and customer.
# Until now the lead was only named in the agreement's metadata.
class AddLeadIdToAgreements < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def up
    add_column :agreements, :lead_id, :bigint unless column_exists?(:agreements, :lead_id)
    add_index :agreements, %i[company_id lead_id], algorithm: :concurrently, if_not_exists: true,
                                                   name: 'idx_agreements_company_lead'

    # The ones already started: the lead id is in their metadata.
    execute <<~SQL.squish
      UPDATE agreements SET lead_id = (metadata->>'lead_id')::bigint
      WHERE lead_id IS NULL AND metadata->>'lead_id' ~ '^[0-9]+$'
        AND EXISTS (SELECT 1 FROM leads WHERE leads.id = (agreements.metadata->>'lead_id')::bigint
                                          AND leads.company_id = agreements.company_id)
    SQL
  end

  def down
    remove_index :agreements, name: 'idx_agreements_company_lead', if_exists: true
    remove_column :agreements, :lead_id, if_exists: true
  end
end

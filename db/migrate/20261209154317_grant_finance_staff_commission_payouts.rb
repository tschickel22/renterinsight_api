# frozen_string_literal: true

# The commission payments controller checks commission_payments:mark_paid (mark paid,
# bulk mark paid) and commission_payments:reverse (reverse, undo reversal), and the
# payment screens hide those buttons without them. Neither action existed in any
# database, so only admins, who skip the role check, could pay out a commission. The
# Finance Staff (bookkeeper) role could approve a payment and then go no further.
#
# Creates the two actions and grants them on commission_payments to the shared system
# Finance Staff and Company Administrator roles (company_id nil). Custom company roles
# are left alone; a company admin can add the actions to them. Additive and safe to
# re-run: an existing row, including an explicit revoke, is never changed.
class GrantFinanceStaffCommissionPayouts < ActiveRecord::Migration[8.0]
  ACTIONS = {
    'mark_paid' => ['Mark Paid', 'Record that a commission payment was paid out'],
    'reverse' => ['Reverse', 'Reverse a paid commission payment, or undo a reversal']
  }.freeze

  class MigrationAction < ActiveRecord::Base
    self.table_name = 'actions'
  end

  def up
    action_ids = ACTIONS.map do |key, (name, description)|
      MigrationAction.find_or_create_by!(key: key) do |a|
        a.name = name
        a.description = description
      end.id
    end

    resource_id = select_value("SELECT id FROM resources WHERE key = 'commission_payments'")
    scope_id = select_value("SELECT id FROM scopes WHERE key = 'all'")
    return unless resource_id && scope_id

    role_ids = select_values(<<~SQL)
      SELECT id FROM roles
      WHERE company_id IS NULL AND is_system_role = true
        AND key IN ('finance_staff', 'company_admin')
    SQL

    role_ids.each do |role_id|
      action_ids.each do |action_id|
        execute(<<~SQL)
          INSERT INTO role_permissions (role_id, resource_id, action_id, scope_id, granted, created_at, updated_at)
          SELECT #{Integer(role_id)}, #{Integer(resource_id)}, #{Integer(action_id)}, #{Integer(scope_id)}, true, NOW(), NOW()
          WHERE NOT EXISTS (
            SELECT 1 FROM role_permissions
            WHERE role_id = #{Integer(role_id)} AND resource_id = #{Integer(resource_id)}
              AND action_id = #{Integer(action_id)} AND scope_id = #{Integer(scope_id)}
          )
        SQL
      end
    end

    # PermissionService caches every check for an hour; drop the cached denials.
    Role.clear_permission_caches! if role_ids.any?
  end

  def down
    # Additive data fix. Leave the grants in place.
  end
end

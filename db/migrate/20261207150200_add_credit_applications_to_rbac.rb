# frozen_string_literal: true

# Who may open a credit application (Tom, 2026-12-07): company admins and
# platform admins, and any role the dealer grants it to. Read is the only
# action that means anything here.
#
# Opening means the signed PDF and the answers. Anyone who reads agreements
# still sees that an application exists, its status and who it is from.
class AddCreditApplicationsToRbac < ActiveRecord::Migration[8.0]
  def up
    resource = Resource.find_or_create_by!(key: 'credit_applications') do |r|
      r.name = 'Credit Applications'
      r.description = 'Read: open credit applications (sensitive agreements): the signed PDF, the answers and sharing. ' \
                      'Without it a person still sees that an application exists and its status.'
      r.category = 'operations'
      r.active = true
      r.position = 116
    end

    all_scope = Scope.find_or_create_by!(key: 'all') { |s| s.name = 'All' }
    read = Action.find_or_create_by!(key: 'read') { |a| a.name = 'Read' }

    Role.where(key: %w[company_admin platform_admin]).find_each do |role|
      RolePermission.find_or_create_by!(role: role, resource: resource, action: read, scope: all_scope) do |rp|
        rp.granted = true
      end
    end
  end

  def down
    resource = Resource.find_by(key: 'credit_applications')
    return unless resource

    RolePermission.where(resource: resource).delete_all
    resource.destroy
  end
end

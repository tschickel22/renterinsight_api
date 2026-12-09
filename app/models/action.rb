# frozen_string_literal: true

# Action Model
# 
# Represents system-defined actions that can be performed on resources.
# Actions are platform-level and seeded by migrations.
# 
# Examples: 'create', 'read', 'update', 'delete', 'export', 'manage', etc.

class Action < ApplicationRecord
  # Associations
  has_many :role_permissions, dependent: :destroy
  has_many :roles, through: :role_permissions

  # Validations
  validates :key, presence: true, uniqueness: true, length: { maximum: 100 }
  validates :name, presence: true

  # Class methods
  def self.seed_defaults
    [
      { key: 'create', name: 'Create', description: 'Add new records' },
      { key: 'read', name: 'Read', description: 'View existing records' },
      { key: 'update', name: 'Update', description: 'Edit existing records' },
      { key: 'delete', name: 'Delete', description: 'Remove or archive records' },
      { key: 'export', name: 'Export', description: 'Download data as CSV/PDF' },
      { key: 'import', name: 'Import', description: 'Bulk upload data' },
      { key: 'manage', name: 'Manage Settings', description: 'Configure resource settings' },
      { key: 'assign', name: 'Assign Access', description: 'Grant access to other users' },
      { key: 'view_pii', name: 'View PII', description: 'Access sensitive personal information' },
      { key: 'approve', name: 'Approve', description: 'Approve requests and workflows' },
      # Commission payment verbs. The commission payments controller and the payment
      # screens check these by name; until 2026-12-09 no database had them, so only
      # admins (who skip the role check) could mark a commission paid or reverse one.
      { key: 'mark_paid', name: 'Mark Paid', description: 'Record that a commission payment was paid out' },
      { key: 'reverse', name: 'Reverse', description: 'Reverse a paid commission payment, or undo a reversal' },
      # Deal Desk verbs (Section 25). 'read' is reused above.
      { key: 'write', name: 'Write/Build', description: 'Build and autosave working structures (Deal Desk)' },
      { key: 'quote', name: 'Quote', description: 'Generate a quote from a structure (Deal Desk)' },
      { key: 'configure', name: 'Configure', description: 'Configure lender programs, fees, F&I, desk settings (Deal Desk)' },
      { key: 'transfer_unit', name: 'Transfer Unit', description: 'Initiate cross-location unit transfer (Deal Desk — manager)' },
      { key: 'swap_unit', name: 'Swap Unit', description: 'Apply/revert a unit swap on the deal: repoint the home, replace the home line, sync inventory (Deal Desk — manager)' }
    ].each do |action_data|
      find_or_create_by!(key: action_data[:key]) do |action|
        action.name = action_data[:name]
        action.description = action_data[:description]
      end
    end
  end
end

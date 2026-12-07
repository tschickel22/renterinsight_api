# frozen_string_literal: true

module CreditApplications
  # Who may open a credit application: its signed PDF, its answers, and the
  # share and download buttons (Tom, 2026-12-07). Company admins and platform
  # admins always; any other role the dealer grants Credit Applications: Read.
  # Everyone who reads agreements still sees that one exists and its status.
  module Access
    def self.open?(user, agreement)
      return true unless agreement&.credit_application?
      return false if user.nil?

      user.effective_admin? || user.has_permission?('credit_applications', 'read')
    end
  end
end

# frozen_string_literal: true

# Agreements Sign in person took out of draft before Agreement#in_person_only?
# existed: still out for signature, started at the desk, and never sent a link
# (no "sent" or "reminder_sent" in their audit log). Marked so automatic
# reminders skip them and the app shows "Signing in person". On production on
# 2026-12-10 that was agreement 109 alone. Data only, safe to run again.
class MarkInPersonOnlyAgreements < ActiveRecord::Migration[8.0]
  def up
    execute <<~SQL
      UPDATE agreements a
         SET metadata = COALESCE(a.metadata, '{}'::jsonb) || '{"in_person_only": true}'::jsonb
       WHERE a.status IN ('sent', 'viewed', 'partially_signed')
         AND EXISTS (SELECT 1 FROM agreement_audit_logs l
                      WHERE l.agreement_id = a.id AND l.action = 'in_person_started')
         AND NOT EXISTS (SELECT 1 FROM agreement_audit_logs l
                          WHERE l.agreement_id = a.id AND l.action IN ('sent', 'reminder_sent'))
    SQL
  end

  def down
    # The mark is harmless to keep.
  end
end

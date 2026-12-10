# frozen_string_literal: true

# Sign in person used to move a draft to "sent" without sending anything, which
# read as if it had been emailed and locked the dealer out of editing (prod
# agreements 109 and 112, 2026-12-10). It now leaves a draft a draft. This puts
# back the ones it moved: started at the desk, never sent a link (no "sent" or
# "reminder_sent" in their audit log) and signed by nobody, back to draft with no
# sent date. One a buyer already signed at the desk keeps its status but loses the
# sent date, so automatic reminders (which need it) do not email a link nobody
# was sent. Also drops the "in_person_only" mark staging carried for a day.
# Data only, safe to run again.
class InPersonAgreementsBackToDraft < ActiveRecord::Migration[8.0]
  IN_PERSON_ONLY = <<~SQL.squish
    EXISTS (SELECT 1 FROM agreement_audit_logs l WHERE l.agreement_id = a.id AND l.action = 'in_person_started')
    AND NOT EXISTS (SELECT 1 FROM agreement_audit_logs l WHERE l.agreement_id = a.id AND l.action IN ('sent', 'reminder_sent'))
  SQL

  def up
    execute <<~SQL
      UPDATE agreements a
         SET status = 'draft', sent_at = NULL
       WHERE a.status IN ('sent', 'viewed')
         AND #{IN_PERSON_ONLY}
         AND NOT EXISTS (SELECT 1 FROM agreement_signers s
                          WHERE s.agreement_id = a.id AND s.status IN ('signed', 'declined'))
    SQL

    execute <<~SQL
      UPDATE agreements a
         SET sent_at = NULL
       WHERE a.status = 'partially_signed'
         AND #{IN_PERSON_ONLY}
    SQL

    execute <<~SQL
      UPDATE agreements SET metadata = metadata - 'in_person_only' WHERE metadata ? 'in_person_only'
    SQL
  end

  def down
    # Nothing to put back: the old status said something that was not so.
  end
end

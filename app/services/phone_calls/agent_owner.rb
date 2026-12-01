# frozen_string_literal: true

module PhoneCalls
  # Who owns a lead the phone system makes: the rep who handled the call or
  # text, as 3CX names them (extension email, else first and last name), when
  # they are an active user. Asked for by Easy Homesource (2026-12-01): leads
  # used to go to the "Texts from new people" owner, who then handed each one
  # to the rep by hand.
  #
  # When 3CX names nobody (a queue or ring group extension, the auto
  # attendant, voicemail), the lead still goes to that default owner, and the
  # log remembers it (phone_call_logs.waiting_owner_id). The first named rep on
  # a later call or text with the number takes the lead over, as long as it
  # still has that owner, is still new, and is under HANDOFF_WINDOW old. A
  # lead someone has assigned or worked by then stays where it is.
  module AgentOwner
    HANDOFF_WINDOW = 14.days

    module_function

    # The active user 3CX named on this report, or nil.
    def match(company, a)
      users = company.users.where(status: 'active')
      email = a[:agent_email].to_s.strip.downcase
      by_email = email.present? && users.where('LOWER(email) = ?', email).first
      return by_email if by_email

      name = a[:agent_name].to_s.squish
      return nil if name.blank?

      first, last = name.split(/\s+/, 2)
      users.where('LOWER(first_name) = ? AND LOWER(COALESCE(last_name, \'\')) = ?',
                  first.to_s.downcase, last.to_s.downcase).first
    end

    # A lead the phone system made without a named rep, still waiting for one:
    # give it to agent. Returns true when the owner changed.
    def hand_off!(company, record, agent)
      return false unless agent && record.is_a?(Lead)

      waiting = company.phone_call_logs.where(loggable: record).where.not(waiting_owner_id: nil).order(:id).first
      return false unless waiting

      unchanged = record.owner_id == waiting.waiting_owner_id && record.status.to_s == 'new' &&
                  record.created_at > HANDOFF_WINDOW.ago
      waiting.update_columns(waiting_owner_id: nil)
      return false unless unchanged && record.owner_id != agent.id

      record.update!(owner_id: agent.id)
      true
    rescue StandardError => e
      Rails.logger.error "[PhoneCalls::AgentOwner] handoff failed for lead #{record&.id}: #{e.class}: #{e.message}"
      false
    end
  end
end

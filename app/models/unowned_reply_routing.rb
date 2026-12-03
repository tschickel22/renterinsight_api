# frozen_string_literal: true

# Who is told about an email reply on a lead, contact or account that nobody owns
# (or whose owner is no longer active). One person, chosen by the dealer under
# Company Settings, Communications, Email. InboundEmail::ReplyNotifier reads it.
#
# Unset, or the person is no longer active: the company's admins are told, so a
# reply never lands on whoever happens to sort first among the users. Saved per
# company in Settings ('Company', id, KEY), like UnmatchedTextRouting.
class UnownedReplyRouting
  KEY = 'email_unowned_replies'

  attr_reader :company

  def initialize(company)
    @company = company
  end

  def user_id
    (Setting.get('Company', company.id, KEY, {}) || {}).to_h['user_id'].presence&.to_i
  end

  # The chosen person, if they are still an active user of this company.
  def user
    return nil unless user_id

    company.users.where(status: 'active').find_by(id: user_id)
  end

  # user_id blank clears it (admins are told).
  def save!(user_id:)
    user_id = user_id.presence&.to_i
    if user_id && !company.users.where(status: 'active').exists?(id: user_id)
      raise ArgumentError, 'Choose someone at this dealership'
    end

    Setting.set('Company', company.id, KEY, { 'user_id' => user_id })
    self
  end

  def as_json(*)
    { user_id: user&.id }
  end
end

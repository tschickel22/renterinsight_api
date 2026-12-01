# frozen_string_literal: true

# A lead the phone system made while nobody was named on the call (a queue,
# the auto attendant, voicemail) goes to the dealer's default owner. This
# remembers who that was, so the first rep 3CX names on a later call or text
# with the number can take the lead over (PhoneCalls::AgentOwner).
class AddWaitingOwnerIdToPhoneCallLogs < ActiveRecord::Migration[8.0]
  def change
    add_column :phone_call_logs, :waiting_owner_id, :bigint
  end
end

# frozen_string_literal: true

# Queue for Check Printing used to post a bill payment (debit AP, credit the
# bank) and mark the bill Paid the moment the check was queued, before any
# check existed. A payment by a queued check now waits here until the check
# prints, and posts then. Existing rows stay false: they already posted.
class AddAwaitingPrintToBillPayments < ActiveRecord::Migration[8.0]
  def change
    add_column :bill_payments, :awaiting_print, :boolean, default: false, null: false
  end
end

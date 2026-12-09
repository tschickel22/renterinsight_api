# frozen_string_literal: true

# Recurring journal entries and bills post on their own each morning
# (RecurringEntriesJob). When a run cannot post (a closed month, a missing
# account, an entry that does not balance) the reason is kept here so the
# Recurring page and the Accounting Dashboard can show it. Cleared by the next
# run that posts. Additive only.
class AddLastRunErrorToRecurringTemplates < ActiveRecord::Migration[8.0]
  def change
    add_column :recurring_journal_entries, :last_run_error, :jsonb
    add_column :recurring_bills, :last_run_error, :jsonb
  end
end

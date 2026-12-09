# frozen_string_literal: true

# Write Check asks for the expense account a check pays for, and says the
# check posts to the books when it prints. Nothing kept the account, so a
# written check printed with no journal entry. It is kept here now.
class AddExpenseAccountToPrintedChecks < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def change
    add_column :printed_checks, :expense_account_id, :bigint
    add_index :printed_checks, :expense_account_id, algorithm: :concurrently
  end
end

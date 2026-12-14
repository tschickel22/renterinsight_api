# frozen_string_literal: true

# Where a trade-in's loan payoff waits until the dealer pays it (2026-12-14), on
# every chart made from our standard one. A dealer who already uses 2030, or has
# their own chart, keeps it as it is: the payoff then goes to their accounts
# payable account (Accounting::TradeInAccounts).
class AddTradeInPayoffsAccount < ActiveRecord::Migration[8.0]
  def up
    execute <<~SQL.squish
      INSERT INTO chart_of_accounts (company_id, account_number, name, account_type, sub_type, normal_balance, parent_id,
                                     is_header, is_active, is_system, position, created_at, updated_at)
      SELECT payables.company_id, '2030', 'Trade-In Payoffs Payable', 'liability', 'current_liability', 'credit', payables.parent_id,
             FALSE, TRUE, FALSE, payables.position, NOW(), NOW()
      FROM chart_of_accounts payables
      JOIN chart_of_accounts used ON used.company_id = payables.company_id AND used.account_number = '1220' AND used.sub_type = 'inventory'
      WHERE payables.account_number = '2010' AND payables.name = 'Trade Payables'
      ON CONFLICT (company_id, account_number) DO NOTHING
    SQL
  end

  # Left in place: entries may be posted to it.
  def down; end
end

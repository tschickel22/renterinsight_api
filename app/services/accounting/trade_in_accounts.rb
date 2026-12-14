# frozen_string_literal: true

module Accounting
  # Where homes and trade-ins sit on the books (Tom, 2026-12-14).
  #
  # Home inventory: the dealer's own account when set in Accounting Settings, else
  # Used Home Inventory for a used home and New Home Inventory for a new one. The
  # trade taken in, the home received and the home sold all ask here, so a trade's
  # value comes back out of the account it went into.
  module TradeInAccounts
    module_function

    def home_inventory(company, used: false)
      AccountingSettings.for_company(company).default_vehicle_inventory_account ||
        (used_home_inventory(company) if used) ||
        company.chart_of_accounts.find_by(account_number: '1210')
    end

    # By name, not by number: 1220 on our standard chart, but parts and supplies on
    # some dealers' own.
    def used_home_inventory(company)
      posting(company).where(account_type: 'asset', sub_type: 'inventory')
                      .where("name ~* '\\m(used|pre-?owned)\\M' AND name !~* 'part'").order(:account_number).first
    end

    # What the dealer still owes the lender on a trade. Its own account, or
    # accounts payable for a chart without one.
    def payoff(company)
      posting(company).where(account_type: 'liability').where("name ~* 'trade.*payoff'").order(:account_number).first ||
        AccountingSettings.for_company(company).default_ap_account
    end

    def posting(company) = company.chart_of_accounts.where(is_header: [false, nil], is_active: [true, nil])
  end
end

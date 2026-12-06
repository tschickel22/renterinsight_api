# frozen_string_literal: true

module Accounting
  # Which ledger account a bank account most likely belongs to. Connect a bank
  # makes a bank account for each account picked at the bank, but with no
  # ledger account, and an unlinked bank account can't take a deposit or post
  # a feed line (Coastal Breeze, 2026-12-06). Bank Transactions asks right
  # after connecting, with this as the answer already picked.
  #
  # A suggestion is made only when it is clear: one ledger account of the
  # right kind that no other bank account uses, or one whose name says the
  # same thing (Checking, Savings, the card's brand). Otherwise the person picks.
  class BankLedgerSuggestion
    NAME_HINTS = {
      'checking' => /checking|operating/i,
      'savings' => /saving|reserve|money market/i,
      'credit_card' => /credit card|visa|amex|american express|mastercard|discover/i
    }.freeze
    OTHER_KIND = { 'checking' => 'savings', 'savings' => 'checking' }.freeze

    def initialize(company)
      @company = company
    end

    # taken: ledger account ids already promised in this round (two new
    # checking accounts must not both be offered 1010).
    def for(bank, taken: [])
      pool = candidates(bank).reject { |a| taken.include?(a.id) }
      # Never a checking account onto "Savings / Reserve", or the other way round.
      other = OTHER_KIND[bank.account_type]
      pool = pool.reject { |a| a.name.to_s.match?(NAME_HINTS[other]) && !a.name.to_s.match?(NAME_HINTS[bank.account_type]) } if other
      return pool.first if pool.one?

      hint = NAME_HINTS[bank.account_type]
      named = hint ? pool.select { |a| a.name.to_s.match?(hint) } : []
      # The card's own brand in both names (Amex and "American Express Card").
      if bank.account_type == 'credit_card' && named.many?
        brand = bank.bank_name.to_s[/visa|amex|american express|mastercard|discover|chase|capital one|citi/i]
        named = named.select { |a| a.name.to_s.downcase.include?(brand.downcase) } if brand
      end
      # Operating Checking beside Payroll Checking (Coastal Breeze's chart):
      # the first checking account connected is the operating one.
      if bank.account_type == 'checking' && named.many?
        operating = named.select { |a| a.name.to_s.match?(/operating/i) }
        named = operating if operating.one?
      end
      named.one? ? named.first : nil
    end

    # Every ledger account this bank account could be linked to, for the picker.
    def candidates(bank)
      used = @company.bank_accounts.where(is_deleted: [false, nil]).where.not(id: bank.id)
                     .where.not(chart_of_account_id: nil).pluck(:chart_of_account_id)
      scope = @company.chart_of_accounts.where(is_header: [false, nil]).where(is_active: [true, nil]).where.not(id: used)
      scope = if bank.account_type == 'credit_card'
                scope.where(account_type: 'liability').where(sub_type: [nil, '', 'current_liability'])
              else
                scope.where(account_type: 'asset', sub_type: 'bank')
              end
      scope.order(:account_number).to_a
    end
  end
end

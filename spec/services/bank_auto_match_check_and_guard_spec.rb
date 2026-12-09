# frozen_string_literal: true

require 'rails_helper'

# Auto-Match's check-number step took the first entry whose memo held
# "check" then the reference anywhere (1047 took "Check 10470"), at any
# amount, on any account, already matched or not. And an auto-confirm rule
# posted a line a second time when the same money was a hand-typed entry a
# day away, and a line that could not post kept no reason.
RSpec.describe BankTransactionMatchingService, 'check numbers and auto-confirm guard' do
  let(:company) { Company.create!(name: "C-#{SecureRandom.hex(4)}") }
  let(:user) { company.users.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Ok', password: 'Pass1234!', role: 'admin', status: 'active') }
  let(:service) { described_class.new(company) }

  def gl!(number, name, type)
    company.chart_of_accounts.create!(account_number: number, name: name, account_type: type,
                                      normal_balance: %w[asset expense].include?(type) ? 'debit' : 'credit',
                                      is_active: true, is_header: false)
  end

  let!(:cash_gl) { gl!('1971', 'Checking', 'asset') }
  let!(:supplies) { gl!('6971', 'Supplies', 'expense') }
  let(:bank) { company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: cash_gl) }
  let(:date) { Date.new(2026, 3, 10) }

  def txn!(amount, description: 'CHECK 1047', reference: '1047', on: bank)
    company.bank_transactions.create!(bank_account: on, description: description, amount: amount, reference_number: reference,
                                      transaction_date: date, status: 'unmatched')
  end

  def entry!(amount, memo:, on: date - 10)
    Accounting::ManualPostingService.new(company).post_simple!(debit_account: supplies, credit_account: cash_gl,
                                                               amount: BigDecimal(amount.to_s), memo: memo, entry_date: on)
  end

  around { |ex| Current.set(user: user, company_id: company.id) { ex.run } }

  describe 'check number step' do
    it 'takes the entry for this check and amount, not a longer check number' do
      entry!(250, memo: 'Check 10470 to Acme')
      right = entry!(250, memo: 'Check #1047 to Acme')
      t = txn!(-250)

      service.auto_match(t)
      expect(t.reload.matched_journal_entry).to eq(right)
    end

    it 'does not take a check entry for a different amount' do
      entry!(999, memo: 'Check 1047 to Acme')
      t = txn!(-250)

      service.auto_match(t)
      expect(t.reload).to have_attributes(status: 'unmatched', matched_journal_entry_id: nil)
    end

    it 'does not take an entry another line is already matched to' do
      je = entry!(250, memo: 'Check 1047 to Acme')
      first = txn!(-250, reference: nil, description: 'OTHER')
      first.match_to_journal_entry!(je, source: 'manual')
      t = txn!(-250)

      service.auto_match(t)
      expect(t.reload.matched_journal_entry_id).to be_nil
    end

    it 'finds a printed check by its number when the feed reference is its own id' do
      je = entry!(250, memo: 'Paid Acme')
      company.printed_checks.create!(bank_account: bank, journal_entry: je, paid_to: 'Acme', amount: 250,
                                     status: PrintedCheck::STATUS_PRINTED, check_number: '1047')
      t = txn!(-250, reference: 'trxn_1AbCdEf', description: 'CHECK 1047')

      service.auto_match(t)
      expect(t.reload.matched_journal_entry).to eq(je)
    end

    it 'reads no check number from a feed id' do
      entry!(250, memo: 'Check 1047 to Acme')
      t = txn!(-250, reference: 'trxn_1047', description: 'ACME SUPPLY')

      expect(service.send(:find_by_check_number, t)).to be_nil
    end
  end

  describe 'auto-confirm rule' do
    before do
      company.bank_rules.create!(name: 'Depot', match_type: 'contains', match_field: 'description', match_value: 'HOME DEPOT',
                                 transaction_direction: 'withdrawal', action_type: 'categorize', assign_account_id: supplies.id,
                                 auto_confirm: true, priority: 1, is_active: true)
    end

    it 'holds a line whose amount is a hand-typed entry a few days away, and says why' do
      je = entry!(42.50, memo: 'by hand', on: date - 2)
      t = txn!(-42.50, description: 'HOME DEPOT', reference: nil)

      expect { service.auto_match(t) }.not_to(change { company.journal_entries.count })
      t.reload
      expect(t).to have_attributes(status: 'unmatched', matched_journal_entry_id: nil)
      expect(t.review_reason).to include(je.entry_number.to_s)
    end

    it 'says why when the line cannot post' do
      loose = company.bank_accounts.create!(bank_name: 'Loose', account_type: 'checking', account_purpose: 'sync_only')
      t = txn!(-9.99, description: 'HOME DEPOT', reference: nil, on: loose)

      service.auto_match(t)
      expect(t.reload).to have_attributes(status: 'unmatched', matched_journal_entry_id: nil)
      expect(t.review_reason).to be_present
    end
  end
end

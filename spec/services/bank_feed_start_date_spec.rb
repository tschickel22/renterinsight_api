# frozen_string_literal: true

require 'rails_helper'

# A QuickBooks switch sets a bank account's feed_start_date to the day
# after cutover. Lines dated before it are already inside the opening
# balances, so neither the Stripe feed nor a CSV import may add them again.
RSpec.describe 'Bank feed start date' do
  let(:company) { Company.create!(name: "C-#{SecureRandom.hex(4)}") }
  let(:gl) do
    company.chart_of_accounts.create!(account_number: '1971', name: 'Checking', account_type: 'asset', normal_balance: 'debit')
  end
  let(:bank) do
    company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: gl,
                                  stripe_fc_account_id: 'fca_123', stripe_fc_status: 'active', feed_start_date: Date.new(2026, 10, 1))
  end

  describe StripeBankFeedService do
    let(:txns) do
      [
        Struct.new(:id, :transacted_at, :status_transitions, :description, :amount)
              .new('txn_old', Time.zone.local(2026, 9, 30, 12).to_i, nil, 'Before cutover', -5000),
        Struct.new(:id, :transacted_at, :status_transitions, :description, :amount)
              .new('txn_new', Time.zone.local(2026, 10, 1, 12).to_i, nil, 'After cutover', 2500)
      ]
    end

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('STRIPE_SECRET_KEY').and_return('sk_test_123')
      # The service calls refresh, which this stripe gem version does not define.
      without_partial_double_verification { allow(Stripe::FinancialConnections::Account).to receive(:refresh) }
      allow(Stripe::FinancialConnections::Transaction).to receive(:list)
        .and_return(Struct.new(:data, :has_more).new(txns, false))
      allow_any_instance_of(BankTransactionMatchingService).to receive(:auto_match_all)
    end

    it 'skips lines dated before the feed start date and asks only from it' do
      result = StripeBankFeedService.new(company).sync_transactions(bank)

      expect(result).to eq(imported: 1, skipped: 1)
      expect(bank.bank_transactions.pluck(:stripe_txn_id)).to eq(['txn_new'])
      expect(Stripe::FinancialConnections::Transaction).to have_received(:list)
        .with(hash_including(transacted_at: { gte: Date.new(2026, 10, 1).beginning_of_day.to_i }))
    end

    # A bank can send a line days after its date. Asking only for lines dated
    # after the last sync dropped Easy Homesource's 12/01 card charges that
    # arrived on 12/08 (2026-12-08). Each sync looks back 30 days.
    it 'looks back 30 days before the last sync for lines the bank sent late' do
      bank.update_columns(feed_start_date: nil, stripe_fc_last_synced_at: Time.zone.local(2026, 10, 20, 12))
      bank.bank_transactions.create!(company: company, transaction_date: Date.new(2026, 10, 1), amount: 25, description: 'After cutover',
                                     stripe_txn_id: 'txn_new', status: 'unmatched', transaction_type: 'credit')

      result = StripeBankFeedService.new(company).sync_transactions(bank)

      expect(Stripe::FinancialConnections::Transaction).to have_received(:list)
        .with(hash_including(transacted_at: { gte: Time.zone.local(2026, 9, 20, 12).to_i }))
      expect(result).to eq(imported: 1, skipped: 1)
      expect(bank.bank_transactions.where(stripe_txn_id: 'txn_new').count).to eq(1)
    end

    # Easy Homesource's card sent a charge as pending, then voided it and
    # sent the posted charge as a new line; both came in (2026-12-08).
    it 'never imports a voided line, and excludes one already here that nobody matched' do
      bank.update_columns(feed_start_date: nil)
      pending = Struct.new(:id, :transacted_at, :status_transitions, :description, :amount, :status)
                      .new('txn_pending', Time.zone.local(2026, 10, 1, 9).to_i, nil, 'MAIL/TELEPHONE ORDER', -32_043, 'void')
      posted = Struct.new(:id, :transacted_at, :status_transitions, :description, :amount, :status)
                     .new('txn_posted', Time.zone.local(2026, 10, 1, 9).to_i, nil, 'Google ADS', -32_043, 'posted')
      matched_void = Struct.new(:id, :transacted_at, :status_transitions, :description, :amount, :status)
                           .new('txn_matched', Time.zone.local(2026, 10, 1, 9).to_i, nil, 'Old', -100, 'void')
      allow(Stripe::FinancialConnections::Transaction).to receive(:list)
        .and_return(Struct.new(:data, :has_more).new([pending, posted, matched_void], false))
      line = ->(id, status) { bank.bank_transactions.create!(company: company, transaction_date: Date.new(2026, 10, 1), amount: -1, description: id, stripe_txn_id: id, status: status, transaction_type: 'debit') }
      line.call('txn_pending', 'unmatched')
      line.call('txn_matched', 'matched')

      result = StripeBankFeedService.new(company).sync_transactions(bank)

      expect(result).to include(imported: 1, replaced: 1)
      expect(bank.bank_transactions.find_by(stripe_txn_id: 'txn_pending')).to have_attributes(status: 'excluded', excluded_reason: /replaced this pending line/)
      expect(bank.bank_transactions.find_by(stripe_txn_id: 'txn_matched').status).to eq('matched')
      expect(bank.bank_transactions.where(stripe_txn_id: 'txn_posted').count).to eq(1)
    end

    it 'imports everything when no start date is set' do
      bank.update_column(:feed_start_date, nil)
      expect(StripeBankFeedService.new(company).sync_transactions(bank)).to eq(imported: 2, skipped: 0)
    end
  end

  describe BankTransactionImportService do
    it 'skips CSV lines dated before the feed start date' do
      result = described_class.new(company).import(
        bank_account: bank, rows: [['09/30/2026', 'Before', '-10.00'], ['10/01/2026', 'After', '20.00']],
        column_map: { date: 0, description: 1, amount: 2 }
      )
      expect(result).to include(imported: 1, skipped: 1)
      expect(bank.bank_transactions.pluck(:description)).to eq(['After'])
    end
  end
end

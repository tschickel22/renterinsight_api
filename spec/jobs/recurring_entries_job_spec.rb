# frozen_string_literal: true

require 'rails_helper'

# Recurring journal entries and bills never ran on their own (Tom, 2026-12-09):
# RecurringBillsJob existed but was never scheduled, and recurring journal
# entries had only Generate now. RecurringEntriesJob posts what is due each
# morning on the company's own clock, once.
RSpec.describe RecurringEntriesJob do
  # Noon in New York (the default company time zone), Dec 9 2026.
  let(:noon) { Time.utc(2026, 12, 9, 17, 0) }
  let(:today) { Date.new(2026, 12, 9) }

  let(:company) { Company.create!(name: "R-#{SecureRandom.hex(4)}") }
  let!(:accounting) { TenantModuleOverride.create!(company: company, module_key: 'finance.accounting', is_enabled: true) }

  def gl!(number, name, type)
    company.chart_of_accounts.create!(account_number: number, name: name, account_type: type,
                                      normal_balance: %w[asset expense].include?(type) ? 'debit' : 'credit',
                                      is_active: true, is_header: false, sub_type: (type == 'asset' ? 'bank' : nil))
  end

  let!(:bank) { gl!('1971', 'Checking', 'asset') }
  let!(:accrued) { gl!('2971', 'Accrued rent', 'liability') }
  let!(:rent) { gl!('6971', 'Lot rent', 'expense') }

  def template!(name: 'Lot lease', next_run_date: Date.new(2026, 10, 1), amount: 1_200, **attrs)
    company.recurring_journal_entries.create!(
      name: name, frequency: 'monthly', next_run_date: next_run_date, is_active: true, auto_post: true,
      template_lines: [
        { 'chart_of_account_id' => rent.id, 'debit_amount' => amount, 'credit_amount' => 0 },
        { 'chart_of_account_id' => accrued.id, 'debit_amount' => 0, 'credit_amount' => amount }
      ], **attrs
    )
  end

  def entries_for(template)
    company.journal_entries.where(source_entity: template).order(:entry_date)
  end

  around { |ex| travel_to(noon) { ex.run } }

  it 'catches up every missed occurrence up to today and none after it' do
    t = template!(next_run_date: Date.new(2026, 10, 1))

    described_class.perform_now

    expect(entries_for(t).pluck(:entry_date)).to eq([Date.new(2026, 10, 1), Date.new(2026, 11, 1), Date.new(2026, 12, 1)])
    expect(entries_for(t).first.source_type).to eq('recurring')
    expect(t.reload.next_run_date).to eq(Date.new(2027, 1, 1))
    expect(t.last_run_at).to be_present
  end

  it 'posts nothing more when it runs twice, or when Generate now races it' do
    t = template!(next_run_date: today)
    described_class.perform_now
    described_class.perform_now

    expect(entries_for(t).count).to eq(1)
    expect(t.reload.generate_entry!).to be_nil
    expect(t.last_error[:code]).to eq('not_due')
  end

  it 'never posts the same occurrence twice: an entry already there only moves the date on' do
    t = template!(next_run_date: today)
    t.generate_entry!
    t.update_columns(next_run_date: today) # as if the date had not moved on

    described_class.perform_now

    expect(entries_for(t).count).to eq(1)
    expect(t.reload.next_run_date).to eq(Date.new(2027, 1, 9))
  end

  it 'leaves templates with Auto-post off for someone to review' do
    t = template!(auto_post: false, next_run_date: today)
    described_class.perform_now
    expect(entries_for(t)).to be_empty
  end

  it 'skips inactive templates and stops at the end date' do
    off = template!(name: 'Off', is_active: false, next_run_date: today)
    ending = template!(name: 'Ending', next_run_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15))

    described_class.perform_now

    expect(entries_for(off)).to be_empty
    expect(entries_for(ending).pluck(:entry_date)).to eq([Date.new(2026, 11, 1)])
    expect(ending.reload.is_active).to be(false)
  end

  it 'skips a company without accounting' do
    accounting.update!(is_enabled: false)
    t = template!(next_run_date: today)
    described_class.perform_now
    expect(entries_for(t)).to be_empty
  end

  it 'waits for the morning on the company clock' do
    t = template!(next_run_date: today)
    travel(-7.hours) # 5am in New York
    described_class.perform_now
    expect(entries_for(t)).to be_empty

    travel(1.hour) # 6am
    described_class.perform_now
    expect(entries_for(t).count).to eq(1)
  end

  it 'does not post into a closed month, says why, and the other templates still run' do
    company.fiscal_periods.create!(fiscal_year: 2026, period_number: 11, start_date: Date.new(2026, 11, 1),
                                   end_date: Date.new(2026, 11, 30), status: 'closed')
    blocked = template!(name: 'Blocked', next_run_date: Date.new(2026, 11, 1))
    fine = template!(name: 'Fine', next_run_date: Date.new(2026, 12, 1))

    described_class.perform_now

    expect(entries_for(blocked)).to be_empty
    expect(blocked.reload.next_run_date).to eq(Date.new(2026, 11, 1))
    expect(blocked.last_run_error['code']).to eq('closed_period')
    expect(blocked.last_run_error['message']).to include('closed month')
    expect(entries_for(fine).count).to eq(1)
  end

  it 'records a template that cannot post and keeps going, then clears it once it posts' do
    broken = template!(name: 'Broken', next_run_date: today)
    broken.update_columns(template_lines: [
      { 'chart_of_account_id' => rent.id, 'debit_amount' => 100, 'credit_amount' => 0 },
      { 'chart_of_account_id' => accrued.id, 'debit_amount' => 0, 'credit_amount' => 90 }
    ])
    fine = template!(name: 'Fine', next_run_date: today)

    described_class.perform_now

    expect(broken.reload.last_run_error['code']).to eq('invalid')
    expect(entries_for(fine).count).to eq(1)

    broken.update_columns(template_lines: fine.template_lines)
    expect(broken.reload.generate_entry!(force: true)).to be_present
    expect(broken.reload.last_run_error).to be_nil
  end

  describe 'recurring bills' do
    def bill!(**attrs)
      company.recurring_bills.create!(
        name: 'Internet', amount: 89, frequency: 'monthly', next_due_date: Date.new(2026, 11, 5),
        expense_account: rent, payment_account: accrued, posting_type: 'ap', auto_post: true, is_active: true, **attrs
      )
    end

    it 'catches up and moves the due date on' do
      b = bill!
      described_class.perform_now
      described_class.perform_now

      expect(entries_for(b).pluck(:entry_date)).to eq([Date.new(2026, 11, 5), Date.new(2026, 12, 5)])
      expect(b.reload.next_due_date).to eq(Date.new(2027, 1, 5))
      expect(b.generated_count).to eq(2)
    end

    it 'posts the final run of a bill that ends, and stops (it used to roll the final run back)' do
      b = bill!(next_due_date: Date.new(2026, 12, 5), end_date: Date.new(2026, 12, 31))
      described_class.perform_now

      expect(entries_for(b).count).to eq(1)
      expect(b.reload.is_active).to be(false)
      expect(b.next_due_date).to eq(Date.new(2027, 1, 5))
    end
  end
end

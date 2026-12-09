# frozen_string_literal: true

require 'set'

class BankTransactionMatchingService
  def initialize(company)
    @company = company
  end

  def auto_match(bank_transaction)
    return if bank_transaction.matched?

    # An entry already in the books for this exact line wins over any rule:
    # a rule that categorizes it would post the money a second time.
    exact_matches = find_exact_matches(bank_transaction)
    if exact_matches.count == 1
      bank_transaction.match_to_journal_entry!(exact_matches.first.journal_entry, source: 'auto')
      return
    end

    if bank_transaction.withdrawal?
      check_match = find_by_check_number(bank_transaction)
      if check_match
        bank_transaction.match_to_journal_entry!(check_match, source: 'auto')
        return
      end
    end

    rule_result = apply_rules(bank_transaction)
    if rule_result
      handle_rule_match(bank_transaction, rule_result) if exact_matches.none?
      return
    end

    fuzzy_matches = find_fuzzy_matches(bank_transaction, days_range: 3)
    if fuzzy_matches.count == 1
      bank_transaction.match_to_journal_entry!(fuzzy_matches.first.journal_entry, source: 'auto')
    end
  end

  def auto_match_all(bank_account)
    matched_count = 0
    bank_account.bank_transactions.unmatched.find_each do |txn|
      auto_match(txn)
      matched_count += 1 if txn.reload.matched?
    end
    matched_count
  end

  # Entries already in the books for exactly this line (same date, amount and
  # side on the bank's GL account) that no feed line is matched to yet.
  # Categorizing a line that has one would post the money a second time.
  #
  # E109: an expense recorded as already paid (Record Expense, or a cost typed
  # on a project as already paid) and a bill payment are often dated a few
  # days before the bank or card posts them, so those count within a week
  # either way too. Other entries still need the same date, so two real
  # charges of the same amount on different days are not mistaken for one.
  def booked_entries(bank_transaction)
    exact = find_exact_matches(bank_transaction).select(:journal_entry_id)
    nearby = find_fuzzy_matches(bank_transaction, days_range: NEARBY_DAYS)
             .where('journal_entries.source_type = ? OR journal_entries.source_entity_type = ?', 'quick_entry', 'Bill')
             .where('journal_entries.source_entity_type IS DISTINCT FROM ?', 'AccountingImport') # QuickBooks' year matches only exactly
             .select(:journal_entry_id)
    JournalEntry.where(id: exact).or(JournalEntry.where(id: nearby)).order(:id).to_a
  end

  NEARBY_DAYS = 7

  # Any unmatched entry for this amount and side on the bank's GL account
  # within NEARBY_DAYS. QuickBooks history is left out, as in booked_entries.
  def maybe_booked_entry(bank_transaction)
    ids = find_fuzzy_matches(bank_transaction, days_range: NEARBY_DAYS)
          .where('journal_entries.source_entity_type IS DISTINCT FROM ?', 'AccountingImport')
          .select(:journal_entry_id)
    JournalEntry.where(id: ids).order(:entry_date, :id).first
  end

  # Why a rule should not post this line on its own, or nil.
  def hold_reason(bank_transaction)
    booked = booked_entries(bank_transaction)
    return BankTransaction::AlreadyBooked.new(booked).message if booked.any?

    # booked_entries only takes entries it is sure of, because Categorize
    # refuses on them. A rule posts with nobody looking, so any other entry
    # for the same amount and side within a week (a journal entry typed by
    # hand a day off, say) holds the line for a person to check.
    maybe = maybe_booked_entry(bank_transaction)
    if maybe
      return "Entry #{maybe.entry_number} on #{maybe.entry_date&.strftime('%m/%d/%Y')} is for the same amount. " \
             'If it records this transaction, match the line to it; otherwise categorize the line yourself.'
    end

    project = bank_transaction.project
    vendor = bank_transaction.try(:vendor)
    bills = bank_transaction.open_bills_paid_by(project: project, vendor: vendor)
    bills = open_bills_by_amount(bank_transaction) if bills.empty? && !bank_transaction.deposit?
    BankTransaction::PaysOpenBill.new(bills).message if bills.any?
  end

  # With no job or vendor on the rule: an open bill for exactly this amount.
  def open_bills_by_amount(bank_transaction)
    @company.bills.where(is_deleted: [false, nil], status: %w[pending partially_paid])
            .where(balance_due: bank_transaction.amount.abs).includes(:project, :vendor).limit(3).to_a
  end

  def suggest_matches(bank_transaction, limit: 5)
    return [] if bank_transaction.matched?

    bank_gl_account_id = bank_transaction.bank_account.chart_of_account_id
    return [] unless bank_gl_account_id

    je_lines = JournalEntryLine
      .joins(:journal_entry)
      .merge(JournalEntry.excluding_void_pairs)
      .where(
        chart_of_account_id: bank_gl_account_id,
        journal_entries: { company_id: @company.id, is_void: false }
      )
      .where(
        journal_entries: {
          entry_date: (bank_transaction.transaction_date - 14.days)..(bank_transaction.transaction_date + 14.days)
        }
      )
      .where.not(
        journal_entry_id: BankTransaction
          .where(bank_account_id: bank_transaction.bank_account_id)
          .where.not(matched_journal_entry_id: nil)
          .select(:matched_journal_entry_id)
      )
      .where.not(id: reconciled_line_ids)

    candidates = []
    je_lines.each do |line|
      score = calculate_match_score(bank_transaction, line)
      next if score < 0.2

      candidates << {
        journal_entry_id: line.journal_entry_id,
        journal_entry_line_id: line.id,
        entry_number: line.journal_entry.entry_number,
        entry_date: line.journal_entry.entry_date,
        memo: line.memo.presence || line.journal_entry.memo,
        debit: line.debit_amount.zero? ? nil : line.debit_amount,
        credit: line.credit_amount.zero? ? nil : line.credit_amount,
        line_amount: line.net_amount,
        score: score.round(3),
        source_type: line.journal_entry.source_type
      }
    end

    candidates.sort_by { |c| -c[:score] }.first(limit)
  end

  private

  def apply_rules(bank_transaction)
    rules = @company.bank_rules
      .active
      .for_account(bank_transaction.bank_account_id)
      .by_priority

    rules.find { |rule| rule.matches?(bank_transaction) }
  end

  def handle_rule_match(bank_transaction, rule)
    rule.record_match!

    if rule.exclude_rule?
      bank_transaction.exclude!(reason: rule.exclude_reason.presence || "Auto-excluded by rule: #{rule.name}")
      bank_transaction.update!(rule_id: rule.id)
      return
    end

    bank_transaction.update!(
      category_account_id: rule.assign_account_id,
      contact_id: rule.assign_contact_id,
      memo: rule.assign_memo.presence || bank_transaction.memo,
      # E99: a rule can file the line to a job (a project still open).
      project_id: rule.assign_project_id && @company.projects.not_deleted.where(id: rule.assign_project_id).pick(:id),
      rule_id: rule.id
    )

    # Without auto-confirm the rule only fills in the category for a person
    # to confirm: the line stays unmatched, because "matched" with no entry
    # behind it reads as booked when it is not (Heartland had 28 like that).
    # Auto-confirm posts, and a line that cannot post stays for review.
    return unless rule.auto_confirm

    # E109: a rule posts without anyone looking, so it must not post what is
    # already in the books (an expense recorded as already paid, a bill
    # payment) or what pays an open bill. Leave those for a person, and say why.
    if (reason = hold_reason(bank_transaction))
      bank_transaction.update!(review_reason: reason)
      return
    end

    BankTransaction.transaction do
      bank_transaction.update!(status: 'matched', matched_at: Time.current, matched_by: 'rule')
      bank_transaction.create_journal_entry_from_categorization!
    end
  rescue BankTransaction::PostingError => e
    Rails.logger.warn("[BankMatching] rule #{rule.id} could not post txn #{bank_transaction.id}: #{e.message}")
    # Say why on the line, as a held line does, so it does not sit with its
    # category filled in and no reason.
    bank_transaction.update_columns(review_reason: e.message) if bank_transaction.persisted?
  end

  # How far before the bank posts a check its entry may be dated (checks are
  # often cashed weeks later), and after.
  CHECK_DAYS_BEFORE = 180
  CHECK_DAYS_AFTER = 3

  # The check number on a withdrawal: the reference when it is all digits
  # (statement imports put it there), else "CHECK 1047" in the description.
  # A bank feed puts its own transaction id in the reference, which is not one.
  def check_number_of(bank_transaction)
    ref = bank_transaction.reference_number.to_s.strip
    number = ref if ref.match?(/\A\d{1,10}\z/)
    number ||= bank_transaction.description.to_s[/\bcheck\s*(?:no\.?|#)?\s*(\d{1,10})\b/i, 1]
    number&.sub(/\A0+(?=\d)/, '')
  end

  # The one entry for this check: printed from this bank account, a bill paid
  # by this check number from it, or a memo saying "Check 1047" (whole number,
  # so 1047 does not take Check 10470). It must also credit this bank's GL
  # account for exactly the amount, be dated near the line, and not be matched
  # or reconciled already. Nothing when there is not exactly one.
  def find_by_check_number(bank_transaction)
    number = check_number_of(bank_transaction)
    return nil if number.blank?

    bank_gl_account_id = bank_transaction.bank_account.chart_of_account_id
    return nil unless bank_gl_account_id

    printed = PrintedCheck.where(company_id: @company.id, bank_account_id: bank_transaction.bank_account_id,
                                 status: PrintedCheck::STATUS_PRINTED)
                          .where("ltrim(check_number, '0') = ?", number)
    paid = BillPayment.where(company_id: @company.id, bank_account_id: bank_transaction.bank_account_id)
                      .where(voided: [false, nil])
                      .where("ltrim(check_number, '0') = ?", number)
    memo_pattern = "\\mcheck\\s*(no\\.?|#)?\\s*0*#{number}\\M"
    by_memo = JournalEntry.where(company_id: @company.id)
                          .where('journal_entries.memo ~* ?', memo_pattern)

    entry_ids = printed.where.not(journal_entry_id: nil).pluck(:journal_entry_id) +
                BillPayment.where(id: printed.select(:bill_payment_id)).where.not(journal_entry_id: nil).pluck(:journal_entry_id) +
                paid.where.not(journal_entry_id: nil).pluck(:journal_entry_id)

    date = bank_transaction.transaction_date
    lines = JournalEntryLine
            .joins(:journal_entry)
            .merge(JournalEntry.excluding_void_pairs)
            .where(chart_of_account_id: bank_gl_account_id,
                   journal_entries: { company_id: @company.id, is_void: false,
                                      entry_date: (date - CHECK_DAYS_BEFORE.days)..(date + CHECK_DAYS_AFTER.days) })
            .where(matching_amount_condition(bank_transaction))
            .where.not(journal_entry_id: matched_je_ids(bank_transaction.bank_account_id))
            .where.not(id: reconciled_line_ids)
            .where('journal_entry_lines.journal_entry_id IN (?) OR journal_entry_lines.journal_entry_id IN (?)',
                   entry_ids.presence || [0], by_memo.select(:id))

    ids = lines.distinct.pluck(:journal_entry_id)
    ids.one? ? JournalEntry.find(ids.first) : nil
  end

  # Lines ticked in a completed reconciliation. A line that is only listed in
  # an open reconciliation, ticked or not, can still be matched to the bank.
  def reconciled_line_ids
    BankReconciliationItem.joins(:bank_reconciliation)
                          .where(cleared: true, bank_reconciliations: { company_id: @company.id, status: 'completed' })
                          .select(:journal_entry_line_id)
  end

  def find_exact_matches(bank_transaction)
    bank_gl_account_id = bank_transaction.bank_account.chart_of_account_id
    return JournalEntryLine.none unless bank_gl_account_id

    JournalEntryLine
      .joins(:journal_entry)
      .merge(JournalEntry.excluding_void_pairs)
      .where(
        chart_of_account_id: bank_gl_account_id,
        journal_entries: { company_id: @company.id, is_void: false, entry_date: bank_transaction.transaction_date }
      )
      .where(matching_amount_condition(bank_transaction))
      .where.not(journal_entry_id: matched_je_ids(bank_transaction.bank_account_id))
  end

  def find_fuzzy_matches(bank_transaction, days_range: 3)
    bank_gl_account_id = bank_transaction.bank_account.chart_of_account_id
    return JournalEntryLine.none unless bank_gl_account_id

    date_range = (bank_transaction.transaction_date - days_range.days)..(bank_transaction.transaction_date + days_range.days)

    JournalEntryLine
      .joins(:journal_entry)
      .merge(JournalEntry.excluding_void_pairs)
      .where(
        chart_of_account_id: bank_gl_account_id,
        journal_entries: { company_id: @company.id, is_void: false, entry_date: date_range }
      )
      .where(matching_amount_condition(bank_transaction))
      .where.not(journal_entry_id: matched_je_ids(bank_transaction.bank_account_id))
  end

  # Money into the bank is a debit on the bank's GL line, money out a credit.
  # This had the sides swapped, so a deposit only ever matched a withdrawal
  # of the same size.
  def matching_amount_condition(bank_transaction)
    abs_amount = bank_transaction.amount.abs
    if bank_transaction.deposit?
      ['debit_amount = ?', abs_amount]
    else
      ['credit_amount = ?', abs_amount]
    end
  end

  def matched_je_ids(bank_account_id)
    BankTransaction
      .where(bank_account_id: bank_account_id)
      .where.not(matched_journal_entry_id: nil)
      .select(:matched_journal_entry_id)
  end

  def calculate_match_score(bank_transaction, je_line)
    score = 0.0

    txn_amount = bank_transaction.amount
    compared = bank_transaction.deposit? ? je_line.debit_amount : je_line.credit_amount

    # Exact amounts only. A near-miss (up to 99 cents) used to score as a
    # suggestion, and accepting it marked the bank line matched to an entry
    # for a different amount, so the reconciliation could never tie.
    return 0.0 unless compared == txn_amount.abs

    score += 0.5

    day_diff = (bank_transaction.transaction_date - je_line.journal_entry.entry_date).to_i.abs
    score += case day_diff
             when 0 then 0.3
             when 1..3 then 0.2
             when 4..7 then 0.1
             else 0.0
             end

    if bank_transaction.description.present? && je_line.memo.present?
      txn_words = bank_transaction.description.downcase.split(/\s+/).to_set
      memo_words = je_line.memo.downcase.split(/\s+/).to_set
      overlap = (txn_words & memo_words).size
      total = [txn_words.size, memo_words.size].max
      similarity = total > 0 ? overlap.to_f / total : 0
      score += similarity * 0.2
    end

    score
  end
end

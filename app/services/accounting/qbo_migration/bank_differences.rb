# frozen_string_literal: true

module Accounting
  module QboMigration
    # Why a bank or card does not tie at the cutover, found by comparing the
    # bank's own lines (from its feed, read straight from Stripe) with what
    # QuickBooks has on the same account around the cutover. Easy Homesource's
    # company card was 485.33 off on 2026-12-08 and the only way to find it was
    # to read both by hand. Two kinds of difference:
    #
    #   uncleared  QuickBooks has it on or before the cutover, the bank posted
    #              it after (or has not yet). A normal uncleared item: it can
    #              be added to the tie-out in one click.
    #   missing    The bank posted it on or before the cutover and QuickBooks
    #              does not have it, or has it dated after the cutover.
    #              QuickBooks' own books are short, so it is never added as an
    #              uncleared item (that would carry a phantom into the next
    #              reconciliation). The dealer enters it in QuickBooks dated on
    #              or before the cutover and reads QuickBooks again.
    #
    # A bank line matches a QuickBooks transaction of the same amount within
    # MATCH_DAYS, on the same account first, then any bank or card account (a
    # card payment is often listed under the checking account it came from).
    # Suggestions to check, never applied on their own.
    class BankDifferences
      LOOK_BACK = 45.days
      MATCH_DAYS = 5

      def initialize(wizard, stripe: nil, today: nil)
        @wizard = wizard
        @company = wizard.company
        @stripe = stripe
        @today = today
      end

      def cutover = @wizard.cutover_date
      def from = cutover - LOOK_BACK
      def today = @today || Time.current.in_time_zone(zone).to_date

      def zone
        ActiveSupport::TimeZone[@company.time_zone] || Time.zone
      end

      def json
        { cutover_date: cutover.iso8601, banks: @wizard.matched_banks.map { |b| bank_json(b) } }
      end

      def bank_json(bank)
        out = { qbo_account_id: bank['qbo_account_id'], name: bank['name'], kind: bank['kind'] }
        feeds = feeds_for(bank)
        return out.merge(status: 'no_feed', uncleared: [], missing: []) if feeds.empty?

        lines = bank_lines(feeds)
        return out.merge(status: 'unavailable', reason: @reason, uncleared: [], missing: []) if lines.nil?

        qbo = qbo_rows(bank)
        return out.merge(status: 'unavailable', reason: @reason, uncleared: [], missing: []) if qbo.nil?

        compare(bank, lines, qbo).merge(out).merge(status: 'ready')
      end

      # The uncleared item to add for one bank line found by #json, or nil.
      def uncleared_items(bank, line_ids)
        found = bank_json(bank)
        wanted = Array(line_ids).map(&:to_s).to_set
        found[:uncleared].select { |u| wanted.include?(u[:bank_line_id]) }.map do |u|
          { 'id' => "b-#{u[:bank_line_id]}", 'date' => u[:date], 'kind' => u[:kind], 'payee' => u[:payee],
            'reference' => u[:reference], 'amount' => Wizard.d(u[:amount]).abs.round(2).to_s('F'),
            'from_quickbooks' => true, 'qbo_txn_id' => u[:qbo_txn_id], 'bank_line_id' => u[:bank_line_id] }
        end
      end

      private

      def stripe
        @stripe ||= StripeBankFeedService.new(@company)
      end

      # The bank's feed and the feeds of any card that is part of it.
      def feeds_for(bank)
        ids = ([bank] + @wizard.parts_of(bank['qbo_account_id'])).filter_map { |b| b.dig('match', 'bank_account_id') }
        @company.bank_accounts.where(id: ids).select { |ba| ba.stripe_fc_account_id.present? && ba.stripe_fc_status == 'active' }
      end

      def bank_lines(feeds)
        feeds.flat_map do |ba|
          stripe.transactions_between(ba, from, today, zone: zone).map { |l| l.merge(feed: ba.bank_name.presence || ba.try(:name)) }
        end
      rescue StandardError => e
        Rails.logger.warn("[QboMigration] bank lines unavailable: #{e.message}")
        @reason = 'The bank feed did not answer. Try again in a minute'
        nil
      end

      # QuickBooks transactions around the cutover, own account first.
      def qbo_rows(bank)
        @qbo_report ||= @wizard.adapter.fetch_bank_transactions(from, today)
        names = ([bank] + @wizard.parts_of(bank['qbo_account_id'])).flat_map do |b|
          row = @wizard.account_rows.find { |r| r['qbo_account_id'] == b['qbo_account_id'] } || {}
          [row['qbo_name'], b['name']].compact.map { |n| n.to_s.downcase }
        end.to_set
        own = ->(account) { names.include?(account.to_s.downcase) || names.any? { |n| n.split(':').last == account.to_s.downcase.split(':').last } }
        @qbo_report.flat_map do |account, txns|
          Array(txns).map do |t|
            { id: t[:external_id].to_s.presence, date: Date.iso8601(t[:date].to_s), amount: Wizard.d(t[:amount]).abs.round(2),
              payee: t[:payee], reference: t[:reference], kind: t[:kind], own: own.call(account) }
          end
        end
      rescue StandardError => e
        Rails.logger.warn("[QboMigration] QuickBooks transactions unavailable: #{e.message}")
        @reason = 'QuickBooks did not return its transactions. Try again in a minute'
        nil
      end

      def compare(bank, lines, qbo)
        state = @wizard.config.dig('uncleared', bank['qbo_account_id']) || {}
        listed = Array(state['items'])
        listed_txns = listed.filter_map { |i| i['qbo_txn_id'].presence&.to_s }.to_set
        listed_lines = listed.filter_map { |i| i['bank_line_id'].presence&.to_s }.to_set
        claimed = Set.new
        uncleared = []
        missing = []

        lines.sort_by { |l| [l[:transacted_on], l[:id]] }.each do |line|
          amount = line[:amount].abs.round(2)
          next if amount.zero?

          match = best_match(qbo, claimed, amount, line[:transacted_on])
          claimed << match.object_id if match
          posted_after = line[:posted_on].nil? || line[:posted_on] > cutover

          if posted_after
            # Only something QuickBooks has on or before the cutover is uncleared.
            next unless match && match[:date] <= cutover
            next if listed_lines.include?(line[:id].to_s) || (match[:id] && listed_txns.include?(match[:id]))

            uncleared << {
              bank_line_id: line[:id].to_s, date: match[:date].iso8601, posted_on: line[:posted_on]&.iso8601,
              kind: line[:amount].negative? ? 'check' : 'deposit', payee: match[:payee].presence || line[:description],
              reference: match[:reference], amount: Wizard.money(amount), qbo_txn_id: match[:id],
              description: line[:description], feed: line[:feed], pending: line[:posted_on].nil?
            }
          elsif line[:posted_on] >= from
            next if match && match[:date] <= cutover

            missing << {
              bank_line_id: line[:id].to_s, date: line[:transacted_on].iso8601, posted_on: line[:posted_on].iso8601,
              description: line[:description], amount: Wizard.money(line[:amount]), feed: line[:feed],
              quickbooks_date: match && match[:date].iso8601
            }
          end
        end

        before = @wizard.uncleared_difference(bank)
        add_effect = uncleared.sum(BigDecimal('0')) { |u| item_effect(bank, u) }
        missing_effect = missing.sum(BigDecimal('0')) { |m| missing_effect(bank, Wizard.d(m[:amount])) }
        {
          difference: before && Wizard.money(before),
          uncleared: uncleared, missing: missing,
          difference_after_adding: before && Wizard.money(before + add_effect),
          difference_after_both: before && Wizard.money(before + add_effect + missing_effect),
          bank_lines_read: lines.size, from: from.iso8601
        }
      end

      def best_match(qbo, claimed, amount, date)
        pool = qbo.reject { |t| claimed.include?(t.object_id) }
                  .select { |t| t[:amount] == amount && (t[:date] - date).abs <= MATCH_DAYS }
        pool.min_by { |t| [t[:own] ? 0 : 1, (t[:date] - date).abs] }
      end

      # How adding one uncleared item moves the difference (Wizard#uncleared_difference).
      def item_effect(bank, item)
        flow = @wizard.item_flow({ 'kind' => item[:kind], 'amount' => Wizard.d(item[:amount]).abs.to_s('F') })
        bank['kind'] == 'credit_card' ? flow : -flow
      end

      # How entering a missing bank line in QuickBooks would move it: a
      # card's charge (negative) raises what the books say is owed, a bank's
      # deposit (positive) raises what they say is in the bank.
      def missing_effect(bank, signed)
        bank['kind'] == 'credit_card' ? -signed : signed
      end
    end
  end
end

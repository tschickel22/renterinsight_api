# frozen_string_literal: true

module Accounting
  module QboMigration
    # Brings a posted switch's year of QuickBooks transactions into the books
    # (E123). The switch posts one line per account at the cutover, so New Home
    # Sales arrives as a single figure and QuickBooks could not be closed
    # without losing the detail behind it. This replaces that lump with:
    #
    #   1. an opening entry the day before the fiscal year starts, balance
    #      sheet only (last year's income and expenses folded into Retained
    #      Earnings, as QuickBooks closes them), and
    #   2. one entry per QuickBooks transaction from the start of the year to
    #      the cutover, on its own date, read from QuickBooks' Journal report.
    #
    # The switch's cutover entry is then voided on its own date and the opening
    # bank reconciliations are rebuilt on the new lines. Nothing posts unless
    # opening plus history equals the cutover entry, account by account, to the
    # cent, so December and everything after it is untouched. Undo puts it all
    # back. Asked by Tom after Easy Homesource went live (2026-12-08).
    class History
      PL_TYPES = ['Income', 'Other Income', 'Expense', 'Other Expense', 'Cost of Goods Sold'].freeze
      # Archived in full so QuickBooks can be closed: every transaction type a
      # dealer is likely to have, with lines, items and descriptions.
      ARCHIVE_ENTITIES = %w[Invoice SalesReceipt Payment Deposit Purchase Bill BillPayment VendorCredit CreditMemo
                            RefundReceipt JournalEntry Transfer].freeze

      attr_reader :wizard

      def initialize(wizard, adapter: nil)
        @wizard = wizard
        @import = wizard.import
        @company = wizard.company
        @adapter = adapter
      end

      def adapter
        @adapter ||= @wizard.adapter
      end

      def state
        @import.import_config['history'] || {}
      end

      def posted?
        state['status'] == 'posted'
      end

      def start_date
        @start_date ||= adapter.fiscal_year_start(@wizard.cutover_date)
      end

      def opening_date
        start_date - 1
      end

      # ── What the screen shows ─────────────────────────────────

      def json
        s = state
        {
          status: s['status'] || 'not_started',
          running: s['running'],
          checked_at: s['checked_at'],
          archive_error: s['archive_error'],
          start_date: s.dig('check', 'start_date'),
          opening_date: s.dig('check', 'opening_date'),
          cutover_date: @wizard.cutover_date.iso8601,
          check: s['check'],
          posted: s['posted'],
          archive: s['archive'],
          error: s['error'],
          extra_map: s['extra_map'] || {},
          undo_refusal: posted? ? undo_refusal : nil
        }
      end

      # Answers for accounts the switch never mapped (no balance at the cutover
      # but used during the year): { qbo_account_id => chart_of_account_id }.
      def update_map!(map)
        clean = map.to_h.transform_keys(&:to_s).transform_values { |v| v.presence && v.to_i }.compact
        clean.each_value { |id| @company.chart_of_accounts.find(id) }
        save_state('extra_map' => (state['extra_map'] || {}).merge(clean))
      end

      # Reads QuickBooks and works out everything a post would do, without
      # writing anything. Stored on the switch for the screen.
      def check!
        result = plan[:check]
        save_state('check' => result, 'checked_at' => Time.current.iso8601, 'error' => nil)
        result
      end

      # ── Posting ───────────────────────────────────────────────

      def post!(user)
        raise Error, 'The year is already in the books' if posted?

        p = plan
        unless p[:check]['can_post']
          save_state('check' => p[:check], 'checked_at' => Time.current.iso8601)
          raise Error, 'The check found problems; nothing was posted'
        end

        old_recs = {}
        result = nil
        ActiveRecord::Base.transaction do
          opening = create_entry!(p[:opening], user)
          entries = p[:drafts].map { |d| [d, create_entry!(d, user)] }

          cutover_entry.void!(user, entry_date: cutover_entry.entry_date)

          new_lines = (opening.journal_entry_lines.to_a.map { |l| [l, opening_line_meta(p[:opening], l)] } +
                       entries.flat_map { |(d, e)| e.journal_entry_lines.to_a.map { |l| [l, draft_line_meta(d, l)] } })
          p[:reconciliations].each do |rec_plan|
            rec = @company.bank_reconciliations.find(rec_plan[:rec_id])
            old_recs[rec.id.to_s] = rec.bank_reconciliation_items.map { |i| [i.journal_entry_line_id, i.amount.to_s, i.cleared] }
            rebuild_reconciliation!(rec, rec_plan, new_lines, user)
          end

          result = {
            'opening_entry_id' => opening.id,
            'entry_ids' => entries.map { |(_d, e)| e.id },
            'voided_entry_id' => cutover_entry.id,
            'old_reconciliation_items' => old_recs,
            'transactions' => entries.size,
            'by_type' => p[:check]['by_type'],
            'posted_at' => Time.current.iso8601,
            'posted_by_id' => user.id
          }
          save_state('status' => 'posted', 'posted' => result, 'error' => nil)
        end
        result
      end

      # Keeps QuickBooks' full record of every transaction of the year in the
      # private bucket. Run after posting; a failure here leaves the books as
      # posted and says so on the screen.
      def archive!
        client = adapter.instance_variable_get(:@client)
        out = {}
        ARCHIVE_ENTITIES.each do |entity|
          records = []
          position = 1
          loop do
            page = client.query("SELECT * FROM #{entity} WHERE TxnDate >= '#{start_date.iso8601}' AND TxnDate <= " \
                                "'#{@wizard.cutover_date.iso8601}' STARTPOSITION #{position} MAXRESULTS 1000")
            batch = Array(page.dig('QueryResponse', entity))
            records.concat(batch)
            break if batch.size < 1000

            position += 1000
          end
          next if records.empty?

          key = "quickbooks/#{@company.id}/history/#{@import.id}/#{entity}.json"
          out[entity] = { 'ref' => PrivateFiles.put(records.to_json, key: key, content_type: 'application/json'),
                          'count' => records.size }
        end
        save_state('archive' => out, 'archived_at' => Time.current.iso8601)
        out
      end

      # ── Undo ──────────────────────────────────────────────────

      def undo_refusal
        return 'The year has not been brought over' unless posted?

        ids = history_entry_ids
        line_ids = JournalEntryLine.where(journal_entry_id: ids).select(:id)
        rec_ids = Array(state.dig('posted', 'old_reconciliation_items')&.keys).map(&:to_i)
        if BankReconciliationItem.where(journal_entry_line_id: line_ids).where.not(bank_reconciliation_id: rec_ids).exists?
          return 'A later bank reconciliation uses these transactions. Undo that reconciliation first.'
        end
        if @company.bank_transactions.where(matched_journal_entry_id: ids).exists?
          return 'A bank feed line is matched to one of these transactions. Unmatch it first.'
        end

        shut = @company.fiscal_periods.where(status: %w[closed locked]).where('end_date >= ?', opening_date)
                       .where('start_date <= ?', @wizard.cutover_date).order(:start_date).first
        shut && "The books are closed for FY#{shut.fiscal_year} period #{shut.period_number}. Reopen it to undo."
      end

      def undo!(user)
        reason = undo_refusal
        raise Error, reason if reason

        ActiveRecord::Base.transaction do
          state.dig('posted', 'old_reconciliation_items').to_h.each do |rec_id, items|
            rec = @company.bank_reconciliations.find_by(id: rec_id) or next
            rec.bank_reconciliation_items.delete_all
            rec.update!(status: 'in_progress', completed_at: nil, completed_by: nil)
            items.each do |(line_id, amount, cleared)|
              rec.bank_reconciliation_items.create!(journal_entry_line_id: line_id, amount: BigDecimal(amount), cleared: cleared)
            end
            rec.complete!(user)
          end

          JournalEntry.where(company_id: @company.id, id: history_entry_ids).find_each do |je|
            je.update_columns(locked: false)
            je.destroy!
          end

          old = @company.journal_entries.find_by(id: state.dig('posted', 'voided_entry_id'))
          if old&.is_void?
            reversal = old.reversed_by
            old.update!(is_void: false, voided_at: nil, voided_by: nil, reversed_by: nil)
            reversal&.destroy!
          end

          save_state('status' => 'undone', 'undone_at' => Time.current.iso8601, 'undone_by_id' => user.id,
                     'posted' => nil)
        end
        true
      end

      def save_state(changes)
        @import.reload
        cfg = @import.import_config.deep_dup
        cfg['history'] = (cfg['history'] || {}).merge(changes.deep_stringify_keys).compact
        @import.update!(import_config: cfg)
        # The wizard holds its own copy and writes it back on save (a switch
        # rollback does); keep it in step or that save puts the old state back.
        @wizard.config['history'] = cfg['history'].deep_dup
      end

      # ── The plan: everything worked out, nothing written ──────

      def plan
        @plan ||= build_plan
      end

      private

      def history_entry_ids
        [state.dig('posted', 'opening_entry_id'), *Array(state.dig('posted', 'entry_ids'))].compact
      end

      def cutover_entry
        @cutover_entry ||= @company.journal_entries.find(@wizard.config.dig('posted', 'journal_entry_id'))
      end

      def rows_by_qbo
        @rows_by_qbo ||= @wizard.account_rows.index_by { |r| r['qbo_account_id'].to_s }
      end

      # QuickBooks account id => DealerTide account id, the way the switch
      # posted them, plus answers given here for accounts it never mapped.
      def account_ids
        @account_ids ||= begin
          ids = {}
          @wizard.account_rows.each do |r|
            choice = r['choice'] or next
            case choice['action']
            when 'map'
              ids[r['qbo_account_id'].to_s] = choice['chart_of_account_id']
            when 'create'
              acct = @company.chart_of_accounts.find_by(qbo_account_id: r['qbo_account_id'].to_s) ||
                     @company.chart_of_accounts.find_by(account_number: choice.dig('new_account', 'number'))
              ids[r['qbo_account_id'].to_s] = acct&.id
            end
          end
          @wizard.account_rows.each do |r|
            next unless r.dig('choice', 'action') == 'follow'

            ids[r['qbo_account_id'].to_s] = ids[r.dig('choice', 'qbo_account_id').to_s]
          end
          ids.merge!((state['extra_map'] || {}).transform_keys(&:to_s))
          ids.compact.transform_values(&:to_i)
        end
      end

      def pl?(qbo_id)
        PL_TYPES.include?(rows_by_qbo.dig(qbo_id.to_s, 'qbo_type'))
      end

      def retained_earnings_qbo_id
        row = @wizard.account_rows.find { |r| r['qbo_sub_type'].to_s == 'RetainedEarnings' } ||
              @wizard.account_rows.find { |r| r['qbo_name'].to_s.casecmp('Retained Earnings').zero? }
        row && row['qbo_account_id'].to_s
      end

      def obe_account_id
        row = @wizard.account_rows.find { |r| r['qbo_sub_type'].to_s == 'OpeningBalanceEquity' }
        (row && account_ids[row['qbo_account_id'].to_s]) ||
          @company.chart_of_accounts.where('name ILIKE ?', 'Opening Balance Equity%').order(:id).pick(:id)
      end

      def money(value)
        BigDecimal(value.to_s.presence || '0').round(2)
      end

      def build_plan
        cutover = @wizard.cutover_date
        problems = []
        unmapped = Hash.new { |h, k| h[k] = { 'qbo_account_id' => k, 'name' => nil, 'lines' => 0, 'total' => BigDecimal('0') } }
        add_unmapped = lambda do |id, name, amount|
          u = unmapped[id.to_s]
          u['name'] ||= name || rows_by_qbo.dig(id.to_s, 'qbo_name')
          u['lines'] += 1
          u['total'] += amount
        end

        problems << 'The year starts after the cutover, so there is nothing to bring over' if start_date > cutover
        re_id = retained_earnings_qbo_id
        problems << 'No Retained Earnings account was found in QuickBooks' unless re_id

        # 1. Opening: the trial balance the day before the year starts, last
        #    year's income and expenses folded into Retained Earnings.
        tb = adapter.fetch_trial_balance(opening_date)
        by_qbo = Hash.new(BigDecimal('0'))
        names = {}
        tb[:rows].each do |r|
          id = pl?(r[:external_id]) && re_id ? re_id : r[:external_id].to_s
          by_qbo[id] += money(r[:balance])
          names[r[:external_id].to_s] = r[:name]
        end
        opening_lines = []
        by_qbo.each do |qbo_id, balance|
          next if balance.zero?

          coa = account_ids[qbo_id]
          unless coa
            add_unmapped.call(qbo_id, names[qbo_id], balance)
            next
          end
          opening_lines << { coa: coa, net: balance, qbo_account_id: qbo_id,
                             memo: "Opening balance from QuickBooks: #{rows_by_qbo.dig(qbo_id, 'qbo_name') || names[qbo_id]}" }
        end
        opening_total = opening_lines.sum(BigDecimal('0')) { |l| l[:net] }
        problems << "The QuickBooks trial balance on #{opening_date.iso8601} is out by #{opening_total.to_s('F')}" if opening_total.nonzero? && unmapped.empty?

        # 2. Every transaction of the year, as QuickBooks posted it.
        txns = start_date > cutover ? [] : adapter.fetch_journal(start_date, cutover)
        txns, left_out = leave_out_deleted_test_accounts(txns, unmapped.keys)
        drafts = []
        unbalanced = []
        by_type = Hash.new(0)
        txns.each do |t|
          lines = t[:lines].filter_map do |l|
            net = money(l[:debit]) - money(l[:credit])
            next if net.zero?

            coa = account_ids[l[:account_id]]
            add_unmapped.call(l[:account_id], l[:account], net) unless coa
            { coa: coa, net: net, memo: l[:memo] || t[:memo], qbo_account_id: l[:account_id] }
          end
          next if lines.empty?

          total = lines.sum(BigDecimal('0')) { |l| l[:net] }
          if total.nonzero?
            unbalanced << { 'transaction' => "#{t[:type]} #{t[:num] || t[:id]} on #{t[:date].iso8601}", 'out_by' => total.to_s('F') }
            next
          end
          by_type[t[:type]] += 1
          drafts << { date: t[:date], qbo_type: t[:type], qbo_id: t[:id], lines: lines,
                      memo: ["QuickBooks #{t[:type]}", t[:num] && "##{t[:num]}", t[:name], t[:memo]].compact.join(', ') }
        end

        # 3. The tie: opening plus history must equal the cutover entry.
        built = Hash.new(BigDecimal('0'))
        (opening_lines + drafts.flat_map { |d| d[:lines] }).each { |l| built[l[:coa]] += l[:net] if l[:coa] }
        expected = Hash.new(BigDecimal('0'))
        cutover_entry.journal_entry_lines.each { |l| expected[l.chart_of_account_id] += l.net_amount }
        accounts = @company.chart_of_accounts.where(id: (built.keys + expected.keys).uniq).index_by(&:id)
        differences = (built.keys | expected.keys).filter_map do |id|
          diff = built[id] - expected[id]
          next if diff.zero?

          a = accounts[id]
          { 'account' => a ? "#{a.account_number} #{a.name}" : id.to_s, 'cutover_entry' => expected[id].to_s('F'),
            'opening_plus_history' => built[id].to_s('F'), 'difference' => diff.to_s('F') }
        end

        # 4. The opening bank reconciliations, rebuilt on the new lines.
        recs = plan_reconciliations(opening_lines, drafts, problems)

        shut = @company.fiscal_periods.where(status: %w[closed locked]).where('end_date >= ?', opening_date)
                       .where('start_date <= ?', cutover).order(:start_date).first
        problems << "The books are closed for FY#{shut.fiscal_year} period #{shut.period_number}" if shut
        problems << 'The year is already in the books' if posted?

        # A QuickBooks account deleted during the year (test accounts, say)
        # whose entries cancel out is suggested onto the account Opening
        # Balance Equity went to: its entries then post as pairs on one
        # account and change no balance. Easy Homesource had three, entered
        # 3/1 and 3/9 and reversed by QuickBooks on 4/16 when deleted.
        obe = obe_account_id
        unmapped_list = unmapped.values.map do |u|
          deleted = u['name'].to_s.include?('(deleted)')
          u.merge('total' => u['total'].to_s('F'), 'deleted' => deleted,
                  'suggested_chart_of_account_id' => (obe if deleted && u['total'].zero?))
        end
        can_post = problems.empty? && unmapped_list.empty? && unbalanced.empty? && differences.empty? &&
                   recs.all? { |r| r[:difference].zero? && r[:missing].empty? }

        {
          opening: { date: opening_date, lines: opening_lines,
                     memo: "Opening balances from QuickBooks Online as of #{opening_date.iso8601}, before this year's transactions" },
          drafts: drafts,
          reconciliations: recs,
          check: {
            'start_date' => start_date.iso8601, 'opening_date' => opening_date.iso8601, 'cutover_date' => cutover.iso8601,
            'transactions' => drafts.size, 'by_type' => by_type, 'lines' => drafts.sum { |d| d[:lines].size },
            'opening_accounts' => opening_lines.size, 'unmapped' => unmapped_list, 'unbalanced' => unbalanced,
            'left_out' => left_out,
            'differences' => differences, 'problems' => problems,
            'reconciliations' => recs.map do |r|
              { 'bank' => r[:bank], 'statement_balance' => r[:statement].to_s('F'), 'cleared' => r[:cleared].to_s('F'),
                'difference' => r[:difference].to_s('F'), 'uncleared' => r[:uncleared_count], 'missing' => r[:missing] }
            end,
            'can_post' => can_post
          }.deep_stringify_keys
        }
      end

      # A QuickBooks account deleted during the year, with nothing on it at the
      # start, that is not mapped and whose lines for the year add to 0 (test
      # accounts entered and then reversed when deleted): its transactions are
      # left out, so it never appears here. Only when those transactions add
      # to 0 on every account they touch, so no balance moves; otherwise they
      # stay and the account is asked about. Easy Homesource (2026-12-08):
      # (test) Kubota Loan and (test) Semitruck #1 and #2, entered against
      # Opening Balance Equity 3/1 and 3/9 and reversed by QuickBooks 4/16.
      # Tom: "aren't we not bringing these test accounts over".
      def leave_out_deleted_test_accounts(txns, unmapped_at_opening)
        net_of = ->(l) { money(l[:debit]) - money(l[:credit]) }
        totals = Hash.new(BigDecimal('0'))
        names = {}
        txns.each do |t|
          t[:lines].each do |l|
            id = l[:account_id].to_s
            next if account_ids[l[:account_id]] || !l[:account].to_s.include?('(deleted)') || unmapped_at_opening.include?(id)

            totals[id] += net_of.(l)
            names[id] ||= l[:account]
          end
        end
        dropped_ids = totals.select { |_, v| v.zero? }.keys
        return [txns, []] if dropped_ids.empty?

        dropped = txns.select { |t| t[:lines].any? { |l| dropped_ids.include?(l[:account_id].to_s) } }
        effect = Hash.new(BigDecimal('0'))
        dropped.each { |t| t[:lines].each { |l| effect[l[:account_id].to_s] += net_of.(l) } }
        return [txns, []] unless effect.values.all?(&:zero?)

        left_out = dropped_ids.map do |id|
          { 'qbo_account_id' => id, 'name' => names[id],
            'transactions' => dropped.count { |t| t[:lines].any? { |l| l[:account_id].to_s == id } } }
        end
        [txns - dropped, left_out]
      end

      # Each opening reconciliation keeps its statement balance. Every new line
      # on its bank's ledger account through the cutover is cleared except the
      # uncleared items, found by their QuickBooks transaction (or, dated
      # before the year, split out of the opening line as the switch did).
      def plan_reconciliations(opening_lines, drafts, problems)
        @company.bank_reconciliations.where(accounting_import_id: @import.id).includes(:bank_account).map do |rec|
          gl = rec.bank_account.chart_of_account_id
          bank = @wizard.matched_banks.find { |b| b.dig('match', 'bank_account_id').to_i == rec.bank_account_id }
          items = bank ? Array(@wizard.config.dig('uncleared', bank['qbo_account_id'], 'items')) : []
          missing = []
          uncleared_txns = {}
          split = []
          items.each do |item|
            flow = @wizard.item_flow(item)
            next if flow.zero?

            date = (Date.parse(item['date'].to_s) rescue nil)
            if date && date < start_date
              split << { item_id: item['id'], net: flow, memo: ['Uncleared', item['reference'], item['payee'], item['date']].compact.join(' ') }
            elsif item['qbo_txn_id'].present? &&
                  (d = drafts.find { |x| x[:qbo_id].to_s == item['qbo_txn_id'].to_s && x[:lines].select { |l| l[:coa] == gl }.sum(BigDecimal('0')) { |l| l[:net] } == flow })
              uncleared_txns[d[:qbo_id].to_s] = item['id']
            else
              missing << [item['payee'], item['reference'], item['date'], flow.to_s('F')].compact.join(' ')
            end
          end
          if split.any?
            line = opening_lines.find { |l| l[:coa] == gl }
            if line
              split.each do |s|
                line[:net] -= s[:net]
                opening_lines << { coa: gl, net: s[:net], memo: s[:memo], uncleared_item_id: s[:item_id], qbo_account_id: line[:qbo_account_id] }
              end
            else
              missing.concat(split.map { |s| s[:memo] })
            end
          end

          all = opening_lines.select { |l| l[:coa] == gl } + drafts.flat_map { |d| d[:lines].select { |l| l[:coa] == gl } }
          uncleared_total = opening_lines.select { |l| l[:coa] == gl && l[:uncleared_item_id] }.sum(BigDecimal('0')) { |l| l[:net] } +
                            drafts.select { |d| uncleared_txns.key?(d[:qbo_id].to_s) }
                                  .sum(BigDecimal('0')) { |d| d[:lines].select { |l| l[:coa] == gl }.sum(BigDecimal('0')) { |l| l[:net] } }
          cleared = all.sum(BigDecimal('0')) { |l| l[:net] } - uncleared_total
          name = rec.bank_account.institution_name.presence || rec.bank_account.bank_name
          problems << "#{name}: more than one opening reconciliation uses its ledger account" if
            @company.bank_reconciliations.where(accounting_import_id: @import.id).joins(:bank_account)
                    .where(bank_accounts: { chart_of_account_id: gl }).count > 1
          { rec_id: rec.id, gl: gl, bank: name, statement: rec.statement_ending_balance, cleared: cleared,
            difference: rec.statement_ending_balance - cleared, uncleared_txns: uncleared_txns,
            uncleared_count: uncleared_txns.size + split.size, missing: missing }
        end
      end

      # QuickBooks Journal report types that are an expense or income: they
      # land among Record Expense / Income instead of only Journal Entries.
      RECORDED_TYPES = ['Expense', 'Check', 'Credit Card Expense', 'Cash Expense', 'Deposit',
                        'Credit Card Credit', 'Sales Receipt', 'Refund'].freeze

      def create_entry!(draft, user)
        # QuickBooks' expenses and income show with recorded expenses and
        # income (Tom, 2026-12-08), marked imported so they cannot be edited.
        source = RECORDED_TYPES.include?(draft[:qbo_type].to_s) ? 'quick_entry' : 'auto'
        entry = @company.journal_entries.build(entry_date: draft[:date], memo: draft[:memo].to_s.truncate(1000),
                                               source_type: source, source_entity: @import, posted_by: user)
        draft[:lines].each_with_index do |l, idx|
          next if l[:net].zero?

          entry.journal_entry_lines.build(chart_of_account_id: l[:coa], position: idx,
                                          debit_amount: l[:net].positive? ? l[:net] : 0,
                                          credit_amount: l[:net].negative? ? -l[:net] : 0,
                                          memo: l[:memo].to_s.truncate(500).presence)
        end
        entry.save!
        entry
      end

      def opening_line_meta(opening, line)
        l = opening[:lines][line.position]
        { uncleared: l && l[:uncleared_item_id].present? }
      end

      def draft_line_meta(draft, _line)
        { qbo_id: draft[:qbo_id].to_s }
      end

      def rebuild_reconciliation!(rec, rec_plan, new_lines, user)
        rec.bank_reconciliation_items.delete_all
        rec.update!(status: 'in_progress', completed_at: nil, completed_by: nil)
        new_lines.each do |(line, meta)|
          next unless line.chart_of_account_id == rec_plan[:gl]

          uncleared = meta[:uncleared] || (meta[:qbo_id] && rec_plan[:uncleared_txns].key?(meta[:qbo_id]))
          rec.bank_reconciliation_items.create!(journal_entry_line: line, amount: line.net_amount, cleared: !uncleared)
        end
        raise Error, "#{rec_plan[:bank]} does not tie at the cutover with the year's transactions" unless rec.complete!(user)
      end
    end
  end
end

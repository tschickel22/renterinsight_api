# frozen_string_literal: true

module Accounting
  module QboMigration
    # Going live: the bills already in DealerTide and dated on or before the
    # cutover, the bill side of TrialInvoices. QuickBooks owns that period, so
    # going live voids their entries (Wizard#settlement) and brings QuickBooks'
    # own open bills over. Left alone, a bill entered in both came over twice
    # and one entered only here dropped out of the books (the trial help told
    # dealers to delete the duplicate by hand). So the dealer answers for each:
    #
    #   same    it is QuickBooks bill X. X is not brought over again: this bill
    #           takes its QuickBooks id and, when it owes more than X did at the
    #           cutover, an off-books payment for the difference.
    #   paid    it was paid in QuickBooks. An off-books payment closes it.
    #   keep    it is not in QuickBooks. Its entry and its payments' stay in
    #           DealerTide's books instead of being voided.
    #   cancel  not a real bill. It is voided.
    #
    # Answers live in import_config['prior_bills'] as
    # { bill_id => { 'answer', 'qbo_external_id' } }. Bills have no vendor
    # credit document, so the off-books amount is a bill payment with no
    # journal entry and no bank, method other, its memo saying why; a rollback
    # removes it. Asked on every go-live switch with such bills, like invoices.
    class PriorBills
      ANSWERS = %w[same paid keep cancel].freeze
      OFF_BOOKS_MEMO = 'QuickBooks switch'

      def initialize(wizard)
        @wizard = wizard
        @company = wizard.company
      end

      def d(value) = Wizard.d(value)
      def cutover = @wizard.cutover_date

      def applies?
        return false if @wizard.trial?

        candidates.any?
      end

      def from_trial?
        @wizard.config['trial_started_at'].present?
      end

      def since
        from_trial? ? Time.zone.parse(@wizard.config['trial_started_at']) : nil
      end

      def bills
        applies? ? candidates : []
      end

      def candidates
        @candidates ||= begin
          scope = @company.bills.where(is_deleted: [false, nil]).where.not(status: 'void')
                          .where(accounting_import_id: nil).where('bills.bill_date <= ?', cutover)
          scope = scope.where('bills.created_at >= ?', since) if since
          scope.includes(:vendor).order(:bill_date, :id).to_a
        end
      end

      def described
        from_trial? ? 'made during the trial' : "already in #{Brand.current(company: @company).name}"
      end

      def answers
        @wizard.config['prior_bills'] || {}
      end

      def answer_for(bill)
        answers[bill.id.to_s]
      end

      def open_qbo_bills
        @open_qbo_bills ||= Array(@wizard.config['open_bills'])
      end

      def qbo_by_id
        @qbo_by_id ||= open_qbo_bills.index_by { |q| q['external_id'].to_s }
      end

      # What it still owed at the end of the cutover day: its total less
      # payments dated on or before then that were not voided.
      def due_at_cutover(bill)
        paid = bill.bill_payments.where(voided: [false, nil]).where('payment_date <= ?', cutover).sum(:amount)
        (bill.total_amount.to_d - paid.to_d).round(2)
      end

      # vendor id => QuickBooks vendor id, from the vendor's own id or the
      # vendor step's match.
      def vendor_ids
        @vendor_ids ||= begin
          map = {}
          @wizard.list_rows('vendors').each do |r|
            map[r.dig(:match, :id)] = r[:external_id] if r[:status] == 'link' && r.dig(:match, :type) == 'vendor'
          end
          ids = candidates.map(&:vendor_id).compact.uniq
          Vendor.where(id: ids).where.not(quickbooks_id: [nil, '']).pluck(:id, :quickbooks_id).each { |id, qid| map[id] = qid.to_s }
          map
        end
      end

      def claimed
        answers.select { |_id, a| a['answer'] == 'same' && a['qbo_external_id'].present? }
               .transform_values { |a| a['qbo_external_id'].to_s }
      end

      # Same vendor and same reference number, or same vendor and the same
      # amount owing at the cutover.
      def suggestions
        @suggestions ||= begin
          taken = claimed.values.to_set
          out = {}
          bills.each do |bill|
            next if answer_for(bill)

            vendor = vendor_ids[bill.vendor_id]
            next unless vendor

            due = due_at_cutover(bill)
            pool = open_qbo_bills.reject { |q| taken.include?(q['external_id'].to_s) }
                                 .select { |q| q['vendor_external_id'].to_s == vendor.to_s }
            refs = [bill.reference_number, bill.bill_number].compact_blank.map(&:to_s)
            by_ref = pool.find { |q| q['doc_number'].present? && refs.include?(q['doc_number'].to_s) }
            by_amount = pool.select { |q| d(q['balance']).round(2) == due }
            pick, reason =
              if by_ref then [by_ref, 'Same vendor and bill number']
              elsif by_amount.size == 1 then [by_amount.first, 'Same vendor and amount owing']
              end
            next unless pick

            taken << pick['external_id'].to_s
            out[bill.id.to_s] = { 'answer' => 'same', 'qbo_external_id' => pick['external_id'].to_s, 'reason' => reason }
          end
          out
        end
      end

      # What QuickBooks' bill owes at the cutover after vendor credits, oldest
      # first, the way Poster#save_bills! applies them.
      def qbo_carry
        @qbo_carry ||= begin
          sorted = open_qbo_bills.sort_by { |b| [b['date'].to_s, b['external_id'].to_s] }
          carry = sorted.to_h { |b| [b['external_id'].to_s, d(b['balance']).round(2)] }
          Array(@wizard.config['vendor_credits']).each do |vc|
            left = d(vc['balance']).round(2)
            sorted.select { |b| b['vendor_external_id'] == vc['vendor_external_id'] }.each do |b|
              break if left.zero?

              id = b['external_id'].to_s
              take = [left, carry[id]].min
              carry[id] -= take
              left -= take
            end
          end
          carry
        end
      end

      def problems(bill, ans)
        return [] unless ans

        out = []
        if %w[same paid].include?(ans['answer']) && bill.status == 'draft'
          out << 'Approve it first, so its entry is settled with the rest'
        end
        if ans['answer'] == 'same'
          q = qbo_by_id[ans['qbo_external_id'].to_s]
          if q.nil?
            out << 'That QuickBooks bill is not open at the cutover any more. Pick another answer'
          elsif claimed.count { |_id, qid| qid == ans['qbo_external_id'].to_s } > 1
            out << "QuickBooks bill #{q['doc_number'] || q['external_id']} is picked for more than one bill"
          end
        end
        out
      end

      def difference(bill, ans)
        return nil unless ans && ans['answer'] == 'same'
        return nil unless (carry = qbo_carry[ans['qbo_external_id'].to_s])

        due_at_cutover(bill) - carry
      end

      def label(bill)
        bill.reference_number.presence || bill.bill_number.presence || "##{bill.id}"
      end

      def rows
        bills.map do |bill|
          ans = answer_for(bill)
          diff = difference(bill, ans)
          {
            bill_id: bill.id, bill_number: bill.bill_number, reference_number: bill.reference_number,
            bill_date: bill.bill_date&.iso8601, vendor: bill.vendor&.name || bill.vendor_name, vendor_id: bill.vendor_id,
            status: bill.status, total: Wizard.money(bill.total_amount), balance_due: Wizard.money(bill.balance_due),
            due_at_cutover: Wizard.money(due_at_cutover(bill)),
            answer: ans&.dig('answer'), qbo_external_id: ans&.dig('qbo_external_id'),
            suggestion: suggestions[bill.id.to_s],
            # Positive: this bill owed more than QuickBooks' at the cutover; an
            # off-books payment takes it down. Negative: it owed less.
            difference: diff && Wizard.money(diff),
            problems: problems(bill, ans)
          }
        end
      end

      def json
        list = rows
        used = claimed
        {
          applies: applies?, from_trial: from_trial?, cutover_date: cutover&.iso8601,
          bills: list,
          quickbooks_bills: open_qbo_bills.map do |q|
            id = q['external_id'].to_s
            { external_id: id, doc_number: q['doc_number'], date: q['date'], vendor: q['vendor_name'],
              vendor_external_id: q['vendor_external_id'], total: Wizard.money(q['total']),
              balance: Wizard.money(q['balance']), carry: Wizard.money(qbo_carry[id]),
              used_by_bill_id: used.key(id)&.to_i }
          end,
          counts: { total: list.size, answered: list.count { |r| r[:answer] },
                    suggested: list.count { |r| r[:answer].nil? && r[:suggestion] },
                    problems: list.sum { |r| r[:problems].size } },
          posted: !@wizard.draft?
        }
      end

      def step
        return nil unless applies?

        list = bills
        answered = list.count { |b| answer_for(b) }
        bad = list.sum { |b| problems(b, answer_for(b)).size }
        { done: answered == list.size && bad.zero?, total: list.size, answered: answered, problems: bad }
      end

      def blocker_messages
        return [] unless applies?

        out = []
        waiting = bills.count { |b| answer_for(b).nil? }
        if waiting.positive?
          out << "#{waiting} #{waiting == 1 ? 'bill' : 'bills'} #{described} and dated on or before the cutover " \
                 "#{waiting == 1 ? 'needs' : 'need'} an answer: in QuickBooks too, paid there, not in QuickBooks, or void"
        end
        bills.each { |b| problems(b, answer_for(b)).each { |p| out << "Bill #{label(b)}: #{p}" } }
        out
      end

      def differences
        bills.filter_map do |bill|
          diff = difference(bill, answer_for(bill))
          next unless diff&.negative?

          "Bill #{label(bill)} owed #{@wizard.fmt(-diff)} less at the cutover than its QuickBooks bill. " \
            'It keeps its own balance, so payables here are that much below QuickBooks.'
        end
      end

      # answers: [{ bill_id, answer, qbo_external_id }]; 'auto' forgets one,
      # 'accept_suggestions' without a bill_id takes every suggestion left.
      def update!(list)
        @wizard.ensure_draft!
        raise Error, 'Only going live has bills to answer' unless applies?

        saved = (@wizard.config['prior_bills'] ||= {})
        ids = bills.map { |b| b.id.to_s }.to_set
        Array(list).each do |a|
          a = a.to_h.stringify_keys
          if a['bill_id'].blank? && a['answer'].to_s == 'accept_suggestions'
            suggestions.each { |id, s| saved[id] ||= s.slice('answer', 'qbo_external_id') }
            @suggestions = nil
            next
          end

          id = a['bill_id'].to_s
          raise Error, "Bill #{id} is not one #{described} and dated on or before the cutover" unless ids.include?(id)

          answer = a['answer'].to_s
          if answer == 'auto'
            saved.delete(id)
          elsif answer == 'same'
            qid = a['qbo_external_id'].to_s
            raise Error, 'Pick the QuickBooks bill it is' if qid.blank?
            raise Error, 'That QuickBooks bill is not open at the cutover' unless qbo_by_id.key?(qid)

            other = claimed.find { |bill_id, q| q == qid && bill_id != id }
            if other
              raise Error, "That QuickBooks bill is already picked for bill #{label(bills.find { |b| b.id.to_s == other[0] })}"
            end
            saved[id] = { 'answer' => 'same', 'qbo_external_id' => qid }
          elsif ANSWERS.include?(answer)
            saved[id] = { 'answer' => answer }
          else
            raise Error, 'Pick an answer'
          end
          @suggestions = nil
        end
        @wizard.config.delete('preview_viewed_at')
        @wizard.save!
      end

      # Entries going live must leave alone: kept bills' and their payments'.
      def kept_entry_ids
        kept = bills.select { |b| answer_for(b)&.dig('answer') == 'keep' }
        return [] if kept.empty?

        (kept.filter_map(&:journal_entry_id) + kept.filter_map(&:payment_journal_entry_id) +
          BillPayment.where(bill_id: kept.map(&:id)).where.not(journal_entry_id: nil).pluck(:journal_entry_id)).uniq
      end

      # ── Posting (Poster) ─────────────────────────────────────────

      def by_qbo_id
        claimed.to_h { |bill_id, qid| [qid, bills.find { |b| b.id.to_s == bill_id }] }.compact
      end

      # This bill is QuickBooks' bill qbo (carry owing at the cutover).
      def adopt!(bill, qbo, carry, user:)
        bill.update_columns(quickbooks_id: qbo['external_id'].to_s)
        over = [due_at_cutover(bill) - carry, bill.balance_due.to_d].min.round(2)
        payment = nil
        if over.positive?
          payment = off_books_payment!(bill, over, user: user,
                                                   reason: "Matched to QuickBooks bill #{qbo['doc_number'] || qbo['external_id']}, " \
                                                           "which owed #{@wizard.fmt(carry)} at the #{cutover.iso8601} cutover")
        end
        { 'bill_id' => bill.id, 'bill_payment_id' => payment&.id }
      end

      # paid and cancel, after the switch's own bills are in.
      def settle!(user:)
        out = { 'paid' => [], 'cancelled' => [] }
        bills.each do |bill|
          case answer_for(bill)&.dig('answer')
          when 'paid'
            due = bill.reload.balance_due.to_d.round(2)
            payment = due.positive? ? off_books_payment!(bill, due, user: user, reason: "Paid in QuickBooks before the #{cutover.iso8601} cutover") : nil
            out['paid'] << { 'bill_id' => bill.id, 'bill_payment_id' => payment&.id }
          when 'cancel'
            out['cancelled'] << { 'bill_id' => bill.id, 'status_before' => bill.status, 'balance_due_before' => bill.balance_due.to_s }
            bill.update_columns(status: 'void', balance_due: 0, updated_at: Time.current)
          end
        end
        out
      end

      private

      # A payment that does not post: QuickBooks held the bill up to the
      # cutover, so the money moved there. No journal entry, no bank.
      def off_books_payment!(bill, amount, user:, reason:)
        payment = bill.bill_payments.create!(
          company_id: @company.id, amount: amount, payment_date: cutover, payment_method: 'other',
          memo: "#{OFF_BOOKS_MEMO}: #{reason}. It does not post to the books.", created_by_id: user&.id
        )
        bill.refresh_payment_status!
        payment
      end
    end
  end
end

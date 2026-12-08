# frozen_string_literal: true

module Accounting
  module QboMigration
    # Posts a migration in one transaction:
    #   1. creates the confirmed new accounts
    #   2. posts one opening entry dated the cutover date, from the trial
    #      balance through the mapping (equity plug only if it is out)
    #   3. links customers and vendors, keeping their QuickBooks ids
    #   4. saves open invoices and bills with their balance at cutover,
    #      WITHOUT posting them (the opening entry already holds AR and AP;
    #      accounting_import_id is the flag the auto-post callbacks respect)
    #   5. saves uncleared items as a completed opening reconciliation at the
    #      cutover, so the first real reconciliation starts from the statement
    #      balance with the uncleared checks and deposits waiting in it
    # Anything that fails rolls the whole thing back.
    class Poster
      def initialize(wizard, user)
        @wizard = wizard
        @import = wizard.import
        @company = wizard.company
        @user = user
        @created = { 'accounts' => [], 'contacts' => [], 'vendors' => [], 'bank_gl_links' => [], 'converted_leads' => [] }
        @results = {}
      end

      def post!
        @wizard.ensure_draft!
        blockers = @wizard.blockers
        raise BlockedError.new(blockers) if blockers.any?

        ActiveRecord::Base.transaction do
          ids = create_accounts!
          link_bank_gl_accounts!(ids)
          entry = post_opening_entry!(ids)
          contacts = link_customers!
          vendors = link_vendors!
          save_invoices!(contacts)
          save_bills!(vendors, ids)
          save_reconciliations!(entry)
          settle_trial_invoices!
          settle_prior_bills!
          settled = settle_trial_activity!
          turn_off_old_sync!

          @wizard.config['posted'] = @created.merge(
            'posted_at' => Time.current.iso8601, 'posted_by_id' => @user&.id,
            'journal_entry_id' => entry.id, 'results' => @results.deep_stringify_keys,
            'settled' => settled
          )
          # The first trial's posting starts the trial: activity from then on
          # is what going live settles.
          if @wizard.trial? && @wizard.config['trial_started_at'].blank?
            @wizard.config['trial_started_at'] = @wizard.config['posted']['posted_at']
          end
          @import.status = 'posted'
          @import.completed_at = Time.current
          @import.results = @results.deep_stringify_keys
          @import.total_imported = @results.values.sum { |v| v.is_a?(Hash) ? v[:created].to_i : 0 }
          @wizard.save!
        end
        @results
      end

      # Going live from a trial (Wizard#settlement): entries QuickBooks also
      # holds are voided on their own date, so no month after the cutover
      # moves, and feed lines up to the cutover are excluded with a reason.
      # Nothing is deleted. Returns what was done, kept in posted.settled.
      def settle_trial_activity!
        s = @wizard.settlement
        reason = "Recorded in QuickBooks: on or before the #{@wizard.cutover_date.iso8601} cutover"
        s[:entries].each { |je| je.void!(@user, entry_date: je.entry_date) }
        before = s[:bank_lines].to_h { |bt| [bt.id.to_s, bt.status] }
        s[:bank_lines].each do |bt|
          bt.exclude!(reason: reason)
        end
        @results[:settled] = { voided: s[:entries].size, excluded_bank_lines: s[:bank_lines].size }
        # bank_line_status_before lets a rollback put each line back (Rollback#restore_settlement!).
        { 'voided_entry_ids' => s[:entries].map(&:id), 'excluded_bank_line_ids' => s[:bank_lines].map(&:id),
          'bank_line_status_before' => before }
      end

      class BlockedError < Error
        attr_reader :blockers

        def initialize(blockers)
          @blockers = blockers
          super("This switch cannot post yet: #{blockers.join('; ')}")
        end
      end

      private

      def d(value) = Wizard.d(value)

      # { qbo_account_id => chart_of_account_id } for every mapped row.
      def create_accounts!
        ids = {}
        rows = @wizard.account_rows.select { |r| r['confirmed'] && r['choice'].present? }
        created = 0
        rows.each do |row|
          choice = row['choice']
          if choice['action'] == 'map'
            ids[row['qbo_account_id']] = @company.chart_of_accounts.find(choice['chart_of_account_id']).id
          elsif choice['action'] == 'create'
            na = choice['new_account']
            account = @company.chart_of_accounts.create!(
              account_number: na['number'], name: na['name'], account_type: na['account_type'],
              sub_type: na['sub_type'].presence, parent_id: na['parent_id'].presence &&
                                                             @company.chart_of_accounts.find(na['parent_id']).id,
              is_active: true, qbo_account_id: row['qbo_account_id'],
              description: "Created by the QuickBooks switch from #{row['qbo_name']}"
            )
            @created['accounts'] << account.id
            ids[row['qbo_account_id']] = account.id
            created += 1
          end
        end
        # An account that is part of another card or bank goes to that one's account.
        rows.each do |row|
          next unless row.dig('choice', 'action') == 'follow'

          ids[row['qbo_account_id']] = ids[row.dig('choice', 'qbo_account_id').to_s]
        end
        # Keep the QuickBooks id on mapped accounts that have none yet, so a
        # later sync or a second look can find them.
        rows.each do |row|
          next unless row.dig('choice', 'action') == 'map'

          acct = @company.chart_of_accounts.find(ids[row['qbo_account_id']])
          acct.update_column(:qbo_account_id, row['qbo_account_id']) if acct.qbo_account_id.blank?
        end
        @results[:accounts] = { created: created, mapped: rows.size - created }
        ids
      end

      # A matched bank account without a GL account gets the one its
      # QuickBooks account maps to, so reconciliation and the feed use it.
      def link_bank_gl_accounts!(ids)
        # One that is part of another card takes that card's account, so its
        # charges land where the one statement reconciles.
        @wizard.feed_banks.each do |bank|
          ba = @company.bank_accounts.find(bank.dig('match', 'bank_account_id'))
          next if ba.chart_of_account_id.present?

          parent = bank.dig('match', 'part_of').presence
          gl_id = parent ? ids[parent.to_s] : ids[bank['qbo_account_id']]
          next unless gl_id

          ba.update_column(:chart_of_account_id, gl_id)
          @created['bank_gl_links'] << ba.id
          mark_cash_account!(ba, gl_id)
        end
      end

      # A checking or savings account's ledger account is cash. Easy
      # Homesource's Operating Account 3700 came over with no sub type
      # (2026-12-08) while Escrow and Tax were marked bank, so the dashboard
      # and cash flow left it out of cash and commissions, floor plan payments
      # and recurring bills went to Escrow, the first account marked bank.
      def mark_cash_account!(bank_account, gl_id)
        return if bank_account.account_type == 'credit_card'

        gl = @company.chart_of_accounts.find_by(id: gl_id)
        gl.update!(sub_type: 'bank') if gl && gl.account_type == 'asset' && gl.sub_type.blank?
      end

      def post_opening_entry!(ids)
        accounts = @company.chart_of_accounts.where(id: ids.values.uniq).index_by(&:id)
        resolver = lambda do |row|
          id = ids[row['qbo_account_id']]
          acct = accounts[id]
          raise Error, "#{row['qbo_name']} has a balance but no DealerTide account" unless acct

          ["coa:#{acct.id}", "#{acct.account_number} #{acct.name}", acct.id]
        end
        built = OpeningEntryBuilder.new(@wizard, resolver: resolver).build
        obe = nil
        lines = built[:lines].map do |l|
          account_id = l[:chart_of_account_id]
          if l[:key] == OpeningEntryBuilder::OBE_KEY
            obe ||= opening_balance_equity_account
            account_id = obe.id
          end
          { chart_of_account_id: account_id, debit_amount: l[:debit_amount], credit_amount: l[:credit_amount],
            memo: l[:memo], _bank_qbo_id: l[:bank_qbo_id], _uncleared_item_id: l[:uncleared_item_id],
            _statement_line: l[:statement_line] }
        end
        raise Error, 'There is nothing to post: the trial balance at cutover is empty' if lines.size < 2

        entry = @company.journal_entries.build(
          entry_date: @wizard.cutover_date,
          memo: "Opening balances from QuickBooks Online as of #{@wizard.cutover_date.iso8601}",
          source_type: 'auto', source_entity: @import, posted_by: @user
        )
        @line_refs = []
        lines.each_with_index do |l, idx|
          line = entry.journal_entry_lines.build(l.except(:_bank_qbo_id, :_uncleared_item_id, :_statement_line).merge(position: idx))
          @line_refs << [line, l]
        end
        entry.save!
        @results[:opening_entry] = { created: 1, lines: lines.size, total: built[:total_debit].round(2).to_s('F'),
                                     equity_plug: built[:plug].round(2).to_s('F') }
        entry
      end

      def opening_balance_equity_account
        name = OpeningBalancePostingService::OBE_NAME
        @company.chart_of_accounts.find_by(name: name) || begin
          taken = @company.chart_of_accounts.pluck(:account_number).to_set
          number = (3900..3999).map(&:to_s).find { |n| !taken.include?(n) } || "3900-#{SecureRandom.hex(2)}"
          acct = @company.chart_of_accounts.create!(
            account_number: number, name: name, account_type: 'equity', sub_type: 'owners_equity', normal_balance: 'credit',
            description: 'Offsets opening balance differences. Clear it into owner\'s equity once the opening balances are final.'
          )
          @created['accounts'] << acct.id
          acct
        end
      end

      # { qbo customer id => contact }. Each one links to the contact it
      # already is, converts the open lead it already is, or is created
      # (ListMatcher, plus any choice made on the Customers and vendors step).
      # The QuickBooks id is kept on the contact either way.
      def link_customers!
        out = {}
        created = 0
        matched = 0
        converted = 0
        skipped = 0
        by_lead = {}
        location_id = @wizard.default_location_id
        rows = @wizard.list_rows('customers').index_by { |r| r[:external_id] }
        Array(@wizard.config.dig('lists', 'customers')).each do |c|
          row = rows[c['external_id'].to_s] || {}
          if row[:status] == 'skip'
            skipped += 1
            next
          end
          contact =
            case row[:status]
            when 'link'
              @company.contacts.find_by(id: row.dig(:match, :id))
            when 'convert_lead'
              lead_id = row.dig(:match, :id)
              by_lead[lead_id] ||= begin
                converted += 1
                convert_lead!(lead_id, c, location_id)
              end
            when 'needs_choice'
              raise Error, "Pick a match for QuickBooks customer #{row[:name]} first"
            end
          if contact
            matched += 1 if row[:status] == 'link'
            contact.update_columns(quickbooks_id: c['external_id'], quickbooks_synced_at: Time.current) if contact.quickbooks_id.blank?
          else
            contact = create_contact!(c, location_id)
            created += 1
          end
          out[c['external_id'].to_s] = contact
        end
        @results[:customers] = { created: created, matched: matched, converted_leads: converted, left_out: skipped }
        out
      end

      # The open lead this QuickBooks customer already is, converted the way
      # Convert does it (Leads::Converter), so the person is one record with
      # their history. Returns the contact the invoices go to.
      def convert_lead!(lead_id, c, location_id)
        lead = @company.leads.find(lead_id)
        result = Leads::Converter.new(lead, company: @company, user: @user).call(create_contact_param: true)
        @created['converted_leads'] << lead.id
        contact = result.contact
        # A lead without a first name gives no contact; make it from QuickBooks
        # on the converted account.
        contact ||= create_contact!(c, location_id, account_id: result.account&.id)
        contact.update_columns(quickbooks_id: c['external_id'], quickbooks_synced_at: Time.current) if contact.quickbooks_id.blank?
        contact
      end

      def create_contact!(c, location_id, account_id: nil)
        first, last =
          if c['first_name'].present? then [c['first_name'], c['last_name']]
          elsif c['company_name'].present? then [c['company_name'], nil]
          else
            parts = c['name'].to_s.split(' ', 2)
            [parts.first.presence || 'Customer', parts.second]
          end
        contact = @company.contacts.create!(
          first_name: first, last_name: last, email: valid_email(c['email']), phone: valid_phone(c['phone']),
          company_name: c['company_name'], street: c['street'], city: c['city'], state: c['state'], zip: c['zip'],
          location_id: location_id, account_id: account_id, quickbooks_id: c['external_id'], quickbooks_synced_at: Time.current
        )
        @created['contacts'] << contact.id
        contact
      end

      def link_vendors!
        out = {}
        created = 0
        matched = 0
        skipped = 0
        rows = @wizard.list_rows('vendors').index_by { |r| r[:external_id] }
        Array(@wizard.config.dig('lists', 'vendors')).each do |v|
          row = rows[v['external_id'].to_s] || {}
          if row[:status] == 'skip'
            skipped += 1
            next
          end
          raise Error, "Pick a match for QuickBooks vendor #{row[:name]} first" if row[:status] == 'needs_choice'

          vendor = row[:status] == 'link' ? @company.vendors.find_by(id: row.dig(:match, :id)) : nil
          if vendor
            vendor.update_columns(quickbooks_id: v['external_id'], quickbooks_synced_at: Time.current) if vendor.quickbooks_id.blank?
            matched += 1
          else
            vendor = @company.vendors.create!(
              name: v['name'].presence || v['company_name'].presence || "QuickBooks vendor #{v['external_id']}",
              email: valid_email(v['email']), phone: valid_phone(v['phone'])&.first(20), address_line1: v['street'],
              city: v['city'], state: v['state'], zip_code: v['zip'], account_number: v['account_number'],
              vendor_type: 'supplier', status: v['active'] == false ? 'inactive' : 'active',
              quickbooks_id: v['external_id'], quickbooks_synced_at: Time.current, created_by_id: @user&.id
            )
            @created['vendors'] << vendor.id
            created += 1
          end
          out[v['external_id'].to_s] = vendor
        end
        @results[:vendors] = { created: created, matched: matched, left_out: skipped }
        out
      end

      # The older QuickBooks sync stays off (OldSync). Starting the switch
      # turned it off; anything turned on since is turned off again. What it
      # held before goes into posted for Rollback.
      def turn_off_old_sync!
        before = Array(@wizard.config['quickbooks_sync_before']) + OldSync.turn_off!(@company)
        @wizard.config['quickbooks_sync_before'] = before
        @created['quickbooks_sync_before'] = before
        @results[:quickbooks_sync_turned_off] = before.size
      end

      def save_invoices!(contacts)
        invoices = Array(@wizard.config['open_invoices']).sort_by { |i| [i['date'].to_s, i['external_id'].to_s] }
                                                          .map { |i| i.merge('carry' => d(i['balance']).round(2)) }
        leftovers = []
        @wizard.customer_credits.each do |credit|
          left = d(credit['balance']).round(2)
          label = credit_label(credit)
          invoices.select { |i| i['customer_external_id'] == credit['customer_external_id'] }.each do |inv|
            break if left.zero?

            take = [left, inv['carry']].min
            next if take.zero?

            inv['carry'] -= take
            (inv['credits'] ||= []) << "#{label} #{@wizard.fmt(take)}"
            left -= take
          end
          leftovers << credit.merge('left' => left) if left.positive?
        end

        location_id = @wizard.default_location_id
        created = 0
        skipped = 0
        # Going live: QuickBooks invoices the dealer said are one they made
        # here during the trial become that invoice instead of a second one.
        adopting = @wizard.trial_invoices.by_qbo_id
        adopted = (@trial_invoices = { 'adopted' => [] })['adopted']
        invoices.each do |inv|
          if (mine = adopting[inv['external_id'].to_s])
            adopted << @wizard.trial_invoices.adopt!(mine, inv, [inv['carry'], 0].max, import: @import, user: @user,
                                                                                       location_id: location_id)
            next
          end
          if inv['carry'] <= 0 || @company.invoices.exists?(quickbooks_id: inv['external_id'])
            skipped += 1
            next
          end

          balance = inv['carry']
          doc = inv['invoice_number'].presence || "QB-#{inv['external_id']}"
          contact = contacts[inv['customer_external_id'].to_s]
          date = inv['date'].present? ? Date.parse(inv['date']) : @wizard.cutover_date
          notes = +"Carried over from QuickBooks Online invoice #{doc}. Original total #{@wizard.fmt(inv['total'])}, " \
                   "open balance at #{@wizard.cutover_date.iso8601} #{@wizard.fmt(inv['balance'])}."
          notes << " Customer credits applied: #{inv['credits'].join(', ')}." if inv['credits'].present?
          invoice = @company.invoices.build(
            invoice_number: free_invoice_number(doc), invoice_date: date,
            due_date: inv['due_date'].presence && Date.parse(inv['due_date']),
            status: 'sent', sent_at: date.to_time, contact_id: contact&.id, location_id: location_id,
            billing_category: 'customer', quickbooks_id: inv['external_id'], quickbooks_synced_at: Time.current,
            accounting_import_id: @import.id, tax_rate: 0, notes: notes
          )
          invoice.invoice_items.build(
            description: "Open balance from QuickBooks invoice #{doc}", quantity: 1, rate: balance,
            item_type: 'custom', taxable: false, skip_tax: true
          )
          invoice.save!
          created += 1
        end

        credit_memos = save_leftover_credits!(leftovers, contacts, location_id)
        @results[:open_invoices] = { created: created, skipped: skipped, credit_memos: credit_memos }
      end

      # Trial invoices answered paid in QuickBooks or cancel (TrialInvoices).
      # Kept in posted.trial_invoices so a rollback can put them back.
      def settle_trial_invoices!
        @trial_invoices ||= { 'adopted' => [] }
        return unless @wizard.trial_invoices.applies?

        done = @wizard.trial_invoices.settle!(import: @import, user: @user, location_id: @wizard.default_location_id)
        @trial_invoices.merge!(done.except('adopted'))
        @created['trial_invoices'] = @trial_invoices
        @results[:trial_invoices] = { matched: @trial_invoices['adopted'].size, paid: @trial_invoices['paid'].size,
                                      cancelled: @trial_invoices['cancelled'].size,
                                      kept: @wizard.trial_invoices.invoices.count { |i| @wizard.trial_invoices.answer_for(i)&.dig('answer') == 'keep' } }
      end

      # Bills dated on or before the cutover answered paid in QuickBooks or
      # void (PriorBills). Kept in posted.prior_bills so a rollback can undo them.
      def settle_prior_bills!
        @prior_bills ||= { 'adopted' => [] }
        return unless @wizard.prior_bills.applies?

        done = @wizard.prior_bills.settle!(user: @user)
        @prior_bills.merge!(done)
        @created['prior_bills'] = @prior_bills
        @results[:prior_bills] = { matched: @prior_bills['adopted'].size, paid: @prior_bills['paid'].size,
                                   cancelled: @prior_bills['cancelled'].size,
                                   kept: @wizard.prior_bills.bills.count { |b| @wizard.prior_bills.answer_for(b)&.dig('answer') == 'keep' } }
      end

      def save_leftover_credits!(leftovers, contacts, location_id)
        leftovers.count do |credit|
          next false if @company.credit_memos.exists?(quickbooks_id: credit_quickbooks_id(credit))

          label = credit_label(credit)
          memo = @company.credit_memos.build(
            location_id: location_id, contact_id: contacts[credit['customer_external_id'].to_s]&.id,
            memo_date: credit['date'].present? ? Date.parse(credit['date']) : @wizard.cutover_date,
            reason: "Carried over from QuickBooks Online: #{label}",
            notes: "Open credit at #{@wizard.cutover_date.iso8601} #{@wizard.fmt(credit['left'])}, with no open invoice to apply it to.",
            quickbooks_id: credit_quickbooks_id(credit), quickbooks_synced_at: Time.current,
            accounting_import_id: @import.id, created_by_id: @user&.id
          )
          memo.credit_memo_items.build(description: "Open credit from QuickBooks: #{label}", quantity: 1,
                                       rate: credit['left'], taxable: false, skip_tax: true)
          memo.save!
          memo.issue!
          true
        end
      end

      def credit_label(credit)
        kind = credit['kind'] == 'unapplied_payment' ? 'unapplied payment' : 'credit memo'
        "#{kind} #{credit['doc_number'].presence || credit['external_id']}"
      end

      # QuickBooks ids are per entity, so the kind keeps a credit memo and a
      # payment with the same id apart.
      def credit_quickbooks_id(credit)
        "#{credit['kind'] == 'unapplied_payment' ? 'Payment' : 'CreditMemo'}:#{credit['external_id']}"
      end

      # QuickBooks lets two invoices share a number (the sandbox does), and the
      # dealer may already use the number in DealerTide; the 2026-10-04
      # sandbox post stopped on "Invoice number has already been taken". Keep
      # QuickBooks' number when it is free, else QB-<number>, then a suffix.
      def free_invoice_number(doc)
        @used_invoice_numbers ||= @company.invoices.pluck(:invoice_number).to_set
        candidate = [doc, "QB-#{doc}"].find { |n| !@used_invoice_numbers.include?(n) }
        candidate ||= (2..).lazy.map { |n| "QB-#{doc}-#{n}" }.find { |n| !@used_invoice_numbers.include?(n) }
        @used_invoice_numbers << candidate
        candidate
      end

      # Vendor credits come off the same vendor's open bills, oldest first.
      # What no bill absorbs is reported (it stays in AP through the opening
      # entry and is entered by hand as a vendor credit).
      def save_bills!(vendors, ids)
        ap_row = @wizard.account_rows.find { |r| r['qbo_type'] == 'Accounts Payable' && ids[r['qbo_account_id']] }
        ap_id = ap_row && ids[ap_row['qbo_account_id']]
        settings = AccountingSettings.find_by(company_id: @company.id)
        ap_id ||= settings&.default_ap_account_id ||
                  @company.chart_of_accounts.find_by(sub_type: 'accounts_payable', is_active: true)&.id

        bills = Array(@wizard.config['open_bills']).sort_by { |b| [b['date'].to_s, b['external_id'].to_s] }
                                                   .map { |b| b.merge('carry' => d(b['balance']).round(2)) }
        unapplied = BigDecimal('0')
        Array(@wizard.config['vendor_credits']).each do |vc|
          left = d(vc['balance']).round(2)
          bills.select { |b| b['vendor_external_id'] == vc['vendor_external_id'] }.each do |b|
            break if left.zero?

            take = [left, b['carry']].min
            b['carry'] -= take
            (b['credits'] ||= []) << "#{vc['doc_number'] || vc['external_id']} #{@wizard.fmt(take)}"
            left -= take
          end
          unapplied += left
        end

        created = 0
        skipped = 0
        # QuickBooks bills the dealer said are one already entered here become
        # that bill instead of a second one (PriorBills).
        adopting = @wizard.prior_bills.by_qbo_id
        adopted = (@prior_bills = { 'adopted' => [] })['adopted']
        bills.each do |b|
          if (mine = adopting[b['external_id'].to_s])
            adopted << @wizard.prior_bills.adopt!(mine, b, [b['carry'], 0].max, user: @user)
            next
          end
          if b['carry'] <= 0 || @company.bills.exists?(quickbooks_id: b['external_id'])
            skipped += 1
            next
          end
          raise Error, 'No accounts payable account to carry open bills against' unless ap_id

          vendor = vendors[b['vendor_external_id'].to_s]
          line_account = ids[b['expense_account_external_id'].to_s] || ap_id
          doc = b['doc_number'].presence || b['external_id']
          memo = +"Open balance carried over from QuickBooks bill #{doc}"
          memo << " (vendor credits applied: #{b['credits'].join(', ')})" if b['credits'].present?
          bill = @company.bills.build(
            vendor_id: vendor&.id, vendor_name: vendor&.name || b['vendor_name'],
            bill_date: b['date'].present? ? Date.parse(b['date']) : @wizard.cutover_date,
            due_date: b['due_date'].presence && Date.parse(b['due_date']), status: 'pending',
            reference_number: doc, memo: memo, ap_account_id: ap_id, tax_amount: 0, created_by_id: @user&.id,
            quickbooks_id: b['external_id'], accounting_import_id: @import.id
          )
          bill.bill_line_items.build(chart_of_account_id: line_account, amount: b['carry'],
                                     description: "Open balance from QuickBooks bill #{doc}")
          bill.save!
          created += 1
        end
        @results[:open_bills] = { created: created, skipped: skipped, unapplied_vendor_credits: unapplied.to_s('F') }
      end

      def save_reconciliations!(_entry)
        created = 0
        uncleared_count = 0
        @wizard.matched_banks.each do |bank|
          refs = @line_refs.select { |(_line, meta)| meta[:_bank_qbo_id] == bank['qbo_account_id'] }
          ba = @company.bank_accounts.find(bank.dig('match', 'bank_account_id'))
          statement = @wizard.statement_dp(bank, @wizard.config.dig('uncleared', bank['qbo_account_id'], 'statement_balance'))

          rec = @company.bank_reconciliations.create!(
            bank_account: ba, statement_date: @wizard.cutover_date, statement_ending_balance: statement,
            beginning_balance: 0, status: 'in_progress', accounting_import_id: @import.id,
            notes: 'Opening reconciliation from the QuickBooks switch. Uncleared checks and deposits at cutover carry into the next reconciliation.'
          )
          refs.each do |(line, meta)|
            rec.bank_reconciliation_items.create!(journal_entry_line: line, amount: line.net_amount,
                                                  cleared: meta[:_statement_line] ? true : false)
            uncleared_count += 1 unless meta[:_statement_line]
          end
          raise Error, "#{bank['name']} does not tie at cutover" unless rec.complete!(@user)

          created += 1
        end
        @results[:uncleared_items] = { created: uncleared_count, reconciliations: created }
      end

      def valid_email(email)
        email.present? && email.match?(URI::MailTo::EMAIL_REGEXP) ? email : nil
      end

      def valid_phone(phone)
        phone.present? && phone.match?(/\A[\d\s\-\(\)\+\.]+\z/) ? phone : nil
      end
    end
  end
end

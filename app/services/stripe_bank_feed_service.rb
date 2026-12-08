# frozen_string_literal: true

class StripeBankFeedService
  def initialize(company)
    @company = company
    configure_stripe!
  end

  def create_connection_session(bank_account)
    customer_id = ensure_stripe_customer(bank_account)

    session = Stripe::FinancialConnections::Session.create({
      account_holder: { type: 'customer', customer: customer_id },
      permissions: ['transactions', 'balances'],
      filters: { countries: ['US'] }
    })

    { client_secret: session.client_secret, session_id: session.id }
  rescue Stripe::StripeError => e
    Rails.logger.error("[StripeBankFeed] Session creation failed: #{e.message}")
    { error: e.message }
  end

  # Connecting a bank, not one account: one sign in at the bank, and every
  # account the person ticks in Stripe's window (checking, savings, cards)
  # becomes a DealerTide bank account with its feed on. Used by Bank
  # Transactions and the QuickBooks switch's banks step.
  def create_company_session
    customer_id = ensure_stripe_customer(nil)

    session = Stripe::FinancialConnections::Session.create({
      account_holder: { type: 'customer', customer: customer_id },
      permissions: ['transactions', 'balances'],
      filters: { countries: ['US'] }
    })

    { client_secret: session.client_secret, session_id: session.id }
  rescue Stripe::StripeError => e
    Rails.logger.error("[StripeBankFeed] Session creation failed: #{e.message}")
    { error: e.message }
  end

  # The accounts come from the session itself, read from Stripe with our key,
  # never from ids the browser sends. Each one connects to the DealerTide
  # bank account already holding it, else to an unconnected one added by hand
  # with the same last four and type, else to a new one. Returns a row per
  # account: { bank_account:, status: 'created' | 'connected' | 'reconnected' | 'skipped', reason: }.
  def connect_session_accounts!(session_id)
    session = Stripe::FinancialConnections::Session.retrieve(session_id)
    customer_id = session.try(:account_holder).try(:customer)
    raise ArgumentError, 'This bank connection belongs to another company' unless own_customer?(customer_id)

    Array(session.accounts&.data).map { |fc| connect_fc_account!(fc, customer_id) }
  end

  def complete_connection(bank_account, fc_account_id)
    fc_account = Stripe::FinancialConnections::Account.retrieve(fc_account_id)

    bank_account.update!(
      stripe_fc_account_id: fc_account_id,
      stripe_fc_status: 'active',
      stripe_fc_last_synced_at: nil,
      institution_name: fc_account.try(:institution_name) || bank_account.institution_name,
      account_mask: fc_account.try(:last4) || bank_account.account_mask
    )

    begin
      Stripe::FinancialConnections::Account.subscribe(
        fc_account_id,
        { features: ['transactions'] }
      )
    rescue Stripe::StripeError => e
      Rails.logger.warn("[StripeBankFeed] Subscribe failed (non-fatal): #{e.message}")
    end

    sync_transactions(bank_account)
  end

  # refresh: false only reads what Stripe already holds. The scheduled pull
  # (BankFeedPollJob) uses it: subscribed accounts are fetched by Stripe on
  # its own, so asking the bank again every hour would only add calls.
  LATE_LINE_WINDOW = 30.days

  def sync_transactions(bank_account, refresh: true)
    return { error: 'No FC account linked' } unless bank_account.stripe_fc_account_id.present?
    return { error: 'Account disconnected' } unless bank_account.stripe_fc_status == 'active'

    if refresh
      begin
        Stripe::FinancialConnections::Account.refresh_account(
          bank_account.stripe_fc_account_id,
          { features: ['transactions'] }
        )
      rescue => e
        Rails.logger.warn("[StripeBankFeed] Refresh failed (non-fatal): #{e.message}")
      end
    end

    # Look back LATE_LINE_WINDOW before the last sync: a bank can send a line
    # days after its date, and asking only for lines dated after the last
    # sync skipped it for good. Easy Homesource's 12/01 card charges arrived
    # on 12/08, after the hourly poll had moved past 12/01, and never reached
    # the feed (2026-12-08). Lines already here are skipped by Stripe id.
    since = bank_account.stripe_fc_last_synced_at ? bank_account.stripe_fc_last_synced_at - LATE_LINE_WINDOW : 90.days.ago
    # Lines before the feed start date are already in the opening balances
    # (set by the QuickBooks switch to the day after cutover).
    feed_start = bank_account.feed_start_date
    since = [since, feed_start.beginning_of_day].max if feed_start
    imported = 0
    skipped = 0
    retired = 0
    has_more = true
    starting_after = nil

    while has_more
      params = {
        account: bank_account.stripe_fc_account_id,
        transacted_at: { gte: since.to_i },
        limit: 100
      }
      params[:starting_after] = starting_after if starting_after

      begin
        txn_list = Stripe::FinancialConnections::Transaction.list(params)
      rescue => e
        Rails.logger.error("[StripeBankFeed] Transaction list failed: #{e.message}")
        handle_stripe_error(bank_account, e)
        return { error: e.message, imported: imported, skipped: skipped }
      end

      txn_list.data.each do |txn|
        # A pending card charge is voided by the bank when it posts, and the
        # posted charge comes as a new line. Importing both doubled Easy
        # Homesource's December card lines (2026-12-08). A voided line is
        # never imported, and one already here that nobody has matched is
        # excluded; a matched or reconciled one is left for a person.
        if txn.try(:status) == 'void'
          retired += retire_voided_line!(bank_account, txn.id)
          skipped += 1
          next
        end

        if bank_account.bank_transactions.exists?(stripe_txn_id: txn.id)
          skipped += 1
          next
        end

        if feed_start && Time.at(txn.transacted_at).to_date < feed_start
          skipped += 1
          next
        end

        bank_account.bank_transactions.create!(
          company: @company,
          transaction_date: Time.at(txn.transacted_at).to_date,
          post_date: txn.status_transitions&.posted_at ? Time.at(txn.status_transitions.posted_at).to_date : nil,
          description: txn.description,
          amount: txn.amount / 100.0,
          reference_number: txn.id,
          fitid: txn.id,
          stripe_txn_id: txn.id,
          status: 'unmatched',
          transaction_type: txn.amount >= 0 ? 'credit' : 'debit'
        )
        imported += 1
      end

      has_more = txn_list.has_more
      starting_after = txn_list.data.last&.id
    end

    bank_account.update!(stripe_fc_last_synced_at: Time.current)

    if imported > 0
      matcher = BankTransactionMatchingService.new(@company)
      matcher.auto_match_all(bank_account)
    end

    read_feed_balance!(bank_account)

    result = { imported: imported, skipped: skipped }
    result[:replaced] = retired if retired.positive?
    result
  end

  REPLACED_REASON = 'The bank replaced this pending line with the posted one'

  def retire_voided_line!(bank_account, stripe_txn_id)
    bank_account.bank_transactions.where(stripe_txn_id: stripe_txn_id, status: 'unmatched')
                .update_all(status: 'excluded', excluded_reason: REPLACED_REASON, updated_at: Time.current)
  end

  # Asks the bank for a new balance when someone presses Get bank balance.
  # Stripe charges for each successful balance fetch ($0.10 at 2026-11-19
  # prices), so nothing asks on a schedule: syncs only read the last balance
  # Stripe holds, which is free. A second press within BALANCE_REQUEST_GAP
  # reuses the request already made instead of paying again.
  BALANCE_REQUEST_GAP = 10.minutes

  def request_balance!(bank_account)
    return { status: 'not_connected' } unless bank_account.stripe_connected?
    if bank_account.feed_balance_requested_at && bank_account.feed_balance_requested_at > BALANCE_REQUEST_GAP.ago
      return { status: 'requested', requested_at: bank_account.feed_balance_requested_at }
    end

    Stripe::FinancialConnections::Account.refresh_account(bank_account.stripe_fc_account_id, { features: ['balance'] })
    bank_account.update_columns(feed_balance_requested_at: Time.current)
    { status: 'requested', requested_at: bank_account.feed_balance_requested_at }
  rescue Stripe::StripeError => e
    Rails.logger.warn("[StripeBankFeed] Balance request for bank account #{bank_account.id}: #{e.message}")
    { status: 'unavailable', reason: balance_refusal(e) }
  end

  # Where a balance request stands: pending while the bank answers, else
  # the balance now kept (read_feed_balance!). Reading is free.
  def balance_status(bank_account)
    return { status: 'not_connected' } unless bank_account.stripe_connected?

    fc = Stripe::FinancialConnections::Account.retrieve(bank_account.stripe_fc_account_id)
    store_feed_balance!(bank_account, fc)
    refresh = fc.try(:balance_refresh)
    status = case refresh&.status
             when 'pending' then 'pending'
             when 'failed' then 'failed'
             else 'ready'
             end
    { status: status }
  rescue Stripe::StripeError => e
    Rails.logger.warn("[StripeBankFeed] Balance status for bank account #{bank_account.id}: #{e.message}")
    { status: 'unavailable', reason: 'Stripe did not answer. Try again in a minute' }
  end

  # Keeps the balance Stripe holds for the account on the bank account, in
  # statement terms (Stripe signs a card's debt negative; we keep what is
  # owed). One read, no fetch from the bank. Never fails a sync.
  def read_feed_balance!(bank_account)
    store_feed_balance!(bank_account, Stripe::FinancialConnections::Account.retrieve(bank_account.stripe_fc_account_id))
  rescue StandardError => e
    Rails.logger.warn("[StripeBankFeed] Balance read for bank account #{bank_account.id}: #{e.message}")
  end

  def store_feed_balance!(bank_account, fc)
    balance = fc.try(:balance)
    cents = balance && balance.current.to_h.with_indifferent_access[:usd]
    return if cents.nil?

    sign = bank_account.account_type == 'credit_card' ? -1 : 1
    as_of = Time.at(balance.as_of)
    return if bank_account.feed_balance_as_of && bank_account.feed_balance_as_of > as_of

    bank_account.update_columns(feed_balance: BigDecimal(cents * sign) / 100, feed_balance_as_of: as_of)
  end

  def balance_refusal(error)
    msg = error.message.to_s
    return 'The bank connection is no longer active. Reconnect it' if msg =~ /inactive|disconnected/i
    return 'The bank was connected without balance access. Reconnect it to get balances' if msg =~ /permission|balances/i
    return 'A balance is already on its way from the bank' if msg =~ /pending/i

    'The bank did not answer. Try again later'
  end

  # How long a balance from the bank counts as today's.
  BALANCE_FRESH_FOR = 6.hours
  # Card lines can post a few weeks after the purchase, so the look back
  # starts this far before the date to catch every line posted after it.
  POSTING_LAG = 45.days
  # Banks hand over roughly this much history; past it the answer may miss lines.
  HISTORY_DAYS = 90

  # The bank's posted balance at the end of `date` (a day in `zone`), worked
  # back from today's posted balance minus every line posted after that day:
  #   balance on date = current balance - sum(posted lines dated after it, up to the balance's as_of)
  # Stripe signs balances the same way for banks and cards: positive is
  # money the account holder has, negative is money they owe. Pending and
  # voided lines are not in the posted balance, so they are left out.
  #
  # Stripe fetches balances in the background. A balance older than
  # BALANCE_FRESH_FOR (or older than the last transaction fetch) starts a
  # fresh fetch and answers pending; ask again a few seconds later.
  #
  # Returns one of
  #   { status: 'ready', balance: BigDecimal, as_of: Time, current: BigDecimal,
  #     posted_after: BigDecimal, lines_after: Integer, old_date: Boolean }
  #   { status: 'pending' }
  #   { status: 'unavailable', reason: String }
  # also: the other bank accounts on the same bill (cards that are part of
  # this one in the QuickBooks switch). The bill's balance is on this account,
  # but their lines are their own, so lines they posted after the date come
  # off too. Easy Homesource's company card holds the 17,273.63 bill and no
  # lines; its employee cards posted 495.44 after the 11/30 cutover, which
  # the switch had not taken off (2026-12-08).
  def balance_on(bank_account, date, zone: Time.zone, also: [])
    return unavailable('Its bank feed is not connected') unless bank_account.stripe_fc_account_id.present? && bank_account.stripe_fc_status == 'active'

    fc = Stripe::FinancialConnections::Account.retrieve(bank_account.stripe_fc_account_id)
    return unavailable('The bank connection is no longer active. Reconnect it under Bank Transactions') unless fc.try(:status) == 'active'
    unless Array(fc.try(:permissions)).include?('balances')
      return unavailable('The bank was connected without balance access. Reconnect it to fill this in')
    end

    fc_card = fc.try(:category).to_s == 'credit'
    if fc_card != (bank_account.account_type == 'credit_card')
      return unavailable("Its bank feed is a #{fc_card ? 'credit card' : 'bank account'} at the bank, so it may be connected to the wrong account")
    end

    balance = fc.try(:balance)
    refreshes = [fc.try(:balance_refresh), fc.try(:transaction_refresh)].compact
    return { status: 'pending' } if refreshes.any? { |r| r.status == 'pending' }

    if needs_balance_refresh?(fc, balance)
      begin
        Stripe::FinancialConnections::Account.refresh_account(fc.id, { features: %w[balance transactions] })
        return { status: 'pending' }
      rescue Stripe::StripeError => e
        # Too soon to ask again, or the bank refused: use what Stripe has.
        Rails.logger.warn("[StripeBankFeed] Balance refresh failed for bank account #{bank_account.id}: #{e.message}")
        return unavailable('The bank did not send a balance. Try again later or type it from your statement') if balance.nil?
      end
    end
    if fc.try(:balance_refresh)&.status == 'failed' && balance.nil?
      return unavailable('The bank did not send a balance. Type it from your statement')
    end

    current_cents = balance.current.to_h.with_indifferent_access[:usd]
    return unavailable('The bank sent no balance in dollars') if current_cents.nil?

    as_of = Time.at(balance.as_of)
    after = posted_lines_after(fc.id, date, zone, as_of)
    Array(also).each do |other|
      next unless other.stripe_fc_account_id.present? && other.stripe_fc_status == 'active'
      next if other.stripe_fc_account_id == fc.id

      after += posted_lines_after(other.stripe_fc_account_id, date, zone, as_of)
    end
    after_cents = after.sum(&:amount)
    {
      status: 'ready',
      balance: BigDecimal(current_cents - after_cents) / 100,
      current: BigDecimal(current_cents) / 100,
      posted_after: BigDecimal(after_cents) / 100,
      lines_after: after.size,
      as_of: as_of,
      old_date: date < Time.current.in_time_zone(zone).to_date - HISTORY_DAYS
    }
  rescue Stripe::StripeError => e
    Rails.logger.warn("[StripeBankFeed] Balance unavailable for bank account #{bank_account.id}: #{e.message}")
    unavailable('Stripe did not answer. Try again in a minute')
  end

  # The bank's own lines for one account between two days, posted or still
  # pending, for the QuickBooks switch to compare with QuickBooks around the
  # cutover (QboMigration::BankDifferences). Read straight from Stripe, not
  # from bank_transactions: the feed skips everything up to the cutover.
  # Each: { id:, description:, amount: (dollars, negative is money out or a
  # card charge), transacted_on:, posted_on: (nil while pending), status: }
  def transactions_between(bank_account, from, to, zone: Time.zone)
    return [] unless bank_account.stripe_fc_account_id.present? && bank_account.stripe_fc_status == 'active'

    out = []
    starting_after = nil
    loop do
      params = { account: bank_account.stripe_fc_account_id, limit: 100,
                 transacted_at: { gte: from.in_time_zone(zone).beginning_of_day.to_i, lte: to.in_time_zone(zone).end_of_day.to_i } }
      params[:starting_after] = starting_after if starting_after
      page = Stripe::FinancialConnections::Transaction.list(params)
      page.data.each do |txn|
        next if txn.status == 'void'

        posted_ts = txn.status == 'posted' ? (txn.try(:status_transitions)&.try(:posted_at) || txn.transacted_at) : nil
        out << { id: txn.id, description: txn.try(:description).to_s, amount: BigDecimal(txn.amount) / 100,
                 transacted_on: Time.at(txn.transacted_at).in_time_zone(zone).to_date,
                 posted_on: posted_ts && Time.at(posted_ts).in_time_zone(zone).to_date, status: txn.status }
      end
      break unless page.has_more && page.data.any?

      starting_after = page.data.last.id
    end
    out
  end

  def disconnect(bank_account)
    if bank_account.stripe_fc_account_id.present?
      begin
        Stripe::FinancialConnections::Account.unsubscribe(
          bank_account.stripe_fc_account_id,
          { features: ['transactions'] }
        )
      rescue Stripe::StripeError => e
        Rails.logger.warn("[StripeBankFeed] Unsubscribe failed (non-fatal): #{e.message}")
      end
    end

    bank_account.update!(
      stripe_fc_account_id: nil,
      stripe_fc_status: nil,
      stripe_fc_last_synced_at: nil
    )
  end

  private

  def configure_stripe!
    stripe_key = ENV['STRIPE_SECRET_KEY']
    stripe_key ||= Rails.application.credentials.dig(:stripe, :secret_key) rescue nil

    if stripe_key.present?
      Stripe.api_key = stripe_key
    else
      Rails.logger.error("[StripeBankFeed] No Stripe secret key configured! Set STRIPE_SECRET_KEY env var.")
      raise "Stripe secret key not configured"
    end
  end

  # A session's customer is this company's when one of its bank accounts
  # already uses it, or Stripe tags it with this company (set at creation).
  def own_customer?(customer_id)
    return false if customer_id.blank?
    return true if @company.bank_accounts.exists?(stripe_customer_id: customer_id)

    Stripe::Customer.retrieve(customer_id).try(:metadata).try(:[], 'ri_company_id').to_s == @company.id.to_s
  rescue Stripe::StripeError
    false
  end

  # bank_account is nil for a company-level connection (connect a bank),
  # which reuses the customer the company's bank accounts already have.
  def ensure_stripe_customer(bank_account)
    return bank_account.stripe_customer_id if bank_account&.stripe_customer_id.present?

    existing = @company.bank_accounts.where.not(stripe_customer_id: [nil, '']).pick(:stripe_customer_id)
    if existing
      bank_account&.update_column(:stripe_customer_id, existing)
      return existing
    end

    # Check if company already has a Stripe customer via AccountingSettings
    settings = AccountingSettings.for_company(@company) rescue nil
    if settings&.respond_to?(:stripe_customer_id) && settings.stripe_customer_id.present?
      bank_account&.update_column(:stripe_customer_id, settings.stripe_customer_id)
      return settings.stripe_customer_id
    end

    customer = Stripe::Customer.create({
      name: @company.name,
      email: @company.try(:email),
      metadata: {
        ri_company_id: @company.id,
        source: 'financial_connections'
      }
    })

    bank_account&.update_column(:stripe_customer_id, customer.id)

    # Save to AccountingSettings for reuse
    if settings
      settings.update(stripe_customer_id: customer.id) rescue nil
    end

    customer.id
  end

  def connect_fc_account!(fc, customer_id)
    type = fc_account_type(fc)
    return { bank_account: nil, status: 'skipped', name: fc_name(fc), reason: 'Only bank and credit card accounts have feeds here' } unless type

    institution = fc.try(:institution_name).presence
    last4 = fc.try(:last4).presence
    scope = @company.bank_accounts.where(is_deleted: [false, nil])

    bank = scope.find_by(stripe_fc_account_id: fc.id)
    status = bank ? 'reconnected' : nil
    unless bank
      bank = scope.where(stripe_fc_account_id: [nil, ''], account_type: type)
                  .where('account_mask = :l OR display_last_four = :l', l: last4).first if last4
      status = 'connected' if bank
    end
    unless bank
      bank = scope.create!(bank_name: fc_name(fc), account_type: type, account_purpose: BankAccount::ACCOUNT_PURPOSE_SYNC_ONLY,
                           stripe_customer_id: customer_id, location_id: new_bank_location_id)
      status = 'created'
    end

    bank.update!(stripe_fc_account_id: fc.id, stripe_fc_status: 'active',
                 institution_name: institution || bank.institution_name, account_mask: last4 || bank.account_mask,
                 stripe_customer_id: bank.stripe_customer_id.presence || customer_id)
    begin
      Stripe::FinancialConnections::Account.subscribe(fc.id, { features: ['transactions'] })
    rescue Stripe::StripeError => e
      Rails.logger.warn("[StripeBankFeed] Subscribe failed (non-fatal): #{e.message}")
    end
    # The first pull is best effort: a failure here leaves the account
    # connected, and the next sync picks the lines up.
    begin
      sync_transactions(bank)
    rescue StandardError => e
      Rails.logger.warn("[StripeBankFeed] First sync failed for bank account #{bank.id}: #{e.message}")
    end
    { bank_account: bank.reload, status: status, name: bank.bank_name }
  end

  # A bank connected here belongs to the location the person is working in,
  # else to the company's only store. With several stores and none chosen it
  # stays unassigned, which Bank Transactions shows under Corporate.
  # (Easy Homesource connected nine banks with none, and once Corporate was
  # turned off they showed only under All Locations.)
  def new_bank_location_id
    @new_bank_location_id ||= begin
      active = @company.locations.where(active: true, is_deleted: [false, nil])
      chosen = Current.location_id.presence && active.where(id: Current.location_id).pick(:id)
      stores = chosen ? [] : active.where(is_corporate: [false, nil]).limit(2).pluck(:id)
      chosen || (stores.one? ? stores.first : nil)
    end
  end

  # cash/checking, cash/savings and credit/credit_card have feeds; anything
  # else (investments, loans) has no account type here.
  def fc_account_type(fc)
    case fc.try(:category).to_s
    when 'credit' then 'credit_card'
    when 'cash' then fc.try(:subcategory).to_s == 'savings' ? 'savings' : 'checking'
    end
  end

  def fc_name(fc)
    [fc.try(:institution_name).presence, fc.try(:display_name).presence].compact.uniq.join(' ').presence || 'Bank account'
  end

  def unavailable(reason)
    { status: 'unavailable', reason: reason }
  end

  # Fetch again when there is no balance, it is stale, or the transactions
  # were last fetched before it (lines posted in between would be missing).
  def needs_balance_refresh?(fc, balance)
    return true if balance.nil?
    return true if Time.at(balance.as_of) < BALANCE_FRESH_FOR.ago

    # Both fetches started together stamp a second or so apart, hence the slack.
    txn_at = fc.try(:transaction_refresh)&.last_attempted_at
    txn_at.nil? || txn_at < balance.as_of - 300
  end

  # Posted lines that posted after the end of `date` and by `as_of`. The
  # posting date decides, as on a bank statement; a line without one uses
  # its transaction date.
  def posted_lines_after(fc_id, date, zone, as_of)
    lines = []
    starting_after = nil
    loop do
      params = { account: fc_id, transacted_at: { gte: (date - POSTING_LAG).in_time_zone(zone).beginning_of_day.to_i }, limit: 100 }
      params[:starting_after] = starting_after if starting_after
      page = Stripe::FinancialConnections::Transaction.list(params)
      page.data.each do |txn|
        next unless txn.status == 'posted'

        posted_ts = txn.try(:status_transitions)&.try(:posted_at) || txn.transacted_at
        next if posted_ts > as_of.to_i
        next unless Time.at(posted_ts).in_time_zone(zone).to_date > date

        lines << txn
      end
      break unless page.has_more && page.data.any?

      starting_after = page.data.last.id
    end
    lines
  end

  def handle_stripe_error(bank_account, error)
    if error.message.include?('disconnected') || error.message.include?('inactive')
      bank_account.update!(stripe_fc_status: 'disconnected')
    end
  end
end

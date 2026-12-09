# frozen_string_literal: true

# The one switch for letting a customer pay online (invoice emails and texts,
# the public invoice page, the buyer portal). DealerTide has no live payment
# processor: Zego/PayLease is wired up but not live, and Stripe may come later.
# Until one is, no invoice offers a way to pay, so a buyer is never sent to a
# payment form that cannot take their money (Tom, 2026-12-09). Staff still
# record payments the usual way.
#
# To turn it back on: set ONLINE_PAYMENTS_LIVE=true on the web service AND the
# jobs worker (mailers and texts send from jobs), once a processor is live.
# A company also needs its processor account (external_payments_id).
module OnlinePayments
  module_function

  def processor_live?
    ENV['ONLINE_PAYMENTS_LIVE'].to_s.strip.downcase == 'true'
  end

  def enabled?(company)
    processor_live? && company.present? && company.external_payments_id.present?
  end

  # A deal's invoice waiting on approval takes no payment even when it is on.
  def for_invoice?(invoice)
    return false if invoice.nil?
    return false if invoice.try(:awaiting_deal_approval?)

    enabled?(invoice.company)
  end

  NOT_ENABLED_MESSAGE = 'Online payments are not available. Please contact the business directly to pay.'
end

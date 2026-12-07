# frozen_string_literal: true

module CreditApplications
  # How long a credit application is kept, and deleting it after (2026-12-07).
  #
  # The rule, and why:
  #   * A signed application is kept KEEP_MONTHS (25) after it was last in use:
  #     signed, or the deal it belongs to closed (won or lost). Twenty-five
  #     months is what the Equal Credit Opportunity Act (Regulation B,
  #     12 CFR 1002.12) asks a creditor to keep an application, and a dealer
  #     arranging financing is often treated as one. It also sits inside the
  #     FTC Safeguards Rule's limit (16 CFR 314.4(c)(6)): customer information
  #     is disposed of no later than two years after it was last used, unless
  #     the business still needs it.
  #   * While its deal is open it is kept: the dealer is still using it. A deal
  #     left open and untouched for KEEP_MONTHS counts as finished, so an
  #     abandoned deal cannot keep an SSN forever.
  #   * One never signed (expired, declined, voided) loses its saved answers
  #     UNFINISHED_DAYS (30) after it ended. Nobody sent it to a lender.
  #
  # Deleting removes the signed PDF from the private bucket and every stored
  # answer. The agreement row stays, marked, with its audit trail, so the
  # dealer can still see an application existed and when it was deleted.
  class Retention
    KEEP_MONTHS = 25
    UNFINISHED_DAYS = 30
    ENDED = [Agreement::STATUS_EXPIRED, Agreement::STATUS_DECLINED, Agreement::STATUS_VOIDED].freeze

    def self.run(now: Time.current) = new(now).run

    def initialize(now)
      @now = now
    end

    # @return [Hash] counts of what was deleted
    def run
      done = { signed: 0, unfinished: 0 }
      signed_due.find_each { |a| purge!(a) && done[:signed] += 1 if keep_until(a) <= @now }
      unfinished_due.find_each { |a| clear_answers!(a) && done[:unfinished] += 1 }
      done
    end

    # When this signed application may be deleted.
    def keep_until(agreement)
      last_use = agreement.completed_at || agreement.updated_at
      deal = agreement.deal
      if deal && deal.try(:is_deleted) != true
        closed = [deal.won_at, deal.lost_at].compact.max
        last_use = [last_use, closed || deal.updated_at].max
      end
      last_use + KEEP_MONTHS.months
    end

    private

    def credit_applications
      Agreement.where(sensitive: true).or(Agreement.where("agreements.metadata ->> 'credit_application' = 'true'"))
               .where("agreements.metadata ->> 'purged_at' IS NULL")
    end

    def signed_due
      credit_applications.where(status: Agreement::STATUS_COMPLETED)
                         .where(completed_at: ..KEEP_MONTHS.months.before(@now))
                         .includes(:deal)
    end

    def unfinished_due
      credit_applications.where(status: ENDED).where(updated_at: ..UNFINISHED_DAYS.days.before(@now))
    end

    def purge!(agreement)
      PrivateFiles.delete(agreement.sealed_document_url) if agreement.sealed_document_url.present?
      clear_answers!(agreement, sealed_document_url: nil)
    end

    def clear_answers!(agreement, **extra)
      Agreement.transaction do
        agreement.agreement_signers.update_all(draft_values: nil)
        agreement.update_columns(
          sensitive_values: nil,
          merge_field_values: {},
          metadata: agreement.metadata.to_h.merge('purged_at' => @now.iso8601),
          updated_at: @now,
          **extra
        )
      end
      AgreementAuditLog.log!(agreement, 'retention_deleted',
                             metadata: { 'rule' => extra.key?(:sealed_document_url) ? "#{KEEP_MONTHS} months" : "#{UNFINISHED_DAYS} days unfinished" })
      true
    end
  end
end

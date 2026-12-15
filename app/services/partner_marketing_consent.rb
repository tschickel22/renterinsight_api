# frozen_string_literal: true

# Marketing consent sent through the partner API (POST /api/partner/v1/leads).
#
# A dealer's own website (Factory Direct, 2026-12-15) asks visitors for
# marketing consent and posts the lead to us from its server. Before this the
# only place the answer could travel was the free-text message, so it reached
# the Notes tab but never the communication preferences that campaign sending
# checks. This writes the same marketing opt-in the hosted intake forms write
# (IntakeSubmission#record_marketing_consent!), with the provenance a reviewer
# asks to see stored beside it.
#
# Fields (all top level, all optional except marketing_consent itself):
#
#   marketing_consent             true / false ("yes"/"no", "1"/"0" accepted)
#   marketing_consent_text        the exact wording the person agreed to
#   marketing_consent_at          ISO 8601 time they agreed (defaults to now)
#   marketing_consent_version     the caller's version label for that wording
#   marketing_consent_page_url    the page the form was on
#   marketing_consent_ip          the visitor's IP address
#   marketing_consent_user_agent  the visitor's browser user agent
#
# Rules, the same as the intake forms:
#   - Consent is only ever written, never revoked. false (or a missing field)
#     changes nothing: a returning visitor who leaves the box clear has not
#     withdrawn what they agreed to before. Withdrawing is unsubscribe's job.
#   - true opts in BOTH email and sms marketing, because the wording dealers use
#     covers both ("calls, texts and emails"). The sms preference mirrors
#     opt_in_sms onto the record, which is what audience filters select on.
#   - The request's own IP is never stored as the consent IP. The request comes
#     from the dealer's server, not the visitor; only a caller-supplied visitor
#     IP is recorded.
#   - Never fails the request. A lead without its consent row is recoverable; a
#     lead that 500s is lost.
class PartnerMarketingConsent
  FIELDS = %w[
    marketing_consent marketing_consent_text marketing_consent_at
    marketing_consent_version marketing_consent_page_url
    marketing_consent_ip marketing_consent_user_agent
  ].freeze

  TRUE_VALUES = %w[true 1 yes y on checked agreed].freeze

  # Recipients that can hold a marketing preference. An account is an
  # organization, so a person's consent is not written onto it.
  RECIPIENT_TYPES = [Lead, Contact].freeze

  def initialize(params, api_key: nil)
    @params = params
    @api_key = api_key
  end

  def given?
    TRUE_VALUES.include?(value('marketing_consent').to_s.strip.downcase)
  end

  # Returns the preferences written, [] when there was nothing to record.
  def record!(recipient)
    return [] unless given?
    return [] unless RECIPIENT_TYPES.any? { |klass| recipient.is_a?(klass) }

    %w[email sms].map do |channel|
      preference = CommunicationPreferenceService.opt_in(
        recipient: recipient,
        channel: channel,
        category: 'marketing',
        ip_address: value('marketing_consent_ip').presence,
        user_agent: value('marketing_consent_user_agent').presence
      )
      preference.update!(
        compliance_metadata: (preference.compliance_metadata || {}).merge(provenance)
      )
      preference
    end
  rescue StandardError => e
    Rails.logger.error(
      "[PartnerMarketingConsent] could not record consent for #{recipient.class.name}##{recipient&.id}: " \
      "#{e.class}: #{e.message}"
    )
    []
  end

  private

  def provenance
    {
      'source' => 'partner_api',
      'api_key_id' => @api_key&.id,
      'api_key_name' => @api_key&.name,
      'consent_text' => value('marketing_consent_text').presence,
      'consent_version' => value('marketing_consent_version').presence,
      'page_url' => value('marketing_consent_page_url').presence,
      'consented_at' => consented_at.iso8601
    }
  end

  def consented_at
    raw = value('marketing_consent_at')
    return Time.current if raw.blank?

    parsed = Time.zone.parse(raw.to_s)
    # A time in the future is a clock or format mistake, not a consent.
    parsed && parsed <= 5.minutes.from_now ? parsed : Time.current
  rescue ArgumentError
    Time.current
  end

  def value(key)
    v = @params[key]
    v.is_a?(String) || v.is_a?(TrueClass) || v.is_a?(FalseClass) || v.is_a?(Numeric) ? v.to_s : nil
  end
end

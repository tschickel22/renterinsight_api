# == Schema Information
#
# Table name: company_domains
#
#  id                            :bigint           not null, primary key
#  company_id                    :bigint           not null
#  website_id                    :bigint
#  hostname                      :string           not null
#  domain_root                   :string
#  cloudflare_custom_hostname_id :string
#  verification_status           :string
#  verification_records          :jsonb
#  ssl_status                    :string
#  ssl_issued_at                 :datetime
#  ssl_expires_at                :datetime
#  cname_target                  :string
#  dns_checked_at                :datetime
#  dns_error                     :string
#  active                        :boolean          default(FALSE)
#  activated_at                  :datetime
#  deactivated_at                :datetime
#  force_ssl                     :boolean          default(TRUE)
#  force_www                     :boolean          default(FALSE)
#  redirect_type                 :string
#  created_at                    :datetime         not null
#  updated_at                    :datetime         not null

class CompanyDomain < ApplicationRecord
  belongs_to :company
  belongs_to :website, optional: true
  
  # Validations
  validates :hostname, presence: true, uniqueness: true
  validates :hostname, format: { 
    with: /\A[a-z0-9]+([\-\.]{1}[a-z0-9]+)*\.[a-z]{2,}\z/i,
    message: 'must be a valid domain name'
  }
  # verification_status and ssl_status hold whatever Cloudflare reports, deliberately
  # unvalidated. They are a third party's vocabulary, not ours, and it is far larger than it
  # looks: SSL alone can be initializing, pending_validation, pending_issuance,
  # pending_deployment, staging_deployment, holding_deployment, several *_timed_out values
  # and more, and Cloudflare adds to the list over time.
  #
  # These used to be validated against four values each. A successful provisioning then
  # failed on our own validation, leaving the hostname live in Cloudflare and the record
  # half-written, so the retry reported the domain as already registered. Rejecting a status
  # a vendor legitimately returned buys nothing: the code that cares compares against
  # 'active' and treats everything else as not ready.
  validates :redirect_type, inclusion: {
    in: %w[www_to_non_www non_www_to_www none],
    allow_nil: true
  }
  
  # Scopes
  scope :active, -> { where(active: true) }
  scope :pending_verification, -> { where(verification_status: 'pending') }
  scope :verified, -> { where(verification_status: 'active') }
  scope :ssl_active, -> { where(ssl_status: 'active') }

  # Email sending
  scope :email_enabled, -> { where(email_enabled: true) }
  scope :email_verified, -> { email_enabled.where.not(email_verified_at: nil) }
  scope :email_pending, -> { email_enabled.where(email_verified_at: nil) }
  
  # Callbacks
  # Normalize first, so the root is taken from the cleaned hostname ("example.com", not "example.com/").
  before_validation :normalize_hostname
  before_validation :extract_domain_root
  
  # Status checks
  def pending?
    verification_status == 'pending'
  end
  
  def verified?
    verification_status == 'active'
  end
  
  def ssl_active?
    ssl_status == 'active'
  end
  
  def ready_for_use?
    verified? && ssl_active? && active
  end
  
  # Domain utilities
  def full_url
    "https://#{hostname}"
  end
  
  def display_name
    hostname
  end
  
  # Activation
  def activate!
    update!(
      active: true,
      activated_at: Time.current,
      deactivated_at: nil
    )
  end
  
  def deactivate!
    update!(
      active: false,
      deactivated_at: Time.current
    )
  end
  
  # DNS verification
  def requires_dns_verification?
    pending? && verification_records.present?
  end
  
  # verification_records holds two kinds. Ownership ('_cf-custom-hostname') is issued once,
  # at creation. Certificate TXT records ('_acme-challenge', kind 'certificate') exist only
  # under TXT validation and are replaced on every refresh, because Cloudflare reissues them.
  def ownership_records
    Array(verification_records).reject { |r| r['kind'] == 'certificate' }
  end

  def certificate_records
    Array(verification_records).select { |r| r['kind'] == 'certificate' }
  end

  # True once the hostname's CNAME, read from the zone's own name server (a recursive
  # resolver can hold the old answer for the registrar's full TTL), points at cname_target.
  # Shared by Check DNS and the status refresher so they agree on when TXT certificate
  # validation is no longer needed.
  def cname_points_here?
    return @cname_points_here if defined?(@cname_points_here)

    target = cname_target.to_s.chomp('.')
    @cname_points_here =
      target.present? &&
      Dns::Lookup.cname(hostname, zone: domain_root)
                 .any? { |value| value.to_s.chomp('.').casecmp?(target) }
  rescue StandardError => e
    Rails.logger.warn("[CompanyDomain] CNAME check failed for #{hostname}: #{e.message}")
    @cname_points_here = false
  end

  def dns_records_for_display
    return [] unless verification_records.present?

    ownership_records.map do |record|
      {
        type: record['type'],
        name: record['name'] || hostname,
        value: record['value'],
        ttl: record['ttl'] || 3600
      }
    end
  end

  # Everything a tenant has to publish for the website to work: Cloudflare's ownership
  # records, plus the CNAME that actually routes traffic.
  #
  # The CNAME is the one that matters and the one Cloudflare never mentions. Showing only
  # the ownership record produced a domain that verified ownership, reported success at
  # every step, and then sat forever without a certificate, because nothing pointed at us.
  def web_dns_records
    # Ownership records only while ownership is still outstanding. Cloudflare reissues a
    # fresh token every time a hostname is created, so once it has verified, the token on
    # file is stale: showing it asks a tenant to publish something nobody will ever check
    # and makes a working domain read as unfinished.
    #
    # It is genuinely required beforehand, though. Measured on a real hostname: created
    # before its CNAME existed, HTTP returned 409 and no certificate issued until the record
    # was published. Created after the CNAME was already live, Cloudflare validated over
    # HTTP and never needed it. Both observations were real, in different orders.
    records = verified? ? [] : dns_records_for_display.map do |r|
      r.merge(
        purpose: 'Proves you control this domain. Not needed if your domain already points ' \
                 'at us before you add it here.',
        required: true
      )
    end

    # Under TXT validation, published while the dealer's old site is still live, so the
    # certificate exists before anyone is sent to us.
    #
    # Once the CNAME already points here that reason is gone: the status refresher moves the
    # certificate to HTTP validation, which needs no records. Demanding them anyway made
    # Check DNS fail on every domain set up CNAME first (www.jamesapts.com, 2026-12-02), so
    # they are shown as optional instead of gating.
    certificate_pending = !ssl_active? && certificate_records.any?
    if certificate_pending
      cert_optional = cname_points_here?
      certificate_records.each do |r|
        records << {
          type: 'TXT', name: r['name'], value: r['value'], ttl: r['ttl'] || 600,
          purpose: if cert_optional
                     'Not needed: your domain already points at us, so the certificate is ' \
                       'checked over the web instead.'
                   else
                     'Lets the certificate be issued while your current site is still up. ' \
                       'Publish both now.'
                   end,
          required: !cert_optional
        }
      end
      certificate_pending = !cert_optional
    end

    if cname_target.present?
      records << {
        type: 'CNAME',
        name: hostname,
        value: cname_target,
        ttl: 600,
        purpose: if certificate_pending
                   'Change this last, once the certificate shows as issued. Your site moves ' \
                   'to us when it changes, and the certificate will already be in place.'
                 else
                   'Points your domain at us. Without this the site never loads and the ' \
                     'certificate cannot be issued.'
                 end,
        switch_last: certificate_pending,
        required: true
      }
    end

    records
  end
  
  # ==================== EMAIL SENDING ====================

  # True only when SES itself reports DKIM success. Never inferred from our own DNS
  # lookups: the old companies.email_domain path called a domain verified whenever any SPF
  # and any DMARC record resolved, which reported success for domains configured entirely
  # for someone else.
  def email_verified?
    email_enabled? && email_verified_at.present?
  end

  def email_pending?
    email_enabled? && email_verified_at.nil?
  end

  # The domain SES signs for. The website lives on www, but mail goes out as
  # info@example.com, and an SES identity for www.example.com can only sign for addresses
  # at www.example.com. Keystead (2026-11-19) turned sending on for their www domain, got an
  # identity no From address could use, and DKIM records written for the wrong zone.
  def email_domain
    hostname.to_s.delete_prefix('www.')
  end

  # The records a tenant publishes to let us sign as them. Three DKIM CNAMEs from SES,
  # plus the MAIL FROM MX and SPF pair that make SPF align with the From header instead of
  # falling through to amazonses.com.
  def email_dns_records
    return [] unless email_enabled?

    records = Array(ses_dkim_tokens).map do |token|
      {
        type: 'CNAME',
        name: "#{token}._domainkey.#{email_domain}",
        host: relative_host("#{token}._domainkey.#{email_domain}"),
        value: "#{token}.dkim.amazonses.com",
        ttl: 1800,
        purpose: 'DKIM signature. Required before any mail can be sent from this domain.',
        required: true
      }
    end

    if ses_mail_from_domain.present?
      records << {
        type: 'MX',
        name: ses_mail_from_domain,
        host: relative_host(ses_mail_from_domain),
        value: "feedback-smtp.#{ses_region}.amazonses.com",
        priority: 10,
        ttl: 1800,
        purpose: 'Routes bounce and complaint reports back to us.',
        required: false
      }
      records << {
        type: 'TXT',
        name: ses_mail_from_domain,
        host: relative_host(ses_mail_from_domain),
        value: 'v=spf1 include:amazonses.com ~all',
        ttl: 1800,
        purpose: 'SPF alignment for the bounce domain.',
        required: false
      }
    end

    records
  end

  # The bare domain a visitor might type instead of this hostname.
  #
  # Publishing a www hostname leaves the bare domain wherever it already pointed, usually a
  # registrar parking page. That is not a DNS record we can hand over: a CNAME is illegal at
  # a zone apex, which is why the site is on www at all. It is a forwarding setting at the
  # registrar, so it needs saying separately or a dealer reasonably concludes their domain
  # is broken.
  def apex_needing_forwarding
    return nil unless hostname.to_s.start_with?('www.')

    hostname.delete_prefix('www.')
  end

  # Human-facing summary of where verification stands, for the settings screen.
  def email_status
    return 'disabled' unless email_enabled?
    return 'failed'   if ses_error.present? && email_verified_at.nil?
    return 'verified' if email_verified_at.present?

    'pending'
  end

  private

  # Relative to domain_root, the zone the tenant edits at their DNS provider. Relative to the
  # hostname, a www domain's records were shown as "token._domainkey", which lands on the
  # root zone and never matched what SES was looking for.
  #
  # Nearly every DNS provider treats the host field as relative to the zone, so pasting the
  # fully qualified name creates token._domainkey.example.com.example.com and the record
  # never verifies. Both spellings are exposed so the UI can show whichever the tenant's
  # provider actually wants.
  def relative_host(fqdn)
    zone = domain_root.presence || email_domain
    return '@' if fqdn.to_s == zone

    fqdn.to_s.delete_suffix(".#{zone}")
  end

  def ses_region
    Ses::Region.current
  end

  def extract_domain_root
    return if hostname.blank?
    
    # Extract root domain (e.g., example.com from www.example.com)
    parts = hostname.split('.')
    if parts.length >= 2
      self.domain_root = parts[-2..-1].join('.')
    else
      self.domain_root = hostname
    end
  end
  
  def normalize_hostname
    return if hostname.blank?

    self.hostname = self.class.normalize_hostname(hostname)
  end

  # What a person pastes from their browser bar ("https://www.example.com/", "Example.com/about")
  # reduced to the bare hostname. The controller calls this too: it used to hand the raw text
  # to Cloudflare, which rejects a trailing slash as an invalid custom hostname.
  def self.normalize_hostname(raw)
    raw.to_s.strip.downcase
       .sub(%r{\A[a-z][a-z0-9+.\-]*://}, '')
       .split(%r{[/?#]}, 2).first.to_s
       .sub(/:\d+\z/, '')
       .chomp('.')
       .strip
  end
end

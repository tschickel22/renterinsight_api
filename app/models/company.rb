# frozen_string_literal: true

class Company < ApplicationRecord
  include QuickbooksIntegration
  
  has_many :accounts, dependent: :destroy
  has_many :workflow_rules, dependent: :destroy
  has_many :workflow_runs, dependent: :destroy
  has_many :workflow_events, dependent: :destroy
  has_many :workflow_approvals, dependent: :destroy
  has_many :workflow_inbound_triggers, dependent: :destroy
  has_many :workflow_ai_generations, dependent: :destroy
  has_many :reports, dependent: :destroy
  has_many :contacts, dependent: :destroy
  has_many :deals, dependent: :destroy
  has_many :lenders, dependent: :destroy
  has_many :intake_forms, dependent: :destroy
  has_many :custom_fields, dependent: :destroy
  has_many :custom_field_migrations, dependent: :destroy
  has_many :page_layouts, dependent: :destroy
  has_many :field_option_overrides, dependent: :destroy
  has_many :leads, dependent: :destroy
  has_many :conversations, dependent: :destroy
  has_many :assistant_questions, dependent: :destroy
  has_many :outreach_content_items, dependent: :destroy
  # Named outright: Rails would otherwise read "waves" as the plural of "wafe".
  has_many :outreach_waves, class_name: 'OutreachWave', inverse_of: :company, dependent: :destroy
  has_many :vehicles, dependent: :destroy
  has_many :dealer_catalog_subscriptions, dependent: :destroy
  # The factories a platform admin gave this dealer for TrueBuild (backlog E64).
  has_many :dealer_factories, dependent: :destroy
  # Their onboarding checklist (backlog E97).
  has_many :onboarding_items, dependent: :destroy
  has_many :onboarding_events, dependent: :delete_all
  has_many :onboarding_followers, dependent: :delete_all
  has_many :vehicle_invoices, dependent: :destroy
  has_many :package_templates, dependent: :destroy
  has_many :inventory_packages, through: :vehicles
  has_many :listings, dependent: :destroy
  has_many :syndication_partners, dependent: :destroy
  has_many :land_parcels, dependent: :destroy
  has_many :land_home_packages, dependent: :destroy
  has_many :service_tickets, dependent: :destroy
  has_many :service_ticket_issues, dependent: :destroy
  has_many :service_issue_templates, dependent: :destroy
  has_many :users, dependent: :destroy
  has_many :quotes, dependent: :destroy
  has_many :brochures, dependent: :destroy
  has_many :templates, dependent: :destroy
  has_many :locations, dependent: :destroy
  has_many :bank_accounts, dependent: :destroy
  has_many :invitations, dependent: :destroy  # Tenant owner invitations
  
  # Commission Engine Associations
  has_many :commission_rules, dependent: :destroy
  has_many :commissions, dependent: :destroy
  has_many :commission_components, dependent: :destroy
  has_many :commission_plans, dependent: :destroy
  has_many :commission_payments, dependent: :destroy
  has_many :commission_adjustments, dependent: :destroy
  has_many :sources, dependent: :destroy
  has_many :lead_statuses, dependent: :destroy
  has_many :tags, dependent: :destroy
  has_many :facebook_integrations, dependent: :destroy
  has_many :social_accounts, dependent: :destroy
  has_many :social_posts, dependent: :destroy
  has_many :social_post_schedules, dependent: :destroy
  has_many :ad_campaigns, dependent: :destroy
  has_many :social_comments, dependent: :destroy

  # Deal Desk
  has_many :deal_desk_scenarios, dependent: :destroy
  has_many :lender_programs, dependent: :destroy
  has_many :fee_templates, dependent: :destroy
  has_many :fni_products, dependent: :destroy
  has_many :company_allowance_defaults, dependent: :destroy

  # Email Campaigns
  has_many :campaigns, dependent: :destroy
  has_many :campaign_suppressions, dependent: :destroy
  has_many :campaign_templates, dependent: :destroy
  has_many :campaign_ai_generations, dependent: :destroy
  has_many :audiences, dependent: :destroy
  has_many :audience_ai_generations, dependent: :destroy
  has_many :location_email_connections, dependent: :destroy
  has_one  :company_email_connection, dependent: :destroy
  has_many :territories, dependent: :destroy

  # Champion Integrations
  has_many :champion_lead_feed_configs, dependent: :destroy
  has_many :nurture_sequences, dependent: :destroy
  has_many :nurture_enrollments, dependent: :destroy
  has_many :tracked_links, dependent: :destroy
  
  # Finance Module Associations
  has_many :payment_methods, dependent: :destroy
  has_many :payments, dependent: :destroy
  has_many :loans, dependent: :destroy
  has_many :invoices, dependent: :destroy
  has_many :draw_schedule_templates, dependent: :destroy
  has_many :invoice_terms_templates, dependent: :destroy
  has_many :invoice_notes_templates, dependent: :destroy

  # Accounting Module Associations
  has_many :chart_of_accounts, dependent: :destroy
  has_many :tax_codes, dependent: :destroy
  has_many :credit_memos, dependent: :destroy
  has_many :journal_entries, dependent: :destroy
  has_many :budgets, dependent: :destroy
  has_many :budget_lines, through: :budgets
  has_many :fiscal_periods, dependent: :destroy
  has_many :account_links, dependent: :destroy
  has_many :recurring_journal_entries, dependent: :destroy
  has_one  :accounting_settings, dependent: :destroy

  # Banking & Reconciliation Associations
  has_many :bank_transactions, dependent: :destroy
  has_many :bank_rules, dependent: :destroy
  has_many :bank_reconciliations, dependent: :destroy
  has_many :recurring_bills, dependent: :destroy
  has_many :printed_checks, dependent: :destroy
  has_many :bills, dependent: :destroy
  has_many :bill_payments, dependent: :destroy
  has_many :cash_receipts, dependent: :destroy
  has_one  :quickbooks_connection, dependent: :destroy
  has_many :quickbooks_entity_mappings, dependent: :destroy
  has_many :accounting_imports, dependent: :destroy
  
  # Notifications
  has_many :notifications, dependent: :destroy

  # Tasks Module
  has_many :tasks, dependent: :destroy

  # Project Management Module
  has_many :projects, dependent: :destroy
  has_many :project_templates, dependent: :destroy
  has_many :project_phases, dependent: :destroy
  has_many :project_tasks, dependent: :destroy
  has_many :project_cost_items, dependent: :destroy
  has_many :project_bid_requests, dependent: :destroy
  has_many :project_bids
  has_many :review_items, dependent: :delete_all
  has_many :project_material_usages, dependent: :destroy
  has_many :project_documents, dependent: :destroy

  # Vendors (unified contractors + suppliers)
  has_many :vendors, dependent: :destroy
  has_many :vendor_contacts
  has_many :contractors  # alias subclass of Vendor scoped to vendor_type='contractor'
  has_many :contractor_assignments, dependent: :destroy

  # Warranty & Service Module Associations
  has_many :company_manufacturers, dependent: :destroy
  has_many :manufacturers, through: :company_manufacturers
  has_many :warranty_claims, dependent: :destroy
  has_many :manufacturer_ar_transactions, dependent: :destroy
  has_many :manufacturer_ar_payments, dependent: :destroy
  
  # Champion IMS Feed Integration
  has_many :champion_ims_retailers, dependent: :destroy
  
  # Parts & Inventory Module Associations
  has_many :part_categories, dependent: :destroy
  has_many :parts, dependent: :destroy
  has_many :suppliers  # alias subclass of Vendor scoped to vendor_type='supplier'
  has_many :purchase_orders, dependent: :destroy
  has_many :inventory_transactions, dependent: :destroy
  has_many :stock_balances, dependent: :destroy
  has_many :reorder_rules, dependent: :destroy
  # Configurator Associations

  # TrueBuild: this dealer's layer over the platform catalog
  has_many :dealer_catalog_terms, dependent: :destroy
  has_one :storewide_sale, dependent: :destroy
  has_many :dealer_markup_rules, dependent: :destroy
  has_many :dealer_surcharge_rules, dependent: :destroy
  has_many :dealer_price_book_adoptions, dependent: :destroy
  has_many :truebuild_designs, dependent: :destroy
  has_many :deal_home_builds, dependent: :destroy
  has_many :catalog_price_requests, dependent: :destroy
  # Before dealer_colors: a request holds its option (foreign key).
  has_many :catalog_option_requests, dependent: :destroy
  # The dealer's own colors (backlog E85), seen by no other dealer.
  has_many :dealer_colors, class_name: 'CatalogOption', dependent: :destroy
  has_many :truebuild_addons, dependent: :destroy

  # Website Builder Associations
  has_many :websites, dependent: :destroy
  # NOTE: :sites and :site_media associations removed — no Site/SiteMedia model
  # or table exists; they were dead declarations that aborted company.destroy.
  has_many :website_media, class_name: 'WebsiteMedia', dependent: :destroy  # Media for websites
  has_many :company_domains, dependent: :destroy
  # Partner API Associations
  has_many :api_keys, dependent: :destroy
  has_many :phone_call_logs, dependent: :delete_all
  has_many :webhook_endpoints, dependent: :destroy
  # RBAC System Associations
  has_many :roles, dependent: :destroy
  has_many :company_hidden_roles, dependent: :destroy
  has_many :hidden_roles, through: :company_hidden_roles, source: :role
  
  # Twilio SMS Provisioning
  # The number the company sends from. A receive-only number (see
  # TwilioAccount.sending) is still one of twilio_accounts, never this.
  has_one :twilio_account, -> { where(TwilioAccount::RECEIVE_ONLY_SQL).order(:id) }, dependent: :destroy
  has_many :twilio_accounts, dependent: :destroy

  # Agreement & E-Sign Module
  has_many :agreement_categories, dependent: :destroy
  has_many :agreement_templates, dependent: :destroy
  has_many :agreements, dependent: :destroy

  # Subscription System Associations
  has_one :tenant_subscription, dependent: :destroy
  has_many :tenant_module_overrides, dependent: :destroy
  
  # QuickBooks Integration Associations
  has_many :quickbooks_field_mappings, dependent: :destroy
  has_many :quickbooks_sync_logs, dependent: :destroy
  has_many :activity_logs, dependent: :destroy

  # Enums
  enum :quickbooks_scope, { company: 'company', location: 'location' }, prefix: true, default: :company
  
  # Public Inventory Settings (JSONB store)
  store_accessor :public_inventory_settings,
    :public_inventory_enabled,        # boolean - enable/disable public inventory
    :public_statuses,                 # array - which statuses to show publicly (e.g., ['available', 'on_order'])
    :show_pricing,                    # boolean - show prices on public listings
    :show_contact_button,             # boolean - show "Request Info" button
    :contact_button_text,             # string - custom button text
    :require_approval,                # boolean - admin must approve each public listing
    :items_per_page,                  # integer - pagination (default 12)
    :default_layout,                  # string - 'grid' or 'list'
    :show_filters                     # boolean - show filter sidebar
  
  # Callbacks
  after_create :assign_account_number
  after_create :create_default_location
  after_create :ensure_corporate_location
  after_create :seed_default_project_templates
  # MH-only: chart of accounts, Deal Desk sample config, and Max Advance allowance
  # defaults. Gated on industry == 'manufactured_housing' inside the method so RV/other
  # industries are skipped. Each sub-seed is individually rescued so one failure never
  # blocks company creation.
  after_create :seed_mh_finance_defaults
  # Without a form there is no destination for an inventory ad to land on, so
  # the Meta feed carries no link and Meta rejects every home.
  after_create :seed_default_intake_form
  after_create :seed_invitation_templates
  # The 2026-06-29 migration seeded the companies that existed then; nothing
  # seeded one since, so newer tenants had no lead statuses at all.
  after_create :seed_default_lead_statuses
  after_save :seed_installer_role, if: -> { saved_change_to_industry? && industry == 'installer' }
  before_create :generate_public_inventory_token
  before_create :set_default_public_inventory_settings
  # The accounting subsystem is a web of cross-referencing FKs (and a circular
  # chart_of_accounts <-> bank_accounts link, plus journal_entry_lines ->
  # chart_of_accounts marked restrict_with_error). The default
  # association-declaration order cannot satisfy those constraints, so tenant
  # deletion fails with a PG::ForeignKeyViolation. Tear the accounting tables
  # down explicitly, in FK-safe order, BEFORE the rest of the dependent: :destroy
  # cascade runs. prepend: true guarantees this fires first.
  before_destroy :purge_accounting_subsystem!, prepend: true
  
  # Validations for tenant fields
  validates :subdomain, 
            uniqueness: { case_sensitive: false, allow_nil: true },
            format: { with: /\A[a-z0-9]([a-z0-9\-]{0,61}[a-z0-9])?\z/, allow_nil: true, 
                     message: "must be 1-63 characters, alphanumeric with dashes" },
            length: { minimum: 1, maximum: 63, allow_nil: true }
  
  validates :custom_domain,
            uniqueness: { case_sensitive: false, allow_nil: true },
            format: { with: /\A[a-z0-9]+([\-\.]{1}[a-z0-9]+)*\.[a-z]{2,}\z/i, allow_nil: true,
                     message: "must be a valid domain format" }
  
  validates :status, inclusion: { in: %w[active trial suspended cancelled], allow_nil: true }
  validates :subscription_tier, inclusion: { in: %w[free starter professional enterprise], allow_nil: true }

  # Industry classification — drives label defaults and module visibility
  INDUSTRIES = %w[manufactured_housing installer rv property_management storage saas].freeze
  INDUSTRY_OPTIONS = {
    'manufactured_housing' => 'Manufactured Housing',
    'installer'            => 'Home Installer',
    'rv'                   => 'RV Dealer',
    'property_management'  => 'Property Management',
    'storage'              => 'Storage',
    'saas'                 => 'SaaS / Software'
  }.freeze
  validates :industry, inclusion: { in: INDUSTRIES }

  # Meta "special ad categories" — the regulated verticals that lose detailed
  # targeting and get minimum-radius rules. Only these five exist; vehicle sales
  # (RV, auto) are ordinary ads, so they map to no category. Declaring HOUSING
  # when it doesn't apply needlessly cripples targeting; omitting it when it does
  # apply is a fair-housing problem — hence a per-ad choice, suggested not forced.
  SPECIAL_AD_CATEGORIES = {
    'HOUSING'                    => 'Housing (homes for sale or rent)',
    'EMPLOYMENT'                 => 'Employment (jobs, recruiting)',
    'CREDIT'                     => 'Credit (loans, financing offers)',
    'FINANCIAL_PRODUCTS_SERVICES' => 'Financial products & services',
    'ISSUES_ELECTIONS_POLITICS'  => 'Social issues, elections or politics'
  }.freeze

  # What we default the Ad Builder to for this tenant. Selling or renting homes
  # is housing; everything else starts at none and the user can opt in.
  SUGGESTED_AD_CATEGORY_BY_INDUSTRY = {
    'manufactured_housing' => 'HOUSING',
    'property_management'  => 'HOUSING'
  }.freeze

  def suggested_special_ad_category
    SUGGESTED_AD_CATEGORY_BY_INDUSTRY[industry]
  end

  # SMS Provisioning Mode
  SMS_PROVISIONING_MODES = %w[platform dedicated disabled].freeze
  validates :sms_provisioning_mode, inclusion: { in: SMS_PROVISIONING_MODES }, allow_nil: false
  
  def sms_enabled?
    sms_provisioning_mode != 'disabled'
  end
  
  def sms_dedicated?
    sms_provisioning_mode == 'dedicated'
  end
  
  def sms_platform?
    sms_provisioning_mode == 'platform'
  end

  # Daily ceilings on CAMPAIGN traffic through our shared provider accounts.
  # nil means "whatever the platform default is", so raising that default later
  # reaches every tenant who never had an opinion. See Messaging::TenantSendCap
  # for what is and is not counted; transactional mail and texts never are.
  def effective_daily_campaign_email_cap
    daily_campaign_email_cap || Messaging::TenantSendCap::DEFAULT_EMAIL_CAP
  end

  def effective_daily_campaign_sms_cap
    daily_campaign_sms_cap || Messaging::TenantSendCap::DEFAULT_SMS_CAP
  end

  # Monthly allowances (EmailCapService, SmsCapService). 0 means unlimited; a
  # negative number would read as unlimited too, so it is refused rather than
  # silently lifting the cap.
  validates :email_monthly_limit, :sms_monthly_limit,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  # Fiscal year validation (1-12 for January-December)
  validates :fiscal_year_start_month, 
            inclusion: { in: 1..12 }, 
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 12 },
            allow_nil: false
  
  # Scopes
  scope :active, -> { where(status: 'active') }
  scope :trial, -> { where(status: 'trial') }
  scope :trial_expiring_soon, -> { where(status: 'trial').where('trial_ends_at <= ?', 7.days.from_now) }
  
  # QuickBooks scopes
  scope :with_quickbooks_enabled, -> { where("quickbooks_realm_id IS NOT NULL AND (quickbooks_settings->>'enabled')::boolean = true") }
  scope :with_expired_quickbooks_tokens, -> { where('quickbooks_token_expires_at < ?', Time.current) }
  
  # Domain verification methods
  def domain_verified?
    domain_verified_at.present?
  rescue
    false
  end
  
  def email_domain_verified?
    email_domain_verified_at.present?
  rescue
    false
  end
  
  def generate_domain_verification_token
    self.domain_verification_token = SecureRandom.hex(32)
    save
  rescue => e
    Rails.logger.error "Error generating domain token for Company #{id}: #{e.message}"
    false
  end
  
  # TXT record prefix a tenant publishes to prove they control a custom domain.
  # Derived from the brand kernel so a rebrand is a data change, not a code sweep.
  def self.domain_verification_prefix
    root = Brand.current.subdomain_root.to_s.split('.').first
    root = Brand.current.short_name.to_s.parameterize if root.blank?
    "#{root.presence || 'platform'}-verification"
  end

  # Check if domain verification TXT record exists
  def check_domain_verification
    return { success: false, error: 'No custom domain configured' } if custom_domain.blank?
    return { success: false, error: 'No verification token generated' } if domain_verification_token.blank?
    
    require 'resolv'
    
    begin
      resolver = Resolv::DNS.new
      txt_records = resolver.getresources(custom_domain, Resolv::DNS::Resource::IN::TXT)
      
      if txt_records.empty?
        return { 
          success: false, 
          error: 'No TXT records found for domain',
          details: 'Add TXT record to your DNS settings'
        }
      end
      
      # Look for our verification token in TXT records
      expected_value = "#{self.class.domain_verification_prefix}=#{domain_verification_token}"
      found = txt_records.any? { |record| record.data == expected_value }
      
      if found
        { success: true, message: 'Domain verification record found' }
      else
        { 
          success: false, 
          error: 'Verification token not found in TXT records',
          expected: expected_value,
          found: txt_records.map(&:data)
        }
      end
    rescue Resolv::ResolvError => e
      { success: false, error: "DNS lookup failed: #{e.message}" }
    rescue => e
      Rails.logger.error "Domain verification check error for Company #{id}: #{e.message}"
      { success: false, error: "Verification failed: #{e.message}" }
    end
  end
  
  # Verify domain by checking DNS TXT record
  def verify_domain!
    verification_result = check_domain_verification
    
    if verification_result[:success]
      update!(domain_verified_at: Time.current)
      { success: true, message: 'Domain verified successfully' }
    else
      { success: false, error: verification_result[:error], details: verification_result }
    end
  rescue => e
    Rails.logger.error "Error verifying domain for Company #{id}: #{e.message}"
    { success: false, error: e.message }
  end
  
  # Email sending domains live on CompanyDomain, verified against SES DKIM rather than
  # against "some SPF record exists". The old check_email_dns_records / verify_email_domain!
  # pair reported a domain verified whenever any SPF and any DMARC record resolved, even
  # when both pointed at an unrelated provider. Removed deliberately.

  # Get domain for routing (prefer custom domain over subdomain)
  def primary_domain
    custom_domain.presence || subdomain_with_base_domain
  end
  
  def subdomain_with_base_domain
    return nil unless subdomain.present?
    # site_host_root, not subdomain_root — this names a host a visitor is
    # expected to reach, and only the site host zone carries a wildcard.
    base_domain = Rails.application.credentials.dig(:domain, :base) || Brand.current.site_host_root
    "#{subdomain}.#{base_domain}"
  end
  
  # Full URL for subdomain access
  def subdomain_url
    domain = subdomain_with_base_domain
    return nil unless domain.present?
    
    protocol = Rails.env.production? ? 'https' : 'https'
    "#{protocol}://#{domain}"
  end
  
  # Check if this company should receive traffic for the given host
  def matches_host?(host)
    return false if host.blank?
    
    # Normalize host (remove port if present)
    normalized_host = host.split(':').first.downcase
    
    # Check custom domain
    return true if custom_domain.present? && custom_domain.downcase == normalized_host
    
    # Check subdomain
    return true if subdomain.present? && subdomain_with_base_domain&.downcase == normalized_host
    
    false
  end
  
  # Tenant status checks
  def active?
    status == 'active'
  end
  
  def trial?
    status == 'trial'
  end
  
  def trial_expired?
    trial? && trial_ends_at.present? && trial_ends_at < Time.current
  end
  
  def suspended?
    status == 'suspended'
  end
  
  def cancelled?
    status == 'cancelled'
  end

  # Whether staff of this company may still use the DMS.
  #
  # Suspending or cancelling a company used to set this flag and nothing else:
  # Company#suspended? was defined and never called anywhere, so every login
  # check read User#suspended? instead. Measured in production , a company
  # suspended at 16:42 had three of its people authenticating normally 90
  # seconds later.
  #
  # Deliberately covers cancelled as well as suspended. Both mean the account is
  # no longer entitled to the product, and leaving cancelled open would reopen
  # the same hole under a different name.
  #
  # Staff access ONLY. Their public website, inventory embed and intake forms
  # are served by controllers that never establish a company scope, and taking a
  # live dealer's site down is a far larger and more customer-visible act than
  # locking staff out of the back office. It should be a separate, deliberate
  # decision, not a side effect of a billing flag.
  def access_blocked?
    suspended? || cancelled?
  end
  
  # Settings helpers
  # The Company Settings UI (CompanySettingsController) persists operational settings under
  # the 'operational_settings' key. Prefer that; fall back to the legacy 'operational' key
  # for any older data. (Previously this read only 'operational', which the UI never writes,
  # so it returned {} for every UI-configured company.)
  def operational_settings
    @operational_settings ||= Setting.get('Company', id, 'operational_settings').presence ||
                              Setting.get('Company', id, 'operational') ||
                              {}
  end

  # Timezone used for campaign send-window scheduling (Messaging::SendWindowCalculator).
  # Stored as an IANA name (e.g. "America/Denver"), which ActiveSupport#in_time_zone accepts.
  # Falls back to Eastern when unset.
  def time_zone
    operational_settings['timezone'].presence || 'America/New_York'
  end

  # The dealer's calendar day, for dates set outside a signed-in dealer
  # request (contractor portal, installer links, jobs), where the server is UTC.
  def today
    zone = ActiveSupport::TimeZone[time_zone] || Time.zone
    Time.current.in_time_zone(zone).to_date
  end

  # --- Inventory sharing groups -------------------------------------------
  # Two locations under the same dealer can share a physical lot and sell
  # each other's inventory. A "sharing group" is the unit of cross-location
  # visibility — any location in a group sees inventory from every other
  # location in that group, in dropdowns, lists, stats, exports, and
  # single-vehicle fetches.
  #
  # Stored as one Setting key on the Company so a single read serves every
  # vehicle query in the request:
  #   [{ "id" => "grp_<rand>", "name" => "Lafayette Lots",
  #      "location_ids" => [77, 92] }, ...]
  def inventory_sharing_groups
    @inventory_sharing_groups ||= begin
      raw = Setting.get('Company', id, 'inventory_sharing_groups')
      raw.is_a?(Array) ? raw.map(&:deep_stringify_keys) : []
    end
  end

  # Expanded set of location IDs whose inventory is visible when the user has
  # `location_id` selected. Includes the location itself plus every peer in
  # any group containing it. Returns `[]` for a blank input so callers can
  # safely chain into a WHERE.
  def inventory_visible_location_ids(location_id)
    return [] if location_id.blank?
    loc_id = location_id.to_i
    peers = inventory_sharing_groups.flat_map do |g|
      ids = Array(g['location_ids']).map(&:to_i)
      ids.include?(loc_id) ? ids : []
    end
    ([loc_id] + peers).uniq
  end

  # Expand an array of location IDs into the union of every sharing-group
  # peer for each one. Used to extend RBAC's accessible_location_ids so a
  # location-tier user assigned to Evangeline can still see Homes To Geaux
  # inventory through the sharing group.
  def expand_with_inventory_peers(location_ids)
    return [] if location_ids.blank?
    base = Array(location_ids).map(&:to_i)
    (base + base.flat_map { |id| inventory_visible_location_ids(id) }).uniq
  end

  # Rewrite the sharing-group setting so `location_id` ends up grouped with
  # exactly `peer_ids` (symmetric — editing either side produces the same
  # final group). Removes the location from any pre-existing group; deletes
  # groups left with fewer than two members.
  def set_inventory_sharing_for_location!(location_id, peer_ids)
    loc_id = location_id.to_i
    peers = Array(peer_ids).map(&:to_i).reject { |id| id == loc_id || id <= 0 }.uniq

    # Remove this location from any group it currently belongs to, preserving
    # the other members. (We don't want to delete the whole group out from
    # under its other members when this location moves to a different group.)
    groups = inventory_sharing_groups.map do |g|
      members = Array(g['location_ids']).map(&:to_i) - [loc_id]
      g.merge('location_ids' => members)
    end

    if peers.any?
      members = ([loc_id] + peers).uniq
      existing = groups.find { |g| (Array(g['location_ids']).map(&:to_i) & peers).any? }
      if existing
        existing['location_ids'] = (Array(existing['location_ids']).map(&:to_i) + members).uniq
      else
        groups << {
          'id' => "grp_#{SecureRandom.hex(4)}",
          'name' => nil,
          'location_ids' => members
        }
      end
    end

    groups = groups.reject { |g| Array(g['location_ids']).map(&:to_i).uniq.size < 2 }
    Setting.set('Company', id, 'inventory_sharing_groups', groups)
    @inventory_sharing_groups = nil
    groups
  end

  # --- Pipeline stages ----------------------------------------------------
  # Single source of truth for deal pipeline stages. Used by Deal stage
  # validation and lead conversion so they never diverge from what the
  # company actually configured in Settings.
  DEFAULT_PIPELINE_STAGES = [
    { 'key' => 'prospecting',    'name' => 'Prospecting',    'order' => 0 },
    { 'key' => 'qualification',  'name' => 'Qualification',  'order' => 1 },
    { 'key' => 'needs_analysis', 'name' => 'Needs Analysis', 'order' => 2 },
    { 'key' => 'proposal',       'name' => 'Proposal',       'order' => 3 },
    { 'key' => 'negotiation',    'name' => 'Negotiation',    'order' => 4 },
    { 'key' => 'closed_won',     'name' => 'Closed Won',     'order' => 5 },
    { 'key' => 'closed_lost',    'name' => 'Closed Lost',    'order' => 6 }
  ].freeze

  # Won and lost stages the settings screen locks: they cannot be removed,
  # renamed or switched off (enforced in Api::SettingsController too).
  LOCKED_PIPELINE_STAGE_KEYS = %w[closed_won closed_lost].freeze

  # Resolved stages: the company's saved override, else the system default.
  def pipeline_stages
    saved = Setting.get('Company', id, 'pipeline_stages', nil)
    saved.is_a?(Array) && saved.any? ? saved : DEFAULT_PIPELINE_STAGES
  end

  # All defined stage keys (downcased). These are the only valid Deal stages.
  def pipeline_stage_keys
    pipeline_stages.map { |s| (s['key'] || s[:key]).to_s.downcase }.reject(&:blank?)
  end

  def valid_pipeline_stage?(stage)
    stage.present? && pipeline_stage_keys.include?(stage.to_s.downcase)
  end

  # Fallback win-probabilities for the system default stages (custom stages
  # carry their own 'probability' in the saved config).
  DEFAULT_STAGE_PROBABILITIES = {
    'prospecting' => 20, 'qualification' => 30, 'needs_analysis' => 40,
    'proposal' => 60, 'negotiation' => 80, 'closed_won' => 100, 'closed_lost' => 0
  }.freeze

  # Display name for a stage key from the saved pipeline ("negotiation" ->
  # "Negotiation"). Deals and their stage history store the key; screens show
  # the name. A key no longer in the pipeline falls back to a readable form.
  def pipeline_stage_name(stage_key)
    return nil if stage_key.blank?
    key = stage_key.to_s.downcase
    stage = pipeline_stages.find { |s| (s['key'] || s[:key]).to_s.downcase == key }
    name = stage && (stage['name'] || stage[:name]).presence
    name || key.split('_').map(&:capitalize).join(' ')
  end

  # Configured win-probability for a stage key, or nil if it can't be resolved.
  # Probability is derived from the stage (never user-entered), so Deal mirrors
  # this whenever its stage changes.
  def pipeline_stage_probability(stage_key)
    return nil if stage_key.blank?
    key = stage_key.to_s.downcase
    stage = pipeline_stages.find { |s| (s['key'] || s[:key]).to_s.downcase == key }
    if stage
      prob = stage['probability'] || stage[:probability]
      return prob.to_i unless prob.nil?
    end
    DEFAULT_STAGE_PROBABILITIES[key]
  end

  # Tenant-aware stage classification. Probability drives resolution
  # (100 = won, 0 = lost) so custom pipelines like Evangeline's 'won'/'lost'
  # keys don't silently fall through. Legacy default keys are always included
  # as a safety net for tenants that still use them or have no saved config.
  def won_stage_keys
    @won_stage_keys ||= (pipeline_stage_keys.select { |k| pipeline_stage_probability(k).to_i == 100 } | ['closed_won']).freeze
  end

  def lost_stage_keys
    @lost_stage_keys ||= (pipeline_stage_keys.select { |k| pipeline_stage_probability(k).to_i == 0 } | ['closed_lost']).freeze
  end

  def closed_deal_stage_keys
    @closed_deal_stage_keys ||= (won_stage_keys | lost_stage_keys).freeze
  end

  # The stage key to WRITE when calling Deal#mark_as_won / mark_as_lost.
  # Prefer the tenant's own custom key; fall back to the canonical legacy key
  # for tenants who kept the default.
  def default_won_stage_key
    (won_stage_keys - ['closed_won']).first || 'closed_won'
  end

  def default_lost_stage_key
    (lost_stage_keys - ['closed_lost']).first || 'closed_lost'
  end

  # Stage a freshly-converted deal should land in: the first active stage (by
  # order), falling back to the first defined stage. A stage is active unless
  # it is explicitly turned off: stages saved without the flag (legacy and
  # default configs) are active, so turning one stage ON must not make it the
  # landing stage. Always returns a key that passes Deal stage validation.
  def default_deal_stage
    ordered = pipeline_stages.sort_by { |s| (s['order'] || s[:order] || 0).to_i }
    active = ordered.find { |s| ![false, 'false'].include?(s.key?('active') ? s['active'] : s[:active]) }
    chosen = active || ordered.first
    chosen && (chosen['key'] || chosen[:key]).to_s.downcase
  end

  # --- Deal Desk settings -------------------------------------------------
  # Tunable per company (no code change). Stored in the deal_desk_settings jsonb column,
  # merged over these defaults.
  DEAL_DESK_SETTING_DEFAULTS = {
    'price_band_mode'   => 'amount',  # 'amount' (±$) or 'percent' (±%)
    'price_band_amount' => 15_000,    # ±$15k
    'price_band_pct'    => 10,        # ±10%
    'validity_days'     => 30,        # scenario validity window
    'days_on_lot_tiers' => [90, 120, 180]
  }.freeze

  def deal_desk_settings_resolved
    DEAL_DESK_SETTING_DEFAULTS.merge((deal_desk_settings || {}).compact)
  end

  def deal_desk_scenario_validity_days
    deal_desk_settings_resolved['validity_days'].to_i
  end

  def deal_desk_price_band
    s = deal_desk_settings_resolved
    { mode: s['price_band_mode'], amount: s['price_band_amount'].to_f, pct: s['price_band_pct'].to_f }
  end

  def deal_desk_days_on_lot_tiers
    Array(deal_desk_settings_resolved['days_on_lot_tiers']).map(&:to_i).sort
  end

  # Deal Desk write-back timing.
  #   'on_close' (default) — the selected scenario is written back to the deal
  #                          automatically inside the deal-close -> GL-approval pipeline,
  #                          so the GL post sees the desked figures.
  #   'on_apply'           — write-back stays manual (the apply endpoint only).
  # Stored as a Company Setting (mirrors operational_settings/branding), NOT a column. An
  # unrecognized stored value falls back to the safe 'on_close' default.
  WRITEBACK_MODES = %w[on_apply on_close].freeze

  def deal_desk_writeback_mode
    mode = Setting.get('Company', id, 'deal_desk_writeback_mode').presence || 'on_close'
    WRITEBACK_MODES.include?(mode) ? mode : 'on_close'
  end

  # Default finance APR (whole-number percent). Single source of truth for the rate
  # resolver's company-default tier. Reads loan_settings (set by the Company Settings UI),
  # falling back to the platform default. Replaces the value previously hardcoded in
  # CompanySettingsController#show_loan.
  DEFAULT_FINANCE_RATE = 8.0

  def default_finance_rate
    rate = (loan_settings || {})['default_interest_rate']
    rate.presence ? rate.to_f : DEFAULT_FINANCE_RATE
  end

  def branding_settings
    @branding_settings ||= Setting.get('Company', id, 'branding') || {}
  end
  
  def communication_settings
    @communication_settings ||= Setting.get('Company', id, 'communication') || {}
  end
  
  def integration_settings
    @integration_settings ||= Setting.get('Company', id, 'integration') || {}
  end
  
  # Branding helpers - extract logo from settings
  def logo
    branding_settings&.dig('logo')
  end

  # The public invoice page asks for it (GET /invoice/:token failed on every
  # call without it, found 2026-12-09).
  def logo_url
    logo.presence || branding_settings&.dig('logo_url').presence
  end
  
  # Use the same bank account for deposits and rent collections
  # If true, all payments go to operating account
  # If false, deposits go to deposit account, rent goes to operating account
  def use_same_bank_account_for_deposits
    operational_settings['use_same_bank_account_for_deposits'] || false
  end
  
  # Company counts (for platform admin dashboard)
  def users_count
    users.where(deleted_at: nil).count
  end
  
  # Users who take a seat against max_users. Platform staff reach every company
  # and buyers sign in to the portal, so neither uses one of the dealer's seats.
  NON_SEAT_ROLES = %w[platform_admin super_admin client].freeze

  def active_users_count
    users.where(deleted_at: nil, status: 'active')
         .where('users.role IS NULL OR users.role NOT IN (?)', NON_SEAT_ROLES)
         .count
  end
  
  def leads_count
    leads.where(is_deleted: false).count
  end
  
  def contacts_count
    contacts.where(is_deleted: false).count
  end
  
  def deals_count
    deals.where(is_deleted: false).count
  end
  
  def service_tickets_count
    service_tickets.where(is_deleted: false).count
  end
  
  def vehicles_count
    vehicles.where(is_deleted: false).count
  end
  
  def listings_count
    listings.where(is_deleted: false).count
  end
  
  def quotes_count
    quotes.where(is_deleted: false).count
  end
  
  def invoices_count
    invoices.where(is_deleted: false).count
  end
  
  def locations_count
    locations.count
  end
  
  # RBAC System Methods
  def uses_rbac_system?
    use_rbac_system == true
  end
  
  def rbac_enabled?
    uses_rbac_system?
  end
  
  # Get all available roles for this company (system roles + custom roles)
  def available_roles
    system_roles = Role.system_roles
    custom_company_roles = roles.where(is_system_role: false, is_deleted: false)
    
    # Filter out hidden roles
    hidden_role_ids = hidden_roles.pluck(:id)
    
    (system_roles + custom_company_roles).reject { |role| hidden_role_ids.include?(role.id) }
  end
  
  # Check if a specific system role is hidden for this company
  def role_hidden?(role_id)
    hidden_roles.exists?(id: role_id)
  end
  
  # Hide a system role for this company
  def hide_role!(role_id)
    role = Role.find(role_id)
    return false unless role.is_system_role?
    
    company_hidden_roles.find_or_create_by!(role: role)
    true
  rescue ActiveRecord::RecordNotFound
    false
  end
  
  # Unhide a system role for this company
  def unhide_role!(role_id)
    company_hidden_roles.where(role_id: role_id).destroy_all
    true
  end
  
  # Get role by key (handles both system and custom roles)
  def role_by_key(role_key)
    # First check system roles
    system_role = Role.find_by(role_key: role_key, is_system_role: true)
    return system_role if system_role && !role_hidden?(system_role.id)
    
    # Then check custom company roles
    roles.find_by(role_key: role_key, is_deleted: false)
  end
  
  # Payment gateway configuration
  def external_payments_enabled?
    external_payments_id.present?
  end
  
  def payment_gateway_configured?
    external_payments_enabled?
  end
  
  def seed_installer_role
    InstallerRoleSeeder.call(self)
  rescue => e
    Rails.logger.error "❌ [Company#seed_installer_role] Failed for Company #{id}: #{e.message}"
    nil
  end

  # Create default location after company creation
  def seed_default_project_templates
    ProjectTemplate.seed_defaults!(self)
    Rails.logger.info "✅ [Company#seed_default_project_templates] Seeded default project templates for Company #{id} (#{name})"
  rescue => e
    Rails.logger.error "❌ [Company#seed_default_project_templates] Failed to seed templates for Company #{id}: #{e.message}"
    nil
  end

  # MH-only finance bootstrap (chart of accounts + Max Advance allowance defaults). Runs
  # automatically for every new manufactured_housing company. Idempotent and each piece is
  # rescued independently so a failure in one never aborts company creation or the others.
  #
  # NOTE: Deal Desk sample config is intentionally NOT seeded here — it's placeholder rate
  # sheets and flips the gated module on, so it belongs in the demo-company seed only
  # (db/seeds/demo_company.rb), not on real new companies.
  #
  # This seeds ONLY per-company data. The global RBAC catalog (Resource/Action/Role
  # seed_defaults) is seeded once per environment, not here.
  # A new company starts with its own copy of the standard invitation email and
  # text, so it has templates to choose from and to change. The standard ones are
  # shared and read-only for companies. Existing companies are not touched.
  STANDARD_INVITATION_COPIES = { 'email' => 'Invitation Email', 'sms' => 'Invitation Text' }.freeze

  def seed_invitation_templates
    STANDARD_INVITATION_COPIES.each do |channel, copy_name|
      standard = CommunicationTemplate.active.platform_wide.by_type('company_user_invitation').for_channel(channel).order(:id).first
      next unless standard

      copy = standard.dup
      copy.assign_attributes(company_id: id, name: copy_name, is_default: false)
      copy.save!
    end
  rescue StandardError => e
    Rails.logger.error "[Company#seed_invitation_templates] company=#{id} failed: #{e.message}"
  end

  def seed_default_intake_form
    # Websites::DefaultLeadForm owns the shape of a basic contact form, and its
    # leadField mappings are the ones every other form uses, so a submission
    # lands on a Lead the same way. ensure_for is idempotent and returns an
    # existing general-purpose form rather than making a second one.
    Websites::DefaultLeadForm.ensure_for(self)
  rescue StandardError => e
    Rails.logger.error "[Company#seed_default_intake_form] company=#{id} failed: #{e.message}"
  end

  def seed_default_lead_statuses
    LeadStatus.ensure_for(self)
  rescue StandardError => e
    Rails.logger.error "[Company#seed_default_lead_statuses] company=#{id} failed: #{e.message}"
  end

  def seed_mh_finance_defaults
    # An installer keeps its own books (E68 step 7), so it gets the chart too.
    # The Max Advance allowances below are for selling homes, so not those.
    return unless industry.in?(%w[manufactured_housing installer])

    # 1. Chart of Accounts (idempotent MH chart).
    begin
      require Rails.root.join('db/seeds/seed_default_chart_of_accounts').to_s
      DefaultChartOfAccountsSeeder.seed(self)
      Rails.logger.info "✅ [Company#seed_mh_finance_defaults] COA seeded for Company #{id}"
    rescue => e
      Rails.logger.error "❌ [Company#seed_mh_finance_defaults] COA failed for Company #{id}: #{e.message}"
    end

    # 2. Max Advance company allowance defaults (21st Mortgage-derived). Lenders created
    #    afterward inherit these via Lender#after_create automatically.
    return nil unless industry == 'manufactured_housing'

    begin
      CompanyAllowanceDefault.seed_defaults(self)
      Rails.logger.info "✅ [Company#seed_mh_finance_defaults] Allowance defaults seeded for Company #{id}"
    rescue => e
      Rails.logger.error "❌ [Company#seed_mh_finance_defaults] Allowance defaults failed for Company #{id}: #{e.message}"
    end

    nil
  end

  def ensure_corporate_location
    Location.ensure_corporate_for(self)
  rescue => e
    Rails.logger.warn "[Company] Failed to create corporate location for company #{id}: #{e.message}"
  end

  # Assign account number derived from id (RI-00019). Runs after_create because
  # id isn't available until the row exists. update_column skips validations and
  # callbacks so it won't re-trigger this hook.
  # Deletes every accounting-module record for this company in dependency order
  # (leaf referencers first, core tables last) so a tenant can be destroyed
  # without tripping a foreign-key constraint. Uses delete_all for speed; the
  # whole thing runs inside the destroy transaction, so it is atomic with the
  # rest of the cascade. Line tables (no company_id) are scoped via their parent.
  def purge_accounting_subsystem!
    cid          = id
    bill_ids     = Bill.where(company_id: cid).select(:id)
    budget_ids   = Budget.where(company_id: cid).select(:id)
    je_ids       = JournalEntry.where(company_id: cid).select(:id)
    recon_ids    = BankReconciliation.where(company_id: cid).select(:id)

    # 1. Outermost referencers (point at bills / journal_entries / bank_accounts).
    PrintedCheck.where(company_id: cid).delete_all
    CashReceipt.where(company_id: cid).delete_all   # cash_receipt_applications cascade
    BillPayment.where(company_id: cid).delete_all
    BillLineItem.where(bill_id: bill_ids).delete_all
    Bill.where(company_id: cid).delete_all
    RecurringBill.where(company_id: cid).delete_all
    BankTransaction.where(company_id: cid).delete_all
    BankRule.where(company_id: cid).delete_all
    BankReconciliationItem.where(bank_reconciliation_id: recon_ids).delete_all
    BankReconciliation.where(company_id: cid).delete_all
    BudgetLine.where(budget_id: budget_ids).delete_all
    Budget.where(company_id: cid).delete_all
    JournalEntryLine.where(journal_entry_id: je_ids).delete_all
    JournalEntry.where(company_id: cid).delete_all
    AccountLink.where(company_id: cid).delete_all
    AccountingSettings.where(company_id: cid).delete_all
    RecurringJournalEntry.where(company_id: cid).delete_all
    FiscalPeriod.where(company_id: cid).delete_all
    AccountingImport.where(company_id: cid).delete_all

    # 2. Break the circular chart_of_accounts <-> bank_accounts reference, then
    #    drop both. Self-referential parent_id is satisfied because each table is
    #    cleared in a single statement (NO ACTION is checked at statement end).
    BankAccount.where(company_id: cid).update_all(chart_of_account_id: nil)
    ChartOfAccount.where(company_id: cid).update_all(bank_account_id: nil)
    BankAccount.where(company_id: cid).delete_all
    ChartOfAccount.where(company_id: cid).delete_all
  end

  def assign_account_number
    return if account_number.present?
    update_column(:account_number, format('RI-%05d', id))
  rescue => e
    Rails.logger.error "Failed to assign account_number for Company #{id}: #{e.message}"
  end

  def create_default_location
    Rails.logger.info "🏢 [Company#create_default_location] Creating default location for Company #{id} (#{name})"
    
    location = locations.create!(
      name: 'Main Location',
      is_default: true,
      active: true,
      timezone: 'America/New_York'  # Default timezone
    )
    
    Rails.logger.info "✅ [Company#create_default_location] Successfully created location: #{location.name} (ID: #{location.id})"
    location
  rescue => e
    Rails.logger.error "❌ [Company#create_default_location] Failed to create default location for Company #{id}: #{e.message}"
    Rails.logger.error "   Validation errors: #{e.record.errors.full_messages.join(', ')}" if e.respond_to?(:record) && e.record
    Rails.logger.error e.backtrace.first(5).join("\n")
    nil
  end
  
  # Default location
  def default_location
    locations.find_by(is_default: true) || locations.first
  end

  # Where an inbound lead lands when nothing names a location: the default
  # location, else the first active one. Never the corporate location, which is
  # usually an administrative shell no rep works, so a lead parked there is a
  # lead nobody sees.
  def inbound_lead_location
    candidates = locations.active.where(is_corporate: false)
    candidates.find_by(is_default: true) || candidates.order(:id).first
  end
  
  # Soft delete
  def soft_delete!
    update!(
      deleted_at: Time.current,
      status: 'cancelled',
      subdomain: "deleted-#{id}-#{subdomain}",
      custom_domain: nil
    )
  end
  
  def restore!
    update!(
      deleted_at: nil,
      status: 'active'
    )
  end
  
  # Search
  def self.search(query)
    return all if query.blank?
    
    where(
      'name ILIKE ? OR subdomain ILIKE ? OR custom_domain ILIKE ?',
      "%#{query}%", "%#{query}%", "%#{query}%"
    )
  end
  
  # Module Access Methods
  def module_access
    @module_access ||= ModuleAccessService.new(self)
  end
  
  def has_module?(module_key)
    module_access.has_module?(module_key)
  end
  
  def enabled_modules
    module_access.enabled_modules
  end
  
  def modules_with_status
    module_access.modules_with_status
  end
  
  # Get current subscription plan
  def current_plan
    tenant_subscription&.subscription_plan
  end
  
  def current_plan_name
    current_plan&.display_name || subscription_tier&.titleize || 'No Plan'
  end
  
  # Subscription management helpers
  # pending: seats already promised to invitations that have not been accepted.
  # A max_users of 0 or blank means no limit. The tier is deliberately ignored:
  # almost every tenant is 'enterprise', and exempting it left the number Tom
  # sets on the tenant screen meaning nothing.
  def can_add_user?(pending: 0)
    return true if max_users.nil? || max_users <= 0

    active_users_count + pending < max_users
  end

  def user_limit_message
    "#{name} has #{active_users_count} of #{max_users} users. Deactivate a user, or ask DealerTide to raise the limit."
  end
  
  def can_add_location?
    return true if subscription_tier == 'enterprise'
    return true if max_locations.nil?
    
    locations_count < max_locations
  end
  
  def remaining_user_slots
    return Float::INFINITY if max_users.nil? || max_users <= 0
    
    max_users - active_users_count
  end
  
  def remaining_location_slots
    return Float::INFINITY if subscription_tier == 'enterprise'
    return Float::INFINITY if max_locations.nil?
    
    max_locations - locations_count
  end
  
  # Fiscal Year Helper Methods
  # Returns the fiscal year for a given date
  def fiscal_year(date = Date.current)
    if date.month >= fiscal_year_start_month
      date.year
    else
      date.year - 1
    end
  end
  
  # Returns the fiscal quarter (1-4) for a given date
  def fiscal_quarter(date = Date.current)
    months_since_fy_start = (date.month - fiscal_year_start_month) % 12
    (months_since_fy_start / 3) + 1
  end
  
  # Returns start and end dates for a fiscal quarter
  # quarter: 1-4, year: fiscal year
  def fiscal_quarter_dates(quarter, year = fiscal_year)
    raise ArgumentError, "Quarter must be 1-4" unless (1..4).include?(quarter)
    
    # Calculate start month (Q1 starts at fiscal_year_start_month)
    start_month = fiscal_year_start_month + ((quarter - 1) * 3)
    
    # Adjust if start_month goes beyond December
    if start_month > 12
      start_month -= 12
      start_year = year + 1
    else
      start_year = year
    end
    
    start_date = Date.new(start_year, start_month, 1)
    end_date = start_date.end_of_month + 2.months
    
    { start_date: start_date, end_date: end_date }
  end
  
  # Returns the month name for fiscal_year_start_month
  def fiscal_year_start_month_name
    Date::MONTHNAMES[fiscal_year_start_month]
  end
  
  # ====================
  # Public Inventory Methods
  # ====================
  
  # Generate public inventory token for secure access (collision-safe)
  def generate_public_inventory_token
    return if public_inventory_token.present?
    self.public_inventory_token = loop do
      candidate = SecureRandom.urlsafe_base64(32)
      break candidate unless Company.exists?(public_inventory_token: candidate)
    end
  end

  # Set default public inventory settings on company creation
  def set_default_public_inventory_settings
    # Only set defaults if public_inventory_settings is blank/nil
    return if public_inventory_settings.present?

    self.public_inventory_settings = {}
    self.public_inventory_enabled = true  # Enabled by default so nurture email links work
    self.public_statuses = ['available', 'available_to_order']  # Include both statuses
    self.show_pricing = true
    self.show_contact_button = true
    self.contact_button_text = 'Request Info'
    self.require_approval = false
    self.items_per_page = 12
    self.default_layout = 'grid'
    self.show_filters = true
  end
  
  # Regenerate public inventory token (for security)
  def regenerate_public_inventory_token!
    generate_public_inventory_token
    save!
  end
  
  # Check if public inventory is enabled
  def public_inventory_enabled?
    public_inventory_enabled == true || public_inventory_enabled == 'true'
  end
  
  # Hierarchical branding resolution: Website → Location → Company
  # @param website [Website, nil] - If inventory is embedded in a website
  # @param location [Location, nil] - If inventory is location-specific
  # @return [Hash] Branding settings with logo, colors, fonts
  def resolve_branding_for_inventory(website: nil, location: nil)
    branding = {}
    
    # Priority 1: Website branding (if embedded in website)
    if website.present?
      website_settings = website.branding_settings || {}
      branding.merge!(website_settings) if website_settings.any?
    end
    
    # Priority 2: Location branding (fallback)
    if location.present? && branding.blank?
      location_settings = Setting.get('Location', location.id, 'branding') || {}
      branding.merge!(location_settings) if location_settings.any?
    end
    
    # Priority 3: Company branding (final fallback)
    if branding.blank?
      company_settings = Setting.get('Company', id, 'branding') || {}
      branding.merge!(company_settings)
    end
    
    # Ensure required branding fields have defaults
    branding[:logo] ||= logo
    branding[:primary_color] ||= '#3b82f6'  # Default blue
    branding[:company_name] ||= name
    
    branding
  end
  
  # Get public inventory URL
  def public_inventory_url(filters = {})
    return nil unless public_inventory_enabled?
    
    base_url = Rails.env.production? ? 
      "https://#{primary_domain}" : 
      "https://localhost:5173"
    
    query_params = { token: public_inventory_token }.merge(filters)
    "#{base_url}/public/inventory?#{query_params.to_query}"
  end
  
  # ====================
  # Industry Label System
  # ====================

  BASE_LABEL_DEFAULTS = {
    'manufactured_housing' => {
      'vehicle'       => 'Home',
      'vehicles'      => 'Homes',
      'vin'           => 'Serial Number',
      'stock_number'  => 'Stock #',
      'make'          => 'Manufacturer',
      'model'         => 'Model Name',
      'year'          => 'Year',
      'listing_type'  => 'Home Type',
      'lot'           => 'Lot/Space',
      'bedrooms'      => 'Bedrooms',
      'bathrooms'     => 'Bathrooms',
      'sqft'          => 'Sq Ft',
      'inventory'     => 'Inventory',
      'deal'          => 'Deal',
      'deals'         => 'Deals',
      # The tab on a deal that lists what is being sold (Tom, 2026-12-18).
      'deal_products_tab' => 'Home',
      'lead'           => 'Lead',
      'leads'          => 'Leads',
      'vehicle_long'   => 'Manufactured Home',
      'vehicles_long'  => 'Manufactured Homes',
      'vin_short'      => 'Serial',
      'contact'        => 'Contact',
      'contacts'       => 'Contacts',
      'account'        => 'Account',
      'accounts'       => 'Accounts',
      'quote'          => 'Quote',
      'quotes'         => 'Quotes',
      'invoice'        => 'Invoice',
      'invoices'       => 'Invoices',
      'service_ticket' => 'Service Ticket',
      'service_tickets'=> 'Service Tickets',
      'project'        => 'Project',
      'projects'       => 'Projects',
      # People on a deal: roles on the deal's people card, the Deal Sheet and
      # agreements. second_person is the extra person a lead can hold.
      'buyer'          => 'Buyer',
      'co_buyer'       => 'Co-Buyer',
      'buyers'         => 'Buyers',
      'cosigner'       => 'Co-Signer',
      'guarantor'      => 'Guarantor',
      'second_person'  => 'Second Contact'
    }.freeze,
    'rv' => {
      'vehicle'       => 'Unit',
      'vehicles'      => 'Units',
      'vin'           => 'VIN',
      'stock_number'  => 'Stock #',
      'make'          => 'Manufacturer',
      'model'         => 'Model',
      'year'          => 'Year',
      'listing_type'  => 'Unit Type',
      'lot'           => 'Space',
      'bedrooms'      => 'Sleeping Capacity',
      'bathrooms'     => 'Bathrooms',
      'sqft'          => 'Length (ft)',
      'inventory'     => 'Inventory',
      'deal'          => 'Deal',
      'deals'         => 'Deals',
      'deal_products_tab' => 'Vehicle',
      'lead'           => 'Lead',
      'leads'          => 'Leads',
      'vehicle_long'   => 'Recreational Vehicle',
      'vehicles_long'  => 'Recreational Vehicles',
      'vin_short'      => 'VIN',
      'contact'        => 'Contact',
      'contacts'       => 'Contacts',
      'account'        => 'Account',
      'accounts'       => 'Accounts',
      'quote'          => 'Quote',
      'quotes'         => 'Quotes',
      'invoice'        => 'Invoice',
      'invoices'       => 'Invoices',
      'service_ticket' => 'Service Ticket',
      'service_tickets'=> 'Service Tickets',
      'project'        => 'Project',
      'projects'       => 'Projects',
      # People on a deal: roles on the deal's people card, the Deal Sheet and
      # agreements. second_person is the extra person a lead can hold.
      'buyer'          => 'Buyer',
      'co_buyer'       => 'Co-Buyer',
      'buyers'         => 'Buyers',
      'cosigner'       => 'Co-Signer',
      'guarantor'      => 'Guarantor',
      'second_person'  => 'Second Contact'
    }.freeze,
    'saas' => {
      'vehicle'       => 'Product',
      'vehicles'      => 'Products',
      'vin'           => 'SKU',
      'stock_number'  => 'Product ID',
      'make'          => 'Category',
      'model'         => 'Product Name',
      'year'          => 'Version',
      'listing_type'  => 'Product Type',
      'lot'           => 'N/A',
      'bedrooms'      => 'N/A',
      'bathrooms'     => 'N/A',
      'sqft'          => 'N/A',
      'inventory'     => 'Products',
      'deal'          => 'Opportunity',
      'deals'         => 'Opportunities',
      'deal_products_tab' => 'Products',
      'lead'           => 'Prospect',
      'leads'          => 'Prospects',
      'vehicle_long'   => 'Software Product',
      'vehicles_long'  => 'Software Products',
      'vin_short'      => 'SKU',
      'contact'        => 'Contact',
      'contacts'       => 'Contacts',
      'account'        => 'Account',
      'accounts'       => 'Accounts',
      'quote'          => 'Quote',
      'quotes'         => 'Quotes',
      'invoice'        => 'Invoice',
      'invoices'       => 'Invoices',
      'service_ticket' => 'Support Ticket',
      'service_tickets'=> 'Support Tickets',
      'project'        => 'Project',
      'projects'       => 'Projects',
      # People on a deal: roles on the deal's people card, the Deal Sheet and
      # agreements. second_person is the extra person a lead can hold.
      'buyer'          => 'Contact',
      'co_buyer'       => 'Second Contact',
      'buyers'         => 'Contacts',
      'cosigner'       => 'Co-Signer',
      'guarantor'      => 'Guarantor',
      'second_person'  => 'Second Contact'
    }.freeze,
    'property_management' => {
      'vehicle'       => 'Unit',
      'vehicles'      => 'Units',
      'vin'           => 'Unit ID',
      'stock_number'  => 'Unit #',
      'make'          => 'Property',
      'model'         => 'Unit Type',
      'year'          => 'Year Built',
      'listing_type'  => 'Unit Type',
      'lot'           => 'Unit/Suite',
      'bedrooms'      => 'Beds',
      'bathrooms'     => 'Baths',
      'sqft'          => 'Sq Ft',
      'inventory'     => 'Properties',
      'deal'          => 'Lease',
      'deals'         => 'Leases',
      'deal_products_tab' => 'Products',
      'lead'           => 'Applicant',
      'leads'          => 'Applicants',
      'vehicle_long'   => 'Rental Unit',
      'vehicles_long'  => 'Rental Units',
      'vin_short'      => 'ID',
      'contact'        => 'Contact',
      'contacts'       => 'Contacts',
      'account'        => 'Account',
      'accounts'       => 'Accounts',
      'quote'          => 'Quote',
      'quotes'         => 'Quotes',
      'invoice'        => 'Invoice',
      'invoices'       => 'Invoices',
      'service_ticket' => 'Maintenance Request',
      'service_tickets'=> 'Maintenance Requests',
      'project'        => 'Project',
      'projects'       => 'Projects',
      # People on a deal: roles on the deal's people card, the Deal Sheet and
      # agreements. second_person is the extra person a lead can hold.
      'buyer'          => 'Applicant',
      'co_buyer'       => 'Co-Applicant',
      'buyers'         => 'Applicants',
      'cosigner'       => 'Co-Signer',
      'guarantor'      => 'Guarantor',
      'second_person'  => 'Co-Applicant'
    }.freeze,
    'storage' => {
      'vehicle'       => 'Unit',
      'vehicles'      => 'Units',
      'vin'           => 'Unit ID',
      'stock_number'  => 'Unit #',
      'make'          => 'Facility',
      'model'         => 'Unit Size',
      'year'          => 'N/A',
      'listing_type'  => 'Unit Type',
      'lot'           => 'Unit',
      'bedrooms'      => 'N/A',
      'bathrooms'     => 'N/A',
      'sqft'          => 'Sq Ft',
      'inventory'     => 'Units',
      'deal'          => 'Rental',
      'deals'         => 'Rentals',
      'deal_products_tab' => 'Products',
      'lead'           => 'Inquiry',
      'leads'          => 'Inquiries',
      'vehicle_long'   => 'Storage Unit',
      'vehicles_long'  => 'Storage Units',
      'vin_short'      => 'ID',
      'contact'        => 'Contact',
      'contacts'       => 'Contacts',
      'account'        => 'Account',
      'accounts'       => 'Accounts',
      'quote'          => 'Quote',
      'quotes'         => 'Quotes',
      'invoice'        => 'Invoice',
      'invoices'       => 'Invoices',
      'service_ticket' => 'Service Request',
      'service_tickets'=> 'Service Requests',
      'project'        => 'Project',
      'projects'       => 'Projects',
      # People on a deal: roles on the deal's people card, the Deal Sheet and
      # agreements. second_person is the extra person a lead can hold.
      'buyer'          => 'Renter',
      'co_buyer'       => 'Co-Renter',
      'buyers'         => 'Renters',
      'cosigner'       => 'Co-Signer',
      'guarantor'      => 'Guarantor',
      'second_person'  => 'Second Contact'
    }.freeze
  }.freeze

  # An install company (E68 step 7) works on the same homes as a manufactured
  # housing dealer, so it keeps those words, but its projects are jobs and the
  # companies it is linked to are dealers.
  #
  # Inventory statuses are labels too (status_<stored value>). A dealer's home
  # marked available is on the lot, so it reads In Stock; a rental or storage
  # unit is not stock, so it stays Available.
  INVENTORY_STATUS_LABELS = {
    'status_available'          => 'Available',
    # A repossessed home being resold. In stock like an available home
    # (Vehicle::IN_STOCK_STATUSES), but named apart, as the status list names it.
    'status_repo'               => 'Repo (Repossessed)',
    'status_available_to_order' => 'Available to Order',
    'status_reserved'           => 'Reserved',
    'status_pending'            => 'Pending',
    'status_sold'               => 'Sold',
    'status_service'            => 'In Service',
    'status_ordered'            => 'Ordered',
    'status_on_order'           => 'On Order',
    'status_rso'                => 'RSO (Retail Sold Order)',
    'status_trade_in'           => 'Trade-In'
  }.freeze
  IN_STOCK_INDUSTRIES = %w[manufactured_housing rv installer].freeze

  LABEL_DEFAULTS = BASE_LABEL_DEFAULTS.merge(
    'installer' => BASE_LABEL_DEFAULTS['manufactured_housing'].merge(
      'project'          => 'Job',
      'projects'         => 'Jobs',
      'linked_companies' => 'Linked Dealers'
    ).freeze
  ).to_h do |industry, labels|
    statuses = INVENTORY_STATUS_LABELS
    statuses = statuses.merge('status_available' => 'In Stock') if IN_STOCK_INDUSTRIES.include?(industry)
    [industry, labels.merge(statuses).freeze]
  end.freeze

  def label_defaults
    LABEL_DEFAULTS[industry] || LABEL_DEFAULTS['manufactured_housing']
  end

  def label_overrides
    Setting.get('Company', id, 'label_overrides') || {}
  end

  def resolved_labels
    labels = label_defaults.merge(label_overrides)
    # The lead's second person reads "Second <contact word>" by default, so a
    # dealer who renames Contact to Person gets "Second Person" without also
    # renaming this. Their own second_person label still wins.
    default_second = "Second #{label_defaults['contact']}"
    if !label_overrides.key?('second_person') && label_defaults['second_person'] == default_second
      labels['second_person'] = "Second #{labels['contact']}"
    end
    labels
  end

  # ==================== CONVERSION TRACKING ====================
  # Ad-platform IDs used to fire PageView + Lead conversions on public intake
  # forms. Company holds the default; a location overrides per-key. Keys are
  # camelCase to pass straight through to the frontend tracking helper.
  TRACKING_KEYS = %w[metaPixelId googleGa4Id googleAdsId googleAdsLeadLabel].freeze

  # Company-level defaults (whitelisted, blanks dropped).
  def tracking_defaults
    sanitize_tracking(tracking_settings)
  end

  # Effective config for a given location (nil => company default only).
  # Per-key: a present location value wins, else the company default.
  def resolved_tracking(location = nil)
    company_cfg = tracking_defaults
    loc_cfg = location ? sanitize_tracking(location.tracking_settings) : {}
    TRACKING_KEYS.each_with_object({}) do |key, out|
      value = loc_cfg[key].presence || company_cfg[key].presence
      out[key] = value if value
    end
  end

  # Persist the company default. Accepts a hash of TRACKING_KEYS; unknown keys
  # ignored, blanks cleared. Returns the saved (sanitized) config.
  def save_tracking_defaults(submitted)
    update!(tracking_settings: sanitize_tracking(submitted))
    tracking_defaults
  end

  # Whitelist to TRACKING_KEYS, stringify, drop blanks. Tolerates
  # ActionController params, symbol keys, and nil. Class method so Location can
  # reuse it for its overrides without duplicating the shape.
  def self.sanitize_tracking(raw)
    hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : (raw || {})
    TRACKING_KEYS.each_with_object({}) do |key, out|
      value = hash[key] || hash[key.to_sym]
      value = value.to_s.strip if value
      out[key] = value if value.present?
    end
  end

  def sanitize_tracking(raw)
    self.class.sanitize_tracking(raw)
  end

  def save_label_overrides(submitted)
    return {} if submitted.blank?

    defaults = label_defaults
    overrides = label_overrides.dup

    submitted.each do |key, value|
      key = key.to_s
      next unless defaults.key?(key)

      if value.blank? || value.to_s == defaults[key]
        overrides.delete(key)
      else
        overrides[key] = value.to_s
      end
    end

    Setting.set('Company', id, 'label_overrides', overrides)
    overrides
  end

  def clear_label_override!(key)
    overrides = label_overrides.dup
    overrides.delete(key.to_s)
    Setting.set('Company', id, 'label_overrides', overrides)
    overrides
  end

  def reset_label_overrides!
    Setting.set('Company', id, 'label_overrides', {})
    {}
  end

  # -----------------------------------------------------------------------
  # Field tooltip overrides — per-company help text for both system fields
  # and custom fields. Same shape as label_overrides but keyed by module +
  # field_key so a single lookup can serve every entity type. Custom-field
  # tooltips ALSO live on CustomField#description; this store is the source
  # of truth for tooltips on real AR columns (e.g. "leads.email") that
  # don't have a CustomField row to hang metadata on.
  #
  # Storage shape:
  #   {
  #     "leads"   => { "email" => "Primary contact email", "phone" => "..." },
  #     "deals"   => { "amount" => "Sale total including add-ons" }
  #   }
  # -----------------------------------------------------------------------

  def field_tooltip_overrides
    Setting.get('Company', id, 'field_tooltip_overrides') || {}
  end

  # Look up a single tooltip. Falls through to any custom-field description
  # stored on CustomField when no override exists — so setting a description
  # on a custom field in the CustomFieldModal automatically works as a
  # tooltip without a second write.
  def resolved_field_tooltip(module_name, field_key)
    mod = module_name.to_s
    key = field_key.to_s
    override = field_tooltip_overrides.dig(mod, key)
    return override if override.present?

    custom_fields
      .where(module: mod, field_key: key, is_active: true)
      .limit(1)
      .pick(:description)
  end

  # Save/replace a single tooltip. Blank text clears the entry so an empty
  # value in the UI resets to the shipped/CustomField default without a
  # separate delete call.
  def save_field_tooltip(module_name, field_key, text)
    mod = module_name.to_s
    key = field_key.to_s
    overrides = field_tooltip_overrides.deep_dup
    overrides[mod] ||= {}

    if text.blank?
      overrides[mod].delete(key)
      overrides.delete(mod) if overrides[mod].empty?
    else
      overrides[mod][key] = text.to_s
    end

    Setting.set('Company', id, 'field_tooltip_overrides', overrides)
    overrides
  end

  def clear_field_tooltip!(module_name, field_key)
    save_field_tooltip(module_name, field_key, nil)
  end

  def reset_field_tooltips!
    Setting.set('Company', id, 'field_tooltip_overrides', {})
    {}
  end

  # Get inventory embed code (iframe)
  def inventory_embed_code(filters = {}, options = {})
    return nil unless public_inventory_enabled?
    
    width = options[:width] || '100%'
    height = options[:height] || '800'
    url = public_inventory_url(filters)
    
    <<~HTML
      <iframe 
        src="#{url}"
        width="#{width}"
        height="#{height}"
        frameborder="0"
        style="border: 1px solid #e5e7eb; border-radius: 8px;"
      ></iframe>
    HTML
  end
end

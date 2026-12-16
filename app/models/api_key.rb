# frozen_string_literal: true

class ApiKey < ApplicationRecord
  # Plaintext keys lived here until ClearPlaintextApiKeys emptied it. Ignored so
  # nothing reads or writes it again, and so the column can be dropped safely.
  self.ignored_columns += %w[key]

  # Associations
  belongs_to :company, optional: true  # NULL = platform-level key
  belongs_to :created_by_user, class_name: "User", foreign_key: "created_by_user_id"

  # Validations
  validates :name, presence: true
  validates :key_digest, presence: true, uniqueness: true
  validates :status, presence: true, inclusion: { in: %w[active revoked] }
  validates :rate_limit, numericality: { greater_than: 0 }
  validate :validate_permissions, if: -> { permissions.present? }

  # Scopes
  scope :active, -> { where(status: "active") }
  scope :revoked, -> { where(status: "revoked") }
  scope :platform_level, -> { where(company_id: nil) }
  scope :company_scoped, -> { where.not(company_id: nil) }

  # Callbacks
  before_validation :generate_key, on: :create

  # New keys start dt_live_. Keys made before the rebrand start ri_live_ and
  # keep working: a key is found by its digest, never by its prefix. The list
  # is only for telling an API key apart from a browser login token.
  KEY_PREFIX = "dt_live_"
  TOKEN_PREFIXES = %w[dt_live_ ri_live_].freeze

  def self.api_key_token?(token)
    TOKEN_PREFIXES.any? { |prefix| token.to_s.start_with?(prefix) }
  end

  # Only a SHA-256 digest and a display preview are persisted. The plaintext is
  # held in memory on the instance that created it, so the create endpoint can
  # hand it back exactly once. Keys are 192 random bits, so an unsalted fast
  # hash is the right tool: there is nothing to brute force.
  def self.digest(token)
    Digest::SHA256.hexdigest(token.to_s)
  end

  def self.find_active_by_token(token)
    return nil if token.blank?

    active.find_by(key_digest: digest(token))
  end

  def self.preview_for(token)
    "#{token[0..11]}...#{token[-4..]}"
  end

  def key
    @plaintext_key
  end

  def key=(token)
    @plaintext_key = token
    self.key_digest = token.present? ? self.class.digest(token) : nil
    self.key_preview = token.present? ? self.class.preview_for(token) : nil
  end
  
  # Resources a key can be granted for the partner API (Api::Partner::V1 and
  # the site scan import), keyed by the app's own permission names, with the
  # switches that mean something for each. The picker used to list every RBAC
  # resource (66 of them), and most of those switches granted nothing because
  # no partner endpoint reads them.
  PARTNER_RESOURCES = {
    'leads'        => %w[read write],
    'crm'          => %w[read write],
    'deals'        => %w[read write],
    'quotes'       => %w[read write],
    'invoices'     => %w[read write],
    'accounting'   => %w[read write],
    'loans'        => %w[read write],
    'inventory'    => %w[read write],
    'service'      => %w[read write],
    'locations'    => %w[read write],
    'users'        => %w[read],
    'integrations' => %w[read write],
    'websites'     => %w[write]
  }.freeze

  # Partner endpoints are named for what they serve (vehicles, contacts), and
  # a key is saved with the app's permission names (validate_permissions checks
  # the resources table). This says which permission grants each endpoint whose
  # name differs. Until 2026-12-15 the picker listed endpoint names, so it hid
  # Inventory, CRM, Service, Payments and Webhooks, and a saved key could never
  # hold them: GET /api/partner/v1/vehicles refused every key there was.
  ENDPOINT_PERMISSIONS = {
    'vehicles'        => 'inventory',
    'contacts'        => 'crm',
    'accounts'        => 'crm',
    'service_tickets' => 'service',
    'payments'        => 'accounting',
    'webhooks'        => 'integrations'
  }.freeze

  # What the picker calls a permission when the app's own name would not say
  # what it opens through the API.
  PARTNER_LABELS = {
    'crm'          => 'Contacts & Accounts',
    'accounting'   => 'Payments',
    'service'      => 'Service Tickets',
    'integrations' => 'Webhooks'
  }.freeze

  # Format: [{ resource: 'leads', name: 'Leads', actions: ['read', 'write'] }, ...]
  def self.available_resources
    Resource.active.where(key: PARTNER_RESOURCES.keys).order(:position, :name).map do |resource|
      {
        resource: resource.key,
        name: PARTNER_LABELS.fetch(resource.key, resource.name),
        actions: PARTNER_RESOURCES.fetch(resource.key)
      }
    end
  end

  def self.valid_permission_keys
    available_resources.flat_map do |res|
      res[:actions].map { |action| "#{res[:resource]}:#{action}" }
    end
  end

  # Scope helpers
  def platform_level?
    company_id.nil?
  end

  def company_scoped?
    company_id.present?
  end

  # Instance methods
  def active?
    status == "active"
  end

  def revoked?
    status == "revoked"
  end

  def revoke!
    update!(status: "revoked")
  end

  def touch_usage!
    update_columns(last_used_at: Time.current, request_count: request_count + 1)
  end

  # "write" is a superset that implies create + update + delete on the resource.
  # This matches the two-toggle UX (Read / Write) the API Keys tab surfaces —
  # dealers picking "Write" reasonably expect to be able to POST/PATCH/DELETE,
  # not just some undefined subset. If someone stores the finer-grained action
  # strings directly ("create", "update", "delete"), those still match too.
  WRITE_ACTIONS = %w[create update delete].freeze

  # A key with no permissions can do nothing. This used to be the reverse (blank
  # meant full access), so a key created with every toggle left off could read
  # and write every resource in the company.
  def has_permission?(resource, action)
    return false if permissions.blank?

    # The endpoint's own name still counts, for keys saved before the map.
    name = resource.to_s
    resource_perms = Array(permissions[name]) | Array(permissions[ENDPOINT_PERMISSIONS[name]])
    return false if resource_perms.empty?

    action_str = action.to_s
    return true if resource_perms.include?(action_str)
    return true if resource_perms.include?('write') && WRITE_ACTIONS.include?(action_str)

    false
  end

  private

  def generate_key
    self.key = "#{KEY_PREFIX}#{SecureRandom.hex(24)}" if key_digest.blank?
  end
  
  # Validate that all permission resources exist in resources table
  def validate_permissions
    return if permissions.blank?
    
    valid_resources = Resource.active.pluck(:key)
    invalid = permissions.keys - valid_resources
    
    if invalid.any?
      errors.add(:permissions, "references invalid resources: #{invalid.join(', ')}")
    end
  end
end

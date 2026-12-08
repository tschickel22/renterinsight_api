# frozen_string_literal: true

# Registry of all platform modules that can be enabled/disabled per subscription plan
# This serves as the single source of truth for module definitions
class PlatformModule
  # Module definitions organized by category
  MODULES = {
    # CRM & Sales
    'crm.prospecting' => { name: 'Lead Prospecting', category: 'CRM & Sales', icon: 'Users', description: 'Lead capture and nurturing' },
    'crm.accounts' => { name: 'Account Management', category: 'CRM & Sales', icon: 'Building', description: 'Customer account management' },
    'crm.contacts' => { name: 'Contact Management', category: 'CRM & Sales', icon: 'UserCircle', description: 'Contact database and communication' },
    'crm.deals' => { name: 'Sales Pipeline', category: 'CRM & Sales', icon: 'TrendingUp', description: 'Deal tracking and sales process' },
    'crm.quotes' => { name: 'Quote Builder', category: 'CRM & Sales', icon: 'FileText', description: 'Professional quote generation' },
    # TrueBuild. The key predates it (the retired March 2026 configurator) and
    # is kept because plans and overrides already carry it.
    'sales.configurator' => { name: 'TrueBuild Home Designer', category: 'CRM & Sales', icon: 'Home',
                              description: 'Buyers design and price homes on your website with factory pricing and TrueView renderings' },
    # TrueBuild on the dealer's own website (the inventory embed), not only on
    # their DealerTide site. In no plan: granted dealer by dealer.
    'sales.truebuild_embed' => { name: 'TrueBuild on your own website', category: 'CRM & Sales', icon: 'Globe',
                                 description: 'Buyers design homes in the inventory embed on your own website, not only on your DealerTide site' },
    'sales.deal_desk' => { name: 'Deal Desk', category: 'CRM & Sales', icon: 'Calculator', description: 'Point-of-sale deal structuring: solve for payment, compare units, present a pencil' },
    
    # Inventory & Operations
    'inventory.vehicles' => { name: 'Inventory Management', category: 'Inventory & Operations', icon: 'Package', description: 'Vehicle and unit inventory tracking' },
    'inventory.parts' => { name: 'Parts Management', category: 'Inventory & Operations', icon: 'Box', description: 'Parts inventory and stock management' },
    'inventory.land' => { name: 'Land Management', category: 'Inventory & Operations', icon: 'Map', description: 'Land and lot inventory management' },
    # Lot Map, PDI Checklist and Delivery Tracker are not offered (Tom, 2026-11-17):
    # prototypes a dealer cannot open (PDI and Delivery run on browser data, Lot Map
    # has no backend). Kept here so the menu config and old plan rows still resolve;
    # in no plan template.
    'inventory.lot_map' => { name: 'Lot Map', category: 'Inventory & Operations', icon: 'MapPin', description: 'Visual lot mapping and assignment' },
    'inventory.pdi' => { name: 'PDI Checklist', category: 'Inventory & Operations', icon: 'ClipboardCheck', description: 'Pre-delivery inspection management' },
    'inventory.delivery' => { name: 'Delivery Tracker', category: 'Inventory & Operations', icon: 'Truck', description: 'Delivery scheduling and tracking' },
    'inventory.champion_ims' => { name: 'Champion IMS Feed', category: 'Inventory & Operations', icon: 'Rss', description: 'Sync manufactured home catalog from Champion Homes IMS feeds' },
    'inventory.manufacturer_catalog' => { name: 'Manufacturer Catalog', category: 'Inventory & Operations', icon: 'Boxes', description: 'Subscribe to vetted manufacturer catalogs to pull homes into inventory (Surface A)' },
    
    # Marketing
    'marketing.listings' => { name: 'Property Listings', category: 'Marketing', icon: 'Globe', description: 'Public property listing management' },
    'marketing.brochures' => { name: 'Brochure Generator', category: 'Marketing', icon: 'FileImage', description: 'Marketing brochure creation' },
    'marketing.website' => { name: 'Website Builder', category: 'Marketing', icon: 'Layout', description: 'Custom website creation and management' },
    'marketing.syndication' => { name: 'Listing Syndication', category: 'Marketing', icon: 'Share2', description: 'Syndicate listings to partner sites' },
    'marketing.social_media' => { name: 'Social Media & Ads', category: 'Marketing', icon: 'Share2', description: 'Social posts, scheduler, attribution, and Facebook ad builder' },
    'marketing.campaigns' => { name: 'Email Campaigns', category: 'Marketing', icon: 'Mail', description: 'Email campaign creation, sending, and tracking' },
    # Paid per-location add-on — deliberately absent from every PLAN_TEMPLATE so
    # landing on professional/enterprise doesn't grant it for free. Sold by
    # enabling a TenantModuleOverride (or a dedicated add-on plan).
    # The display name is registry data on purpose: renaming the product must not
    # require a code sweep (same principle as the brand kernel in CLAUDE.md).
    # works_without: standalone products whose engines Campaign Desk drives on its
    # own (the engine controllers accept either key). Owning them adds their own
    # pages and nav items; Campaign Desk never grants those. Shown to operators so
    # a Starter + Campaign Desk tenant is sold knowingly (v3 plan §20).
    'marketing.automation' => { name: 'Campaign Desk', category: 'Marketing', icon: 'Wand2', description: 'One prompt to a full multi-channel campaign — email, SMS, social, landing page, and the follow-up workflow, drawn before you publish',
                                works_without: %w[marketing.campaigns management.workflows marketing.social_media marketing.website] },
    # Paid add-on, same shape as Campaign Desk: absent from every PLAN_TEMPLATE
    # so professional/enterprise don't grant it free.
    #
    # Campaign Desk ALWAYS includes it (see IMPLIED_MODULES). Its own
    # description promises a landing page, so selling the Desk without one
    # would be selling something that cannot do what it says. Tenants without
    # the Desk get this the way any add-on is sold — a TenantModuleOverride.
    #
    # Deliberately independent of marketing.website: landing pages live on a
    # system-owned marketing container, so a dealer with no website with us can
    # still publish one. The website module is an upgrade — put it on your own
    # domain — not a prerequisite.
    'marketing.landing_pages' => { name: 'Landing Pages', category: 'Marketing', icon: 'Rocket', description: 'AI-built landing pages from a product sheet or a prompt, with the lead form, visitor tracking and workqueue follow-up already wired in' },
    # Paid add-on, same shape as Campaign Desk above: absent from every
    # PLAN_TEMPLATE on purpose so professional/enterprise don't grant it free.
    # Sell it by attaching it to a plan (SubscriptionPlanModule) or to a single
    # tenant (TenantModuleOverride). Config keys live on those rows — see
    # PLAN_CONFIG_DEFAULTS for the marketing.website precedent.
    'marketing.text_us' => { name: 'Text Us Widget', category: 'Marketing', icon: 'MessageSquare', description: 'Web-to-text widget for any dealer site — visitors send a text, replies route to a rep or round-robin queue through the existing SMS pipeline' },
    # Paid add-on (backlog E96), same shape as marketing.text_us: absent from
    # every PLAN_TEMPLATE, attached per tenant with a TenantModuleOverride.
    'marketing.lead_assistant' => { name: 'Quinn AI: Texting and Email', category: 'Marketing', icon: 'Bot', description: 'Quinn AI texts new leads within minutes, answers texts and emails from your own homes and facts, books visits, follows up until a visit is set and hands the conversation to your team' },
    # Not sold (E105): in no PLAN_TEMPLATE, attached only to DealerTide's and
    # Renter Insight's own accounts with a TenantModuleOverride.
    'marketing.proactive_outreach' => { name: 'Proactive Outreach', category: 'Marketing', icon: 'Send', description: 'Starts conversations with selected leads by email and text, shares approved videos, answers questions and books demos' },
    # Paid add-on, same shape as text_us and automation: absent from every
    # PLAN_TEMPLATE on purpose, so no tier grants it free and it can be sold to a
    # dealer who is on neither our website builder nor Text Us.
    'marketing.ai_concierge' => { name: 'Quinn AI: Website Chat', category: 'Marketing', icon: 'MessageCircle', description: 'Quinn AI chats with visitors on your website (or your own site with one line of code), answers from your homes and content, and books the visit' },
    # Not sold separately: implied by campaigns, landing pages and the website
    # builder (see IMPLIED_MODULES). Gates VERIFYING a domain, not sending. A
    # tenant who loses the granting module keeps any domain they already
    # verified and keeps sending; they just cannot add another. Revoking
    # mid-campaign would silently reroute live sends back through personal
    # mailboxes, which is exactly the failure this feature exists to prevent.
    'marketing.sending_domain' => { name: 'Sending Domain', category: 'Marketing', icon: 'ShieldCheck', description: 'Send campaigns from your own domain with your own DKIM, so deliverability and sender reputation stay yours instead of riding on a personal mailbox' },

    # Finance & Agreements
    'finance.loans' => { name: 'Finance Management', category: 'Finance & Agreements', icon: 'DollarSign', description: 'Loan and payment management' },
    'finance.agreements' => { name: 'Agreement Vault', category: 'Finance & Agreements', icon: 'FileSignature', description: 'Digital contract management' },
    'finance.invoices' => { name: 'Invoice & Payments', category: 'Finance & Agreements', icon: 'Receipt', description: 'Billing and payment processing' },
    'finance.documents' => { name: 'Document Management', category: 'Finance & Agreements', icon: 'FolderOpen', description: 'Client document storage and management' },
    # Credit applications (Tom, 2026-12-08): the website's Credit Application
    # tile, New Application on deals and accounts, and the Applications filter
    # on Agreements. Turned on per dealer that uses them. The key once named a
    # Client Applications page that ran on sample data and was never built.
    'finance.applications' => { name: 'Credit Applications', category: 'Finance & Agreements', icon: 'FileCheck', description: 'Credit applications: the website tile, New Application on deals and accounts, and the Applications filter on Agreements' },
    'finance.accounting' => { name: 'Accounting', category: 'Finance & Agreements', icon: 'Calculator', description: 'Chart of accounts, journal entries, bank reconciliation, and financial reporting' },
    
    # Service & Support
    'service.operations' => { name: 'Service Operations', category: 'Service & Support', icon: 'Wrench', description: 'Service ticket and work order management' },
    'service.portal' => { name: 'Client Portal', category: 'Service & Support', icon: 'Users', description: 'Customer self-service portal' },
    'service.warranty' => { name: 'Warranty Management', category: 'Service & Support', icon: 'Shield', description: 'Warranty claims and tracking' },
    
    # Management
    'management.reports' => { name: 'Reporting Suite', category: 'Management', icon: 'BarChart', description: 'Advanced analytics and reporting' },
    'management.commissions' => { name: 'Commission Engine', category: 'Management', icon: 'Percent', description: 'Sales commission tracking and calculation' },
    'management.tags' => { name: 'Tagging Engine', category: 'Management', icon: 'Tag', description: 'Advanced tagging and categorization' },
    'management.tasks' => { name: 'Task Center', category: 'Management', icon: 'CheckSquare', description: 'Task management and workflow' },
    'management.calendar' => { name: 'Calendar Scheduling', category: 'Management', icon: 'Calendar', description: 'Appointment and event scheduling' },
    'management.contractors' => { name: 'Contractor Management', category: 'Management', icon: 'Briefcase', description: 'External contractor coordination' },
    'management.projects' => { name: 'Project Management', category: 'Management', icon: 'FolderKanban', description: 'Project tracking with phases, tasks, and client visibility' },
    # Add-on, absent from every PLAN_TEMPLATE: most dealers assign installers
    # as ordinary contractors and never need it. Attach per tenant with a
    # TenantModuleOverride. An installer on an open link gets it implied
    # (ModuleAccessService#linked_installer?) so it can see the jobs sent to it.
    'management.linked_companies' => { name: 'Linked Installers', category: 'Management', icon: 'Link2', description: 'Send jobs to an installer that runs its own DealerTide company. Not needed to assign contractors' },
    'management.workflows' => { name: 'Workflow Automation', category: 'Management', icon: 'GitBranch', description: 'Business process automation' },
    'management.territories' => { name: 'Territory Management', category: 'Management', icon: 'MapPin', description: 'Sales territory assignment and tracking' },
    'management_ai_reports' => { name: 'AI Report Queries', category: 'Management', icon: 'Sparkles', description: 'Natural language AI queries for reports' },
    
    # Administration
    'admin.settings' => { name: 'Company Settings', category: 'Administration', icon: 'Settings', description: 'Company configuration and branding' },
    'admin.users' => { name: 'User Management', category: 'Administration', icon: 'Users', description: 'User accounts and access control' },
    'admin.locations' => { name: 'Location Management', category: 'Administration', icon: 'Building2', description: 'Multi-location management' },
    'admin.roles' => { name: 'Role Management', category: 'Administration', icon: 'Shield', description: 'Custom roles and permissions' },
    'admin.api_keys' => { name: 'API Keys', category: 'Administration', icon: 'Key', description: 'External API key management for integrations' },
    'admin.webhooks' => { name: 'Webhooks', category: 'Administration', icon: 'Webhook', description: 'Webhook endpoint management for event notifications' },
    # Paid add-on, same shape as marketing.text_us: absent from every
    # PLAN_TEMPLATE so no tier grants it free. Attach per tenant with a
    # TenantModuleOverride. Unlike text_us it is enforced server side, on every
    # OAuth token issue and every MCP call (Oauth::AccessPolicy).
    'admin.ai_connector' => { name: 'AI Connector', category: 'Administration', icon: 'Bot', description: 'Connect Claude and ChatGPT to this account. Each person signs in as themselves and the AI can only see and do what they can' },
    'admin.platform' => { name: 'Platform Admin', category: 'Administration', icon: 'Crown', description: 'Platform-level administration (Enterprise only)' }
  }.freeze
  
  # Modules that come free with another module.
  #
  # { granting_key => [keys it also grants] }
  #
  # Distinct from a dependency: this is not "X needs Y to work", it is "buying X
  # buys Y". Campaign Desk's own description promises a landing page, so a
  # tenant with the Desk must have landing pages or the product cannot do what
  # it says on the tin.
  #
  # Resolved at access-check time rather than by writing extra rows, so a tenant
  # who later buys landing pages standalone does not end up with two grants, and
  # revoking Campaign Desk cannot orphan an entitlement nobody remembers
  # creating. An explicit grant still wins — see ModuleAccessService#has_module?,
  # where an override is checked before implication.
  #
  # Sending Domain comes with anything that sends: it is infrastructure for the
  # modules above it, not a product anyone wants on its own. Sold separately it
  # became a toll gate on deliverability, and the only tenant who ever passed it
  # was our own. Worse, it made a compliance fix look like an upsell: campaign
  # email may not leave through a connected Google mailbox, so without a domain
  # of their own a Gmail dealer could not run a campaign at all.
  IMPLIED_MODULES = {
    'marketing.automation'    => %w[marketing.landing_pages marketing.sending_domain],
    'marketing.campaigns'     => %w[marketing.sending_domain],
    'marketing.landing_pages' => %w[marketing.sending_domain],
    'marketing.website'       => %w[marketing.sending_domain]
  }.freeze

  # Category definitions with icons
  CATEGORIES = {
    'CRM & Sales' => { icon: 'Users', description: 'Customer relationship management and sales pipeline', position: 1 },
    'Inventory & Operations' => { icon: 'Package', description: 'Inventory management and operational workflows', position: 2 },
    'Marketing' => { icon: 'Globe', description: 'Marketing tools and website management', position: 3 },
    'Finance & Agreements' => { icon: 'DollarSign', description: 'Financial management and legal agreements', position: 4 },
    'Service & Support' => { icon: 'Wrench', description: 'Customer service and support tools', position: 5 },
    'Management' => { icon: 'BarChart3', description: 'Business management and analytics tools', position: 6 },
    'Administration' => { icon: 'Settings', description: 'System administration and configuration', position: 7 }
  }.freeze
  
  # Predefined module sets for plan templates.
  #
  # Inner arrays are frozen individually: freezing only the hash leaves the
  # arrays mutable, and a caller that appends to one silently rewrites the
  # template for every company in the process. template_modules returns a copy
  # for exactly that reason; this makes any remaining in-place write raise
  # instead of corrupting quietly.
  PLAN_TEMPLATES = {
    starter: %w[
      crm.prospecting crm.accounts crm.contacts crm.quotes
      inventory.vehicles
      admin.settings admin.users
    ].freeze,
    professional: %w[
      crm.prospecting crm.accounts crm.contacts crm.deals crm.quotes sales.deal_desk
      inventory.vehicles inventory.parts inventory.land
      marketing.listings marketing.brochures marketing.social_media marketing.campaigns
      finance.loans finance.agreements finance.invoices finance.documents finance.applications finance.accounting
      service.operations service.portal
      management.reports management.tags management.tasks management.calendar management.projects
      admin.settings admin.users admin.locations
    ].freeze,
    enterprise: %w[
      crm.prospecting crm.accounts crm.contacts crm.deals crm.quotes sales.deal_desk
      inventory.vehicles inventory.parts inventory.land inventory.champion_ims
      marketing.listings marketing.brochures marketing.website marketing.syndication marketing.social_media marketing.campaigns
      finance.loans finance.agreements finance.invoices finance.documents finance.applications finance.accounting
      service.operations service.portal service.warranty
      management.reports management.commissions management.tags management.tasks 
      management.calendar management.contractors management.projects management.workflows management.territories management_ai_reports
      admin.settings admin.users admin.locations admin.roles admin.api_keys admin.webhooks admin.platform
    ].freeze,
    # The Installer Edition (E68 step 7): an install company's jobs, crews,
    # bids, billing and books. No leads, deals, inventory or marketing. Linked
    # Installers is not in it: an installer gets that page from the dealer's
    # link (ModuleAccessService#linked_installer?) and does not invite others.
    installer: %w[
      crm.accounts crm.contacts
      finance.agreements finance.invoices finance.documents finance.accounting
      service.operations
      management.reports management.tags management.tasks management.calendar management.contractors management.projects
      admin.settings admin.users admin.locations
    ].freeze
  }.freeze
  
  class << self
    # Get all module keys
    def all_keys
      MODULES.keys
    end
    
    # Get all modules as array with keys
    def all
      MODULES.map { |key, info| info.merge(key: key) }
    end
    
    # Find a specific module by key
    def find(key)
      info = MODULES[key]
      info&.merge(key: key)
    end
    
    # Check if a module key is valid
    def valid_key?(key)
      MODULES.key?(key)
    end
    
    # Get modules by category
    def by_category(category)
      MODULES.select { |_, info| info[:category] == category }
              .map { |key, info| info.merge(key: key) }
    end
    
    # Get all categories with their modules
    def categories_with_modules
      CATEGORIES.map do |name, cat_info|
        {
          name: name,
          icon: cat_info[:icon],
          description: cat_info[:description],
          position: cat_info[:position],
          modules: by_category(name)
        }
      end.sort_by { |c| c[:position] }
    end
    
    # Default module configs per plan template
    # Only modules that need config are listed here
    PLAN_CONFIG_DEFAULTS = {
      starter: {},
      professional: {
        'marketing.website' => { 'website_access_level' => 2 }  # Content Editor
      },
      enterprise: {
        'marketing.website' => { 'website_access_level' => 3 }  # Full Editor
      }
    }.freeze

    # Get module keys for a plan template
    # A COPY, deliberately.
    #
    # Callers treat the result as a working list and append to it —
    # ModuleAccessService#enabled_modules does exactly that when applying tenant
    # overrides. Returning the constant's own array meant those appends mutated
    # PLAN_TEMPLATES in place, so one tenant's paid add-on silently became part
    # of the starter template for every other company in the process until the
    # next restart.
    def template_modules(template_name)
      (PLAN_TEMPLATES[template_name.to_sym] || []).dup
    end

    # Get default configs for a plan template
    def default_configs_for_template(template_name)
      PLAN_CONFIG_DEFAULTS[template_name.to_sym] || {}
    end
    
    # Get modules as hash for plan creation { key => true/false }
    def modules_hash_for_template(template_name)
      enabled_keys = template_modules(template_name)
      MODULES.keys.each_with_object({}) do |key, hash|
        hash[key] = enabled_keys.include?(key)
      end
    end
    
    # Serialize for frontend
    def as_json_with_categories
      {
        categories: categories_with_modules,
        all_modules: all
      }
    end
  end
end

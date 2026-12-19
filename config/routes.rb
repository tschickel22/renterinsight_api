# frozen_string_literal: true
Rails.application.routes.draw do
  # The hosted designer for one home (Truebuild::DesignLink), linked from a dealer's own
  # website, on the shared design host. (Under /design on the API's own address: below.)
  constraints(lambda { |req| (host = Truebuild::DesignLink.host) && Websites::RequestHost.for(req) == host }) do
    get '/:dealer/:vehicle_id', to: 'public/design_pages#show', constraints: { vehicle_id: /\d+/ }, as: :hosted_design
  end

  # ==================== TENANT WEBSITES (CUSTOM HOSTNAMES) ====================
  #
  # FIRST on purpose. Cloudflare for SaaS forwards the visitor's original Host, so a dealer
  # site arrives on the dealer's own hostname and has to win the root path, which the API
  # root below would otherwise claim.
  #
  # Safe to sit here because the constraint is doubly restrictive: it matches only hosts
  # that resolve to a published tenant website, and it refuses reserved path prefixes
  # (/api, /webhooks, /rails, tracking links) so a dealer hostname can never swallow API or
  # webhook traffic. Platform hostnames short-circuit before any database lookup.
  constraints(Constraints::TenantWebsiteHost) do
    get '/robots.txt', to: 'public/sites#robots', format: false
    get '/sitemap.xml', to: 'public/sites#sitemap', format: false
    get '/llms.txt', to: 'public/sites#llms', format: false
    get '/', to: 'public/sites#show', as: :tenant_website_root
    get '*path', to: 'public/sites#show', format: false, as: :tenant_website_page
  end

  # The hosted designer on the API's own address, until the design host is routed.
  get '/design/:dealer/:vehicle_id', to: 'public/design_pages#show', constraints: { vehicle_id: /\d+/ }, as: :design_page

  # Health check
  get 'up', to: 'rails/health#show', as: :rails_health_check
  get 'up/jobs', to: 'jobs_health#show'

  # MCP connector for Claude and ChatGPT (backlog E53): OAuth 2.1 authorization
  # server, its discovery documents, and the MCP endpoint itself. Root level
  # because MCP clients look for /.well-known at the host root.
  get '/.well-known/oauth-protected-resource', to: 'oauth/metadata#protected_resource', format: false
  get '/.well-known/oauth-protected-resource/mcp', to: 'oauth/metadata#protected_resource', format: false
  get '/.well-known/oauth-authorization-server', to: 'oauth/metadata#authorization_server', format: false
  get '/.well-known/oauth-authorization-server/mcp', to: 'oauth/metadata#authorization_server', format: false
  get '/.well-known/openid-configuration', to: 'oauth/metadata#authorization_server', format: false
  get '/oauth/authorize', to: 'oauth/authorizations#show'
  post '/oauth/register', to: 'oauth/registrations#create'
  post '/oauth/token', to: 'oauth/tokens#create'
  post '/oauth/revoke', to: 'oauth/revocations#create'
  post '/mcp', to: 'mcp#create', format: false
  match '/mcp', to: 'mcp#method_not_allowed', via: [:get, :delete], format: false

  # Root
  #
  # A tenant hostname only reaches this line when it resolved to nothing: no
  # linked website, or a site still in draft. It used to answer such a visitor
  # with the API's own status string, which is both an internal detail and the
  # platform's old name, sitting on the dealer's domain. A plain 404 is the
  # honest answer, and it says nothing about who runs the host.
  root to: proc { |env|
    request = ActionDispatch::Request.new(env)
    if Constraints::TenantWebsiteHost.platform_request?(request)
      [200, { 'Content-Type' => 'text/plain' }, ['Renter Insight API']]
    else
      [404, { 'Content-Type' => 'text/plain' }, ['Not found']]
    end
  }
  
  # Serve uploaded files (logos, images, etc.) - Legacy URLs without /api prefix
  get 'uploads/*path', to: 'api/uploads#show', format: false
  
  # Landing page tracking beacon. Called by a visitor's browser on the dealer's
  # own hostname, which is why /pv/ is in Constraints::TenantWebsiteHost's
  # reserved prefixes — otherwise the tenant catch-all above answers it with the
  # page's HTML. Not under /api because it must stay reachable and uncached from
  # any custom domain.
  # Where a browser reports a crash we cannot reproduce, notably on engines we
  # cannot open. Writes a log line and nothing else.
  post 'client_errors',  to: 'public/client_errors#create'
  match 'client_errors', to: 'public/client_errors#options', via: :options

  # Where a page reports that something ran off the right edge. Same shape as
  # the crash reporter above: a log line and nothing else.
  post 'ui_overflow',  to: 'public/ui_overflow#create'
  match 'ui_overflow', to: 'public/ui_overflow#options', via: :options

  # The website concierge. Public, token-scoped, same shape as the beacons.
  post 'concierge/:token', to: 'public/concierge#create'
  # Taking someone's details is a separate act from answering their question.
  post 'concierge/:token/lead', to: 'public/concierge#lead'
  match 'concierge/:token', to: 'public/concierge#options', via: :options
  match 'concierge/:token/lead', to: 'public/concierge#options', via: :options
  # Quinn's website chat (E96): new messages for the widget, and the embedded
  # chat's settings. The loader line a dealer pastes into their own site.
  get 'concierge/:token/chat', to: 'public/concierge#chat'
  get 'concierge/:token/config', to: 'public/concierge#chat_config'
  match 'concierge/:token/chat', to: 'public/concierge#options', via: :options
  match 'concierge/:token/config', to: 'public/concierge#options', via: :options
  get 'chat/:token.js', to: 'public/chat_embed#show', as: :chat_embed_script, format: false
  # A rep's appointments as a calendar feed (E96 phase 2).
  get 'calendar/:token.ics', to: 'public/calendar_feeds#show', as: :rep_calendar_feed, format: false

  # The demo link beacon. Short path for the same reason the page one is: it
  # ships inside a bundle and is called on every design change.
  post 'dv/:token',      to: 'public/demo_tracking#create'
  match 'dv/:token',     to: 'public/demo_tracking#options', via: :options

  post 'pv/:page_id',    to: 'public/page_tracking#create'
  match 'pv/:page_id',   to: 'public/page_tracking#options', via: :options

  # Public tokenized SMS reply links — no authentication required
  get  'r/:token',       to: 'sms_replies#show'
  post 'r/:token/reply', to: 'sms_replies#reply'

  # Public tokenized tracked-link redirects (nurture/campaign attachments)
  get 't/:token', to: 'public/tracked_links#show', as: :tracked_link_redirect
  # Durable links to private files (custom field uploads). See PrivateFiles.durable_url.
  get 'pf/:token', to: 'public/private_files#show', as: :private_file_redirect, constraints: { token: /[^\/]+/ }

  # ==================== PUBLIC CHAMPION LEAD ACCEPT/DECLINE (No Auth Required) ====================
  # One-click Accept/Decline links sent in the Champion lead notification email.
  scope '/cl' do
    get  ':token/accept',  to: 'public/champion_lead_actions#accept',       as: :public_champion_lead_accept
    get  ':token/decline', to: 'public/champion_lead_actions#decline_form', as: :public_champion_lead_decline_form
    post ':token/decline', to: 'public/champion_lead_actions#decline',      as: :public_champion_lead_decline
  end

  # ==================== PUBLIC AGREEMENT SIGNING (No Auth Required) ====================
  get  'sign/:token',          to: 'public/agreement_signing#show'
  post 'sign/:token/view',    to: 'public/agreement_signing#view_agreement'
  post 'sign/:token/sign',    to: 'public/agreement_signing#sign'
  post 'sign/:token/decline', to: 'public/agreement_signing#decline'
  # Website credit applications: the texted code, and answers saved part-way.
  post 'sign/:token/send_code',   to: 'public/agreement_signing#send_code'
  post 'sign/:token/verify_code', to: 'public/agreement_signing#verify_code'
  post 'sign/:token/progress',    to: 'public/agreement_signing#save_progress'
  post 'sign/:token/finish_later', to: 'public/agreement_signing#finish_later'
  post 'sign/:token/co_applicant', to: 'public/agreement_signing#add_co_applicant'
  get  'sign/:token/download', to: 'public/agreement_signing#download'
  # The agreement as it stands, filled in, for a signer to print and read before signing.
  get  'sign/:token/print',    to: 'public/agreement_signing#print_copy'
  # A signed agreement shared by email or text (Agreements::Share), 30-day token.
  get  'agreement_files/:token', to: 'public/agreement_files#show', constraints: { token: %r{[^/]+} }, format: false

  # Inbound workflow triggers (no auth — token-based)
  namespace :api do
    namespace :webhooks do
      post 'inbound/:token', to: 'inbound_workflow_triggers#trigger'
    end
  end

  # ==================== WEBHOOKS (NO AUTH REQUIRED) ====================
  namespace :webhooks do
    # Email tracking pixel (no auth required)
    get 'email/:communication_id/pixel.gif', to: 'email_tracking#pixel', as: :email_pixel
  end
  
  # Inbound email webhook (separate namespace - singular)
  namespace :webhook do
    # Inbound email handling (BCC capture + reply tracking)
    post 'inbound_mail/handle', to: 'inbound_mail#handle'
  end
  
  # Legacy route aliases (for existing SNS subscription)
  post 'webhooks/inbound_mail/process', to: 'webhook/inbound_mail#handle'
  post 'webhooks/inbound_mail/handle', to: 'webhook/inbound_mail#handle'
  
  # Other webhooks (plural namespace)
  namespace :webhooks do
    # Twilio SMS status callbacks (Twilio signature verification)
    post 'twilio/sms/status', to: 'twilio#sms_status'
    post 'twilio/sms/inbound', to: 'twilio#sms_inbound'
    
    # Zego payment webhooks
    post 'zego/processed', to: 'zego#processed'
    post 'zego/canceled', to: 'zego#canceled'
    
    # QuickBooks webhooks
    post 'quickbooks/notifications', to: 'quickbooks#notifications'

    # Stripe Financial Connections webhooks (signature-verified, no auth)
    post 'stripe', to: 'stripe#receive'

    # Facebook Lead Ads webhooks
    get  'facebook/leads', to: 'facebook_leads#verify'
    post 'facebook/leads', to: 'facebook_leads#receive'

    # SES bounce/complaint/delivery notifications via SNS (signature-verified, no auth)
    post 'ses/events', to: 'ses_events#receive'
  end

  # ==================== PUBLIC INTAKE FORMS ====================
  scope path: 'f', module: 'public', as: 'public' do
    get ':public_id', to: 'forms#show', as: :form
    post ':public_id/submit', to: 'forms#submit', as: :form_submit
  end
  
  # ==================== PUBLIC BROCHURES ====================
  get '/b/:public_id', to: 'api/v1/brochures#public_view', as: :public_brochure
  # Homes on the brochure page open in place, so the click never reaches the
  # server on its own. The page reports it here.
  post '/b/:public_id/listing_click', to: 'public/brochure_listing_clicks#create',
                                      as: :public_brochure_listing_click
  
  # ==================== PUBLIC LISTING VIEW ====================
  get '/l/:id', to: 'api/v1/listings#public_view', as: :public_listing
  
  # ==================== PUBLIC BLOG (No Auth Required) ====================
  get 'api/public/websites/:token/blog', to: 'api/public/blog_posts#index'
  get 'api/public/websites/:token/blog/categories', to: 'api/public/blog_posts#categories'
  get 'api/public/websites/:token/blog/:slug', to: 'api/public/blog_posts#show'
  
  # ==================== PUBLIC SYNDICATION FEEDS ====================
  namespace :public do
    get 'feeds/:id', to: 'syndication_feeds#show', as: :syndication_feed

    # A dealer's name, logo and brand colour, for the sign-in page their own
    # website sends visitors to. Pre-auth by necessity — see the controller.
    get 'branding', to: 'branding#show'

    # Vacancies from Renter Insight, for a landlord's rental listings block.
    get 'rental_listings', to: 'rental_listings#index'

    # A website's Google rating and reviews, read live (see GooglePlaces).
    get 'google_reviews', to: 'google_reviews#show'

    # ==================== PUBLIC INVENTORY (Vehicle Catalog) ====================
    # A lead form's visitor view, for a form embedded in a dealer's site.
    get 'intake_forms/:id', to: 'intake_forms#show', as: :intake_form

    resources :inventory, only: [:index, :show], controller: 'inventory' do
      collection do
        get :filters  # Get available filter options
        get :featured # A website's hand-picked Featured Homes, in order
      end
    end

    # ==================== TRUEBUILD (design a home) ====================
    get  'truebuild/homes/:vehicle_id', to: 'truebuild#home'
    get  'truebuild/models', to: 'truebuild#models'
    get  'truebuild/models/:variant_id', to: 'truebuild#model'
    get  'truebuild/models/:variant_id/trueview', to: 'truebuild#trueview'
    get  'truebuild/finishes', to: 'truebuild#finishes'
    post 'truebuild/price', to: 'truebuild#price'
    post 'truebuild/designs', to: 'truebuild#create_design'
    get  'truebuild/designs/:design_token', to: 'truebuild#show_design'
    post 'truebuild/designs/:design_token/events', to: 'truebuild#design_event'
    get  'truebuild/buyer', to: 'truebuild#buyer'

    # ==================== PUBLIC LAND + HOME PACKAGES ====================
    get 'land_home_packages', to: 'land_home_packages#index'

    # ==================== PUBLIC LAND PARCELS ====================
    resources :land_parcels, only: [:index, :show], controller: 'land_parcels' do
      collection do
        get :filters
      end
    end
  end
  
  # ==================== PUBLIC QUOTES ====================
  get '/q/:token', to: 'api/public/quotes#show', as: :public_quote
  post '/q/:token/accept', to: 'api/public/quotes#accept', as: :public_quote_accept
  post '/q/:token/reject', to: 'api/public/quotes#reject', as: :public_quote_reject
  
  # ==================== PUBLIC WARRANTY CLAIMS ====================
  get '/w/:token', to: 'api/public/warranty_claims#show', as: :public_warranty_claim
  post '/w/:token/respond', to: 'api/public/warranty_claims#respond', as: :public_warranty_claim_respond
  
  # ==================== PUBLIC INVOICES ====================
  get '/invoice/:token', to: 'public/invoices#show', as: :public_invoice
  get '/invoice/:token/pdf', to: 'public/invoices#pdf', as: :public_invoice_pdf
  
  # API endpoints for public forms (for frontend)
  namespace :api do
    # ==================== PUBLIC INVITATIONS (No Auth Required) ====================
    namespace :public do
      get 'invitations/verify', to: 'invitations#verify_token'
      post 'invitations/accept', to: 'invitations#accept'
      # Help approved on staging, for production to copy (E75); token protected.
      get 'guide_sync/approved', to: 'guide_sync#approved'
      # A training video's share link (E88): plays without signing in.
      put 'training_video_drafts/:slug', to: 'training_video_drafts#upsert'
      post 'training_video_drafts/:slug/files', to: 'training_video_drafts#file'
      get 'training_videos/series/:module_key', to: 'training_videos#series'
      get 'training_videos/:token', to: 'training_videos#show'
      post 'training_videos/:token/play', to: 'training_videos#play'
    end
    
    # ==================== PUBLIC INVOICE PAYMENTS (No Auth Required) ====================
    namespace :v1 do
      namespace :public do
        resources :invoice_payments, only: [], param: :token do
          member do
            get '', action: :show
            post :process_payment
          end
        end
      end
    end

    # ==================== PUBLIC PROJECT PROGRESS (No Auth Required) ====================
    namespace :v1 do
      namespace :public do
        get 'project-progress/:token', to: 'project_progress#show', as: :public_project_progress
        # Customer approval gate actions (token-scoped, no auth)
        post 'project-progress/:token/reviews/:assignment_id/approve',          to: 'project_progress#approve'
        post 'project-progress/:token/reviews/:assignment_id/request_revision', to: 'project_progress#request_revision'
        post 'project-progress/:token/reviews/:assignment_id/reject',           to: 'project_progress#reject'
      end
    end

    scope path: 'f' do
      get ':public_id', to: '/public/forms#show'
      post ':public_id/submit', to: '/public/forms#submit'
    end
    
    # ==================== V1 API ====================
    namespace :v1 do
      # Lightweight auth/token health check
      get 'health/ping', to: 'health#ping'

      # Resolve a deep-linked record to the company/location it lives in, so an
      # emailed link can put the user in the right context automatically.
      get 'deep_links/resolve', to: 'deep_links#resolve'

      # ==================== CATALOG SUBSCRIPTIONS (Surface A — dealer opt-in) ====================
      resources :catalog_subscriptions, only: %i[index create update destroy] do
        get :homes, on: :member
      end
      resources :truebuild_factories, only: %i[index create destroy]

      # ==================== TRACKED LINKS (Attachment Engagement) ====================
      resources :tracked_links, only: %i[index show] do
        collection do
          get :prospect_interest
        end
      end

      # ==================== IMPORT / EXPORT ENGINE ====================
      resources :import_jobs, only: %i[index show create destroy] do
        member do
          post :preview
          post :start
          post :rollback
        end
      end
      resources :import_templates, only: %i[index show create update destroy]
      # One sale over every home for sale, or chosen builders
      resource :storewide_sale, only: %i[show update], controller: 'storewide_sales'
      # TrueBuild: this dealer's pricing layer over the platform catalog
      get    'truebuild_pricing', to: 'truebuild_pricing#show'
      put    'truebuild_pricing/terms', to: 'truebuild_pricing#update_terms'
      post   'truebuild_pricing/rules', to: 'truebuild_pricing#create_rule'
      patch  'truebuild_pricing/rules/:id', to: 'truebuild_pricing#update_rule'
      delete 'truebuild_pricing/rules/:id', to: 'truebuild_pricing#destroy_rule'
      get    'truebuild_pricing/plans', to: 'truebuild_pricing#plans'
      get    'truebuild_pricing/options', to: 'truebuild_pricing#options'
      get    'truebuild_pricing/option_search', to: 'truebuild_pricing#option_search'
      get    'truebuild_pricing/option_names', to: 'truebuild_pricing#option_names'
      post   'truebuild_pricing/preview', to: 'truebuild_pricing#preview'
      get    'truebuild_pricing/price_list', to: 'truebuild_pricing#price_list'
      get    'truebuild_pricing/home_defaults', to: 'truebuild_pricing#home_defaults'
      get    'truebuild_pricing/surcharge_rules', to: 'truebuild_pricing#surcharge_rules'
      put    'truebuild_pricing/surcharge_rules', to: 'truebuild_pricing#save_surcharge_rules'
      post   'truebuild_pricing/price_list/remember', to: 'truebuild_pricing#remember_price'
      post   'truebuild_pricing/price_list/grid', to: 'truebuild_pricing#save_price_grid'
      post   'truebuild_pricing/colors', to: 'truebuild_pricing#create_color'
      patch  'truebuild_pricing/colors/:id', to: 'truebuild_pricing#update_color'
      delete 'truebuild_pricing/colors/:id', to: 'truebuild_pricing#destroy_color'
      post   'truebuild_pricing/colors/:id/hide', to: 'truebuild_pricing#hide_color'
      delete 'truebuild_pricing/colors/:id/hide', to: 'truebuild_pricing#unhide_color'
      get    'truebuild_pricing/upgrades', to: 'truebuild_pricing#upgrades'
      post   'truebuild_pricing/upgrades', to: 'truebuild_pricing#create_upgrade'
      patch  'truebuild_pricing/upgrades/:id', to: 'truebuild_pricing#update_upgrade'
      delete 'truebuild_pricing/upgrades/:id', to: 'truebuild_pricing#destroy_upgrade'
      get    'truebuild_pricing/addons', to: 'truebuild_pricing#addons'
      post   'truebuild_pricing/addons', to: 'truebuild_pricing#create_addon'
      post   'truebuild_pricing/fees', to: 'truebuild_pricing#create_fee'
      patch  'truebuild_pricing/addons/:id', to: 'truebuild_pricing#update_addon'
      delete 'truebuild_pricing/addons/:id', to: 'truebuild_pricing#destroy_addon'
      get    'truebuild_designs', to: 'truebuild_designs#index'
      get    'truebuild_homes', to: 'truebuild_homes#index'
      patch  'truebuild_homes/:id', to: 'truebuild_homes#update'
      post   'truebuild_designs/:id/quote', to: 'truebuild_designs#create_quote'
      # A deal's home build (E49): the model and the options chosen for it.
      get    'deal_sheets', to: 'deal_sheets#index'
      # The contract's sale details: the Deal Sheet's sections 4 and 5 (DealSaleDetails).
      get    'deals/:deal_id/sale_details', to: 'deal_sale_details#show'
      patch  'deals/:deal_id/sale_details', to: 'deal_sale_details#update'
      get    'deals/:deal_id/home', to: 'deal_homes#show'
      post   'deals/:deal_id/home/serial', to: 'deal_homes#serial'
      get    'deals/:deal_id/home_build', to: 'deal_home_builds#show'
      post   'deals/:deal_id/home_build', to: 'deal_home_builds#create'
      patch  'deals/:deal_id/home_build', to: 'deal_home_builds#update'
      delete 'deals/:deal_id/home_build', to: 'deal_home_builds#destroy'
      get    'deals/:deal_id/home_build/models', to: 'deal_home_builds#models'
      get    'deals/:deal_id/home_build/options', to: 'deal_home_builds#options'
      post   'deals/:deal_id/home_build/reprice', to: 'deal_home_builds#reprice'
      post   'deals/:deal_id/home_build/versions', to: 'deal_home_builds#create_version'
      post   'deals/:deal_id/home_build/make_live', to: 'deal_home_builds#make_live'
      post   'deals/:deal_id/home_build/lines', to: 'deal_home_builds#create_line'
      patch  'deals/:deal_id/home_build/lines/:id', to: 'deal_home_builds#update_line'
      delete 'deals/:deal_id/home_build/lines/:id', to: 'deal_home_builds#destroy_line'
      post   'deals/:deal_id/home_build/lines/:id/split', to: 'deal_home_builds#split_line'
      get    'deals/:deal_id/home_build/split_names', to: 'deal_home_builds#split_names'
      post   'deals/:deal_id/home_build/lines/:id/report_price', to: 'deal_home_builds#report_price'
      post   'deals/:deal_id/home_build/lines/:id/correct_cost', to: 'deal_home_builds#correct_cost'
      post   'deals/:deal_id/home_build/remember', to: 'deal_home_builds#remember'
      post   'deals/:deal_id/home_build/colors', to: 'deal_home_builds#create_color'
      post   'deals/:deal_id/home_build/colors/hide', to: 'deal_home_builds#hide_color'
      post   'deals/:deal_id/home_build/upgrades/remove', to: 'deal_home_builds#remove_upgrade'
      post   'deals/:deal_id/home_build/doc_fee/use', to: 'deal_home_builds#use_doc_fee'
      post   'deals/:deal_id/home_build/home_status', to: 'deal_home_builds#home_status'
      get    'deals/:deal_id/home_build/suppliers', to: 'deal_home_builds#suppliers'
      post   'deals/:deal_id/home_build/purchase_order', to: 'deal_home_builds#create_purchase_order'
      get    'deals/:deal_id/home_build/purchase_order/preview', to: 'deal_home_builds#preview_purchase_order'
      get    'deals/:deal_id/home_build/agreement/preview', to: 'deal_home_builds#preview_agreement'
      post   'deals/:deal_id/home_build/purchase_order/:po_id/refresh', to: 'deal_home_builds#refresh_purchase_order'
      get    'deals/:deal_id/home_build/sheets', to: 'deal_home_builds#sheets'
      get    'deals/:deal_id/home_build/agreement', to: 'deal_home_builds#agreement_check'
      post   'deals/:deal_id/home_build/agreement', to: 'deal_home_builds#create_agreement'
      post   'deals/:deal_id/home_build/unlock', to: 'deal_home_builds#unlock'
      get    'deals/:deal_id/home_build/buyer_change_order', to: 'deal_home_builds#buyer_change_order'
      post   'deals/:deal_id/home_build/buyer_change_order', to: 'deal_home_builds#create_buyer_change_order'
      get    'truebuild_pricing/updates/:id', to: 'truebuild_pricing#show_update'
      post   'truebuild_pricing/updates/:id/accept', to: 'truebuild_pricing#accept_update'
      post   'truebuild_pricing/updates/:id/decline', to: 'truebuild_pricing#decline_update'

      resources :export_jobs, only: %i[index show create] do
        member { get :download }
        collection do
          get :policy
          # List and report exports are built in the browser; this records them.
          post :record
        end
      end
      scope path: 'import_export', controller: 'import_export_metadata' do
        get 'modules',                       action: :modules
        get 'modules/:module_type/fields',    action: :fields
        get 'modules/:module_type/sample_csv', action: :sample_csv
      end

      # ==================== DEAL DESK ====================
      scope path: 'deal_desk' do
        # Config dropdowns (read-only) for the desk workspace.
        resources :lender_programs, only: [:index], controller: 'deal_desk_lender_programs'
        resources :fee_templates,   only: [:index], controller: 'deal_desk_fee_templates'
        resources :fni_products,    only: [:index, :create, :update, :destroy], controller: 'deal_desk_fni_products'

        resources :scenarios, only: %i[index show create update destroy],
                              controller: 'deal_desk_scenarios' do
          collection do
            post :solve     # reverse-solve a lever for a target payment
            post :compare   # comparable-unit matching + ranking
            post :grid      # payment matrix: engine-computed cell per (term, cash_down) pair
            post :ai_solve  # AI interprets intent; engine computes; returns ranked options
          end
          member do
            post :select          # flag selected (single per deal); does NOT mutate the deal
            post :apply           # deliberately write the structure back to the deal
            post :apply_unit_swap   # MANAGER ONLY: swap this unit onto the deal (captures baseline)
            post :revert_unit_swap  # MANAGER ONLY: undo a swap, restore the deal's baseline
            post :generate_quote  # turn the selected scenario into a Quote
            post :transfer_unit   # MANAGER ONLY: commit a cross-location unit
            get  :summary, defaults: { format: 'pdf' }  # /scenarios/:id/summary.pdf
          end
        end

        # Public-token scenario shares (customer-facing SMS/email leave-behind).
        # Authenticated create; the show endpoint is public (skip_before_action in
        # DealDeskSharesController) so the customer can hit it from an SMS link
        # without an account. The `:token` constraint allows base64url characters.
        resources :shares, only: [:create], controller: 'deal_desk_shares' do
          collection do
            post :preview  # dry-run: build the same customer payload without persisting
          end
        end
        get 'shares/:token', to: 'deal_desk_shares#show', constraints: { token: /[A-Za-z0-9_\-]+/ }
      end

      # ==================== AI REPORT QUERY ====================
      scope 'report-ai', as: 'report_ai' do
        post 'ask',               to: 'report_ai#ask'
        post 'export',            to: 'report_ai#export_answer'
        post 'save',              to: 'report_ai#save_answer'
        post 'classify',          to: 'report_ai#classify'
        post 'execute',           to: 'report_ai#execute'
        post 'contextual',        to: 'report_ai#contextual'
        get  'usage',             to: 'report_ai#usage'
        get  'suggested',         to: 'report_ai#suggested'
        get  'history',           to: 'report_ai#history'
        get  'platform-insights', to: 'report_ai#platform_insights'
        post 'trigger-digest',    to: 'report_ai#trigger_digest'
        post 'refresh-digest',     to: 'report_ai#refresh_digest'
        get  'digest-drilldown',   to: 'report_ai#digest_drilldown'
        get  'failure-log',        to: 'report_ai#failure_log'
      end

      # Listing partners, dealer side: list platform partners, save own account number
      resources :listing_partners, only: [:index, :update]

      # ==================== COMPANY SETTINGS (OPERATIONAL) ====================
      scope path: 'company_settings', controller: 'company_settings' do
        get 'operational', action: :show_operational
        patch 'operational', action: :update_operational
        get 'company_profile', action: :show_company_profile
        patch 'company_profile', action: :update_company_profile
        get 'project_management', action: :show_project_management
        patch 'project_management', action: :update_project_management
        get 'branding', action: :show_branding
        patch 'branding', action: :update_branding
        get 'communication', action: :show_communication
        patch 'communication', action: :update_communication
        patch 'rbac', action: :update_rbac
        get 'loan', action: :show_loan
        patch 'loan', action: :update_loan
        get 'service_warranty_policy', action: :show_service_warranty_policy
        patch 'service_warranty_policy', action: :update_service_warranty_policy
        get 'portal_modules', action: :show_portal_modules
        patch 'portal_modules', action: :update_portal_modules
        patch :save_communication_settings
        delete :clear_communication_settings
        get 'form_states', action: :show_form_states
        patch 'form_states', action: :update_form_states
        get 'tax_rate_for_state', action: :tax_rate_for_state
        get 'ai_settings', action: :ai_settings
        patch 'ai_settings', action: :update_ai_settings
        get 'embed_inventory_config', action: :show_embed_inventory_config
        patch 'embed_inventory_config', action: :update_embed_inventory_config
      end
      
      # ==================== GLOBAL SEARCH ====================
      get 'search/global', to: 'search#global'
      # Typeahead for related-record pickers — the five linkable types, each
      # result carrying its parent ids so one pick fills the rest of the ladder.
      get 'search/related', to: 'search#related'

      # ==================== COMPANIES (Platform Admin) ====================
      scope path: 'companies', controller: 'companies' do
        get 'accessible', action: :accessible
        get ':id/locations', action: :locations
      end
      
      # ==================== NOTES ====================
      resources :notes, only: [:index, :create, :update, :destroy]

      # ==================== ACTIVITY LOGS ====================
      resources :activity_logs, only: [:index] do
        collection do
          get :my_activity
          get 'account/:account_id', action: :account_feed, as: :account_feed
          get 'entity/:trackable_type/:trackable_id', action: :entity_feed, as: :entity_feed
          get :stats
        end
      end
      
      # A rep's own hours, blocked time and calendar feeds; Quinn AI books
      # visits only in open time (E96 phase 2).
      resource :my_availability, only: %i[show update], controller: 'my_availability' do
        post :reset_feed
        post :blocks, action: :create_block
        delete 'blocks/:block_id', action: :destroy_block
      end

      # ==================== USER SETTINGS ====================
      scope path: 'user_settings', controller: 'user_settings' do
        get 'profile'
        patch 'profile', action: 'update_profile'
        post 'change_password'
        post 'test_digest'
        get 'security'
        patch 'security', action: 'update_security'
        get 'login_activity'
        get 'notifications'
        patch 'notifications', action: 'update_notifications'
      end
      
      # ==================== USER EMAIL CONNECTIONS ====================
      resources :user_email_connections, path: 'user-email-connections' do
        member do
          post :test
          post :set_default
          post :send_verification
        end
        collection do
          get :check_domain
          post :verify  # Token-based verification (no auth on token itself)
        end
      end
      
      # ==================== SETTINGS (Public Inventory) ====================
      namespace :settings do
        patch :company
        post :regenerate_public_inventory_token
      end

      # ==================== COMPANY LABELS ====================
      # Who gets texts that answer nothing the dealer sent (ColdTextHandler).
      get 'company/unmatched_texts', to: 'unmatched_texts#show'
      put 'company/unmatched_texts', to: 'unmatched_texts#update'
      get 'company/unowned_replies', to: 'unowned_replies#show'
      put 'company/unowned_replies', to: 'unowned_replies#update'
      scope path: 'company', controller: 'labels' do
        get    'labels',         action: :show
        put    'labels',         action: :update
        patch  'labels',         action: :update
        post   'labels/reset',   action: :reset
        delete 'labels/:key',    action: :destroy
      end

      # ==================== SIDE MENU (hidden items) ====================
      scope path: 'company', controller: 'menu_settings' do
        get   'menu', action: :show
        put   'menu', action: :update
        patch 'menu', action: :update
      end

      # ==================== APPOINTMENT REMINDERS ====================
      scope path: 'company', controller: 'appointment_reminder_settings' do
        get   'appointment-reminders', action: :show
        put   'appointment-reminders', action: :update
        patch 'appointment-reminders', action: :update
      end

      # ==================== QUICK LOG OPTIONS ====================
      scope path: 'company', controller: 'quick_log_options' do
        get   'quick-log', action: :show
        put   'quick-log', action: :update
        patch 'quick-log', action: :update
      end
      # Land zoning choices (Company Settings, Customize, Land Zoning)
      scope path: 'company', controller: 'land_zoning_options' do
        get   'land-zoning', action: :show
        put   'land-zoning', action: :update
        post  'land-zoning/add', action: :add
      end

      # ==================== CONVERSION TRACKING ====================
      # Company default + per-location overrides for public-form ad tracking.
      scope path: 'company', controller: 'tracking_settings' do
        get   'tracking-settings', action: :show
        put   'tracking-settings', action: :update
        patch 'tracking-settings', action: :update
      end

      # Field-level tooltip overrides (system + custom fields). Same shape as
      # labels — see Api::V1::FieldTooltipsController.
      scope path: 'company', controller: 'field_tooltips' do
        get    'field-tooltips',                          action: :index
        put    'field-tooltips',                          action: :update
        patch  'field-tooltips',                          action: :update
        post   'field-tooltips/reset',                    action: :reset
        delete 'field-tooltips/:module/:field_key',       action: :destroy, constraints: { module: /[^\/]+/, field_key: /[^\/]+/ }
      end
      
      # ==================== NOTIFICATIONS ====================
      resources :notifications, only: [:index, :show, :destroy] do
        collection do
          get :unread_count
          patch :mark_all_read
          delete :bulk_destroy
          post :bulk_mark_read
          post :broadcast
          post :preview_recipients
          get :stats
          post :test  # Test notification endpoint
        end
        member do
          patch :mark_as_read
          patch :mark_as_unread
          # Where a push tap lands: resolves the notification to a route, a
          # company and a location the client can switch to before navigating.
          get :target
          get 'attachments/:attachment_id', action: :download_attachment, as: :download_attachment
        end
      end
      
      resources :notification_preferences, path: 'notification-preferences' do
        collection do
          patch :bulk_update
          post :reset_defaults
          patch 'category/:category', action: :update_category
        end
      end
      
      # Notification Settings (Unified Reminder System)
      resource :notification_settings, only: [:show, :update], path: 'notification_settings'

      # Mobile push device registration (OneSignal via the Natively shell).
      # :id is the OneSignal player id, not a database id, so the constraint
      # keeps the UUID's dashes from being read as a format segment.
      # Biometric unlock (Face ID / fingerprint). #exchange is the only
      # unauthenticated one: the stored token is itself the credential, and the
      # phone only releases it after a successful biometric check.
      resources :device_sessions, path: 'device-sessions', only: [:index, :create, :destroy] do
        collection do
          post :exchange
          delete :destroy_all, path: ''
        end
      end

      resources :push_subscriptions, path: 'push-subscriptions', only: [:index, :create, :destroy],
                                     constraints: { id: /[^\/]+/ } do
        collection do
          post :test
        end
      end
      
      # ==================== TASKS ====================
      resources :tasks do
        member do
          post :complete
          post :reopen
        end
        
        collection do
          get :stats
        end
      end

      # ==================== WORKFLOW AUTOMATION ====================
      resources :workflow_rules do
        collection do
          post :preview_unsaved, path: 'preview'
          post :ai_generate
          post :ai_accept
          post :ai_refine
        end
        member do
          post :activate
          post :pause
          post :resume
          post :archive
          post :validate
          post :preview
          post :send_test
          get  :runs
        end
      end
      resources :workflow_runs, only: [:index, :show] do
        member do
          post :cancel
          post :retry
          get  :steps
        end
      end
      resources :workflow_events, only: [:index]
      resources :workflow_templates, only: [:index, :show] do
        member do
          post :activate
        end
      end
      resources :plays, only: [:index, :show] do
        collection do
          get :board
          get :demo_clock
          patch :demo_clock
        end
        member do
          post :install
          patch :customize
          post :uninstall
          get :performance
          get :leads
          get 'leads/:lead_id', action: :lead_journey, as: :lead_journey
          post :start
          post :dismiss
          post :restore
          post :duplicate
          get :readiness
        end
      end
      resources :workflow_approvals, only: [:index, :show] do
        member do
          post :approve
          post :reject
        end
      end
      resources :workflow_inbound_triggers
      get 'workflow_metrics', to: 'workflow_metrics#index'
      get 'workflow_field_options', to: 'workflow_field_options#index'

      # ==================== PROJECTS ====================
      # Review Updates: project work waiting on someone (E87)
      resources :review_items, only: %i[index] do
        collection { get :counts }
        member do
          post :seen
          post :reopen
        end
      end

      # Bids & Quotes across every project (E87)
      get 'bids_board', to: 'bids_board#index'
      get 'bids_board/counts', to: 'bids_board#counts'

      # Dealer and installer company links, and the jobs handed across (E68 step 5)
      resources :company_links, only: %i[index create] do
        member do
          post :accept
          post :end, action: :end_link
          get :events
          get :rate_cards
          post :rate_cards, action: :submit_rate_card
        end
      end
      # Rate cards, price requests and change orders (E68 step 6)
      resources :link_rate_cards, only: [] do
        member do
          post :approve
          post :decline
          post :withdraw
        end
      end
      resources :project_links, only: [] do
        member do
          post :cancel
          post :accept
          post :decline
          post :bill
          post :changes, action: :request_change
        end
      end
      resources :project_link_changes, only: [] do
        member do
          post :approve
          post :decline
          post :withdraw
        end
      end
      # E106: the dealer's scope changes, answered by the installer
      post 'project_link_scope_changes/:id/no_charge', to: 'project_link_scope_changes#no_charge'
      get 'projects/:project_id/who_hears', to: 'project_change_audience#show'

      resources :projects do
        collection do
          get :summary
          get :grid
        end
        member do
          post :advance_phase
          post :undo_advance
          post :set_phase_status
          post :skip_phase
          post :toggle_task   # POST body: { phase_id:, task_id: }
          post :assign_phase_task_contractor     # POST body: { phase_id:, task_id:, contractor_id: }
          delete :unassign_phase_task_contractor  # DELETE body: { phase_id:, task_id:, contractor_id: }
          post :assign_phase_task_user            # POST body: { phase_id:, task_id:, user_id: }
          delete :unassign_phase_task_user        # DELETE body: { phase_id:, task_id: }
          post :assign_phase                      # POST body: { phase_id:, assigned_vendor_id?, assigned_to_id?, apply_to_tasks, preview }
          post :assign_project                    # POST body: { assigned_vendor_id?, assigned_to_id?, apply_to_phases, preview }
          delete :assignment_issues, action: :dismiss_assignment_issues
          get :export_pdf
          post :flush_assignment_notifications
          post :pause_assignment_notifications
          post :resume_assignment_notifications
          post :skip_assignment_notification
          post :unskip_assignment_notification
        end
        # Nested phase tasks (CRUD only — toggle uses project member action above)
        resources :phases, only: [:create, :update], controller: 'project_phases' do
          collection do
            post :reorder
          end
          resources :tasks, controller: 'project_phase_tasks', only: [:index, :create, :update, :destroy]
          # Phase 2A: Rich project tasks (with checklists, dependencies, etc.)
          resources :project_tasks, controller: 'project_tasks', only: [:index, :create] do
            collection do
              post :reorder
            end
          end
          # Work logs on phase tasks (dealer ↔ contractor bidirectional)
          resources :phase_tasks, controller: 'phase_task_work_logs', only: [] do
            member do
              get :work_logs, action: :index
              post :work_logs, action: :create
            end
          end
        end

        # Phase 2A: Project tasks (show/update/destroy at project level)
        resources :project_tasks, controller: 'project_tasks', only: [:show, :update, :destroy], as: :project_task_detail do
          member do
            patch :update_status
            post :assign_contractor
            delete :unassign_contractor
          end

          resources :checklists, controller: 'project_task_checklists', only: [:create, :update, :destroy] do
            member do
              post :add_item
            end
          end

          resources :checklist_items, controller: 'project_task_checklists', only: [] do
            member do
              patch :toggle_item
              delete :delete_item
            end
          end
        end

        # Phase 2A: Notification preferences
        resources :notification_preferences, controller: 'project_notification_preferences', only: [:index, :create, :update, :destroy] do
          collection do
            post :auto_setup
          end
        end

        # Hand the project or a phase to a linked installer company (E68 step 5)
        resources :project_links, only: %i[index create] do
          get :handover_preview, on: :collection
        end

        # Bids on a phase or the whole project (E68 step 4)
        resources :bid_requests, controller: 'project_bid_requests', only: %i[index create] do
          member do
            post :invite
            post :record_bid
            post :award
            post :undo_award
            post :cancel
          end
        end

        # Phase 2D: Cost tracking, materials, documents
        resources :cost_items, controller: 'project_cost_items' do
          collection do
            get :summary
            get :duplicates
          end
          member do
            post :approve
          end
        end

        resources :materials, controller: 'project_material_usages' do
          member do
            post :check_out
            post :mark_used
            post :return_parts
          end
          collection do
            get :search_parts
          end
        end

        resources :documents, controller: 'project_documents' do
          # Email the buyer that new photos are on their project (E102)
          post :notify_client, on: :collection
        end
        # Share quote details with installers: a scope sheet without prices
        resource :quote_details, controller: 'project_quote_details', only: %i[show create destroy]
      end

      # Phase 2A: Offline sync
      post 'offline_sync', to: 'offline_sync#create'

      resources :project_templates, path: 'project-templates' do
        member do
          post :duplicate
        end
      end

      # ==================== CALENDAR ====================
      scope path: 'calendar', controller: 'calendar' do
        get 'events'
        get 'views', action: :available_views
        get 'stats'
      end
      
      # ==================== DASHBOARD ====================
      scope path: 'dashboard', controller: 'dashboard' do
        get 'presets', action: :presets
        get 'layout/:preset_id', action: :layout
        post 'layout/:preset_id', action: :save_layout
        delete 'layout/:preset_id', action: :reset_layout
        get 'metrics/:card_type', action: :metrics
      end
      
      # ==================== WORKQUEUE ====================
      get 'workqueue/summary', to: 'workqueue#summary'
      get 'workqueue/items',   to: 'workqueue#items'
      post 'workqueue/demo_refresh', to: 'workqueue#demo_refresh'

      # Set a record aside while working the queue. Reversible, and undone on
      # its own by anything newer than the dismissal.
      post   'workqueue/dismiss', to: 'workqueue#dismiss'
      delete 'workqueue/dismiss', to: 'workqueue#undismiss'

      # ==================== SERVICE TICKETS ====================
      resources :service_tickets, path: 'service-tickets' do
        member do
          post :upload_attachments, path: 'upload-attachments'
          patch 'attachments/:attachment_id/audience', action: :set_attachment_audience
          post :mark_warranty_suspected, path: 'mark-warranty-suspected'
          post :mark_warranty, path: 'mark-warranty'
          post :unmark_warranty, path: 'unmark-warranty'
          post :set_line_billing, path: 'set-line-billing'
          post :generate_customer_invoice, path: 'generate-customer-invoice'
          post :generate_warranty_claim, path: 'generate-warranty-claim'
          post :generate_both, path: 'generate-both'
          post :assign_contractor, path: 'assign-contractor'
          delete :unassign_contractor, path: 'unassign-contractor'
          post :resend_contractor_notification, path: 'resend-contractor-notification'
          get :contractor_notifications, path: 'contractor-notifications'
        end
        
        collection do
          get :stats
        end

        # Complaints. Each issue owns its own parts, labor and pay type.
        resources :issues, controller: 'service_ticket_issues', only: %i[index show create update destroy] do
          member do
            post :request_authorization, path: 'request-authorization'
            post :record_authorization, path: 'record-authorization'
          end

          collection do
            post :reorder
          end
        end
      end

      # ==================== SERVICE ISSUE TEMPLATES ====================
      resources :service_issue_templates, path: 'service-issue-templates',
                                          only: %i[index create update destroy] do
        collection do
          post :reorder
        end
      end

      # ==================== VENDORS (unified contractors + suppliers) ====================
      resources :vendors do
        member { post :email_consent, path: 'email-consent' }
        resources :contacts, controller: 'vendor_contacts', only: [:index, :create, :update, :destroy] do
          member { post :sms_consent, path: 'sms-consent' }
        end
      end

      # ==================== CONTRACTORS ====================
      resources :contractors do
        member do
          post :sms_consent, path: 'sms-consent'
          # Dealer generates a portal code to read to the contractor directly,
          # for when email and SMS don't arrive.
          post :portal_access_code, path: 'portal-access-code'
        end

        collection do
          get :stats
          get :vendors
        end

        resources :contractor_assignments, only: [:index, :create, :update, :destroy]
      end

      # E107: contractor's proposed dates, confirmed or turned down by the dealer
      post 'contractor_assignments/:id/confirm_dates', to: 'contractor_dates#confirm'
      post 'contractor_assignments/:id/decline_dates', to: 'contractor_dates#decline'

      # Contractor Reviews (dealer-side approval workflow)
      resources :contractor_reviews, path: 'contractor-reviews', only: [:index, :show] do
        member do
          post :approve
          post :request_revision
          post :reject
          post :act_on_behalf  # Dealer records the customer's decision on their behalf
        end
      end

      # ==================== WARRANTY SYSTEM ====================
      # Manufacturers
      resources :manufacturers, only: [:index, :show]
      
      # Warranty Claims
      resources :warranty_claims, path: 'warranty-claims' do
        member do
          post :submit
          post :approve
          post :deny
          post :request_more_info
          post :resubmit
          post :reopen
          post :close
          post :record_payment
          post :add_note, path: 'notes'
          get :public_link
        end
        collection do
          get :stats
        end
      end
      
      # Manufacturer AR Transactions
      resources :manufacturer_ar_transactions, path: 'manufacturer-ar-transactions' do
        member do
          post :mark_short_paid
          post :write_off
        end
        collection do
          get :stats
        end
      end
      
      # Manufacturer AR Payments
      resources :manufacturer_ar_payments, path: 'manufacturer-ar-payments' do
        member do
          post :upload_attachments
        end
      end
      
      # ==================== WEBSITE BUILDER ====================
      # Landing pages are WebsitePages with page_kind 'landing', so they inherit
      # domains, SSL, host resolution and SSR from the website builder. Separate
      # controller because the surface differs: publish state, campaign linkage,
      # bound forms and cloning, rather than a page inside a site tree.
      resources :landing_pages, only: %i[index show create update destroy] do
        member do
          post :publish
          post :unpublish
          post :duplicate
          post :clone_to_locations
          get :analytics
          get :visitors
        end
        collection do
          post :ai_generate
          post :import_html
          # Settings shared by every landing page, held on the marketing
          # container they all live in: today, the chat assistant.
          get  :settings
          patch :settings
          # Every page's headline numbers in one table. Declared on the
          # collection, so it does not collide with the member :analytics that
          # reports on one.
          get :comparison
        end
      end

      # Site Content Profiles — scan a client's existing site into reusable
      # content. Projection into templates happens on the frontend, where the
      # templates live.
      resources :site_content_profiles, only: %i[index show create update destroy] do
        member do
          post :rotate_preview_token
          get :engagement   # Has the prospect opened the demo, and what held them
          post :run_seo_audit  # Grade a site scanned before the audit existed
          get :seo_report_pdf  # The review as a branded document, internal view
        end
        collection do
          get :inventory_lots
          get 'by_token/:token', action: :by_token  # PUBLIC - shareable preview
          post :import  # A profile scanned on a machine that could reach the site
        end
      end

      resources :websites do
        member do
          post :publish
          post :unpublish
          post :sync_branding  # Sync branding from Company/Location settings
          get :analytics       # Traffic sources, most-viewed homes, and the path to sales
          # Grade the site before anyone can see it. Renders the pages in
          # process, so a draft with no host and no DNS can still be checked.
          get :seo_check
        end
        
        collection do
          get :stats
          get :branding_preview  # Preview branding before sync
          get :showcase_inventory  # Own inventory, or a demo lot, for the design showcase
          get 'by_token/:token', action: :by_token  # ⭐ PUBLIC - Preview website by token
          get 'by_slug_public/:slug', action: :by_slug_public  # ⭐ PUBLIC - Preview website by slug (Safari compatible)
          get 'by_slug/:slug', action: :by_slug  # Authenticated preview by slug
        end
        
        # Website Pages (nested under websites)
        resources :pages, controller: 'website_pages' do
          member do
            post :show_page, path: 'show'
            post :hide_page, path: 'hide'
            post :reorder
          end
          
          collection do
            post :bulk_reorder
          end
        end
        
        # Featured Homes picked for this site (whole list read + replaced at once)
        get 'featured_homes', to: 'website_featured_homes#index'
        get 'featured_homes/candidate', to: 'website_featured_homes#candidate'
        put 'featured_homes', to: 'website_featured_homes#replace'

        # Find the dealer's Google listing for the reviews section
        get 'google_places', to: 'website_google_places#index'

        # The arrival popup (flyer, video, dates), read and replaced whole
        get 'promo_popup', to: 'website_promo_popups#show'
        put 'promo_popup', to: 'website_promo_popups#update'

        # Edit Website, Inventory: show prices switch, hide rules, homes list
        get 'inventory_settings', to: 'website_inventory#show'
        put 'inventory_settings', to: 'website_inventory#update'
        get 'inventory_homes', to: 'website_inventory#homes'

        # Website Media (nested under websites)
        resources :media, controller: 'website_media'
        
        # Blog Posts (nested under websites)
        resources :blog_posts, path: 'blog/posts', controller: 'blog_posts' do
          member do
            post :publish
            post :unpublish
            post :schedule
            post :increment_views
          end
        end
        
        # Blog Categories (nested under websites)
        resources :blog_categories, path: 'blog/categories', controller: 'blog_categories' do
          collection do
            post :bulk_reorder
          end
        end
      end
      
      # Global media endpoints (not nested under websites)
      resources :media, controller: 'website_media', only: [:show, :update, :destroy] do
        collection do
          get :stats
        end
      end
      
      # ==================== CHAMPION IMS FEED INTEGRATION ====================
      # Note: catalog browsing was removed - sync writes directly to vehicles table
      # with source='champion_ims', so synced homes appear in regular inventory list.
      namespace :champion_ims, path: 'champion_ims' do
        resources :retailers do
          member do
            post :sync_now
          end
          # Read-only history of sync runs + per-home events
          resources :sync_runs, only: %i[index show]
        end
      end

      # ==================== CHAMPION LEADS API INTEGRATION ====================
      # Polls Champion's Retailer API for leads, supports accept/decline workflow.
      # Config CRUD + accept/decline/refresh actions on individual leads.
      namespace :champion_leads, path: 'champion-leads' do
        resources :configs do
          member do
            post :test_connection
            post :sync_now
          end
        end

        # Accept/decline/refresh actions on individual CRM leads
        scope 'actions/:id', controller: 'actions' do
          post :accept
          post :decline
          post :refresh
        end
      end

      # ==================== VEHICLES/INVENTORY ====================
      resources :vehicles do
        member do
          get :print
          put :asking_price  # One home's price, or its model's price book price
          get :max_advance  # Max Advance (lender cap) worksheet for this unit (invoice + applied items)
          get :service_tickets, path: 'service-tickets'  # Service history for this home (incl. dealer-only)
          post :clone
          post :share
          get :tags
          post :tags, to: 'vehicles#add_tags'
          delete 'tags/:tag_name', to: 'vehicles#remove_tag'
          post :post_to_accounting
        end
        
        collection do
          get :stats
          get :facets     # Distinct makes/years for the filter dropdowns
          get :export     # Add export route
          post :bulk_update
          post :bulk_delete
          post :import
        end
        
        # Vehicle image uploads. DELETE is collection-level (no :id) because images
        # live as URLs in the vehicles.images jsonb array — vehicle_images#destroy
        # removes by params[:url], not an attachment id.
        post   'images', to: 'vehicle_images#create'
        delete 'images', to: 'vehicle_images#destroy'

        # Vehicle documents (3-tier visibility: internal/customer/public)
        resources :documents, controller: 'vehicle_documents'

        # Internal-only manufacturer-invoice capture (Max Advance Phase 1).
        # Singular: one invoice per vehicle; create/update both upsert.
        # scan (Phase 5): vision-extract a DRAFT from a manufacturer invoice — never persists.
        resource :invoice, controller: 'vehicle_invoices', only: [:show, :create, :update] do
          post :scan
        end

        # Vehicle packages (Package Builder)
        resources :packages, controller: 'inventory_packages' do
          collection do
            post :reorder
            post :apply_template
          end
        end
      end
      
      # ==================== PACKAGE TEMPLATES ====================
      resources :package_templates do
        collection do
          post :reorder
        end
      end
      
      # ==================== LISTINGS ====================
      resources :listings do
        member do
          post :publish
          post :unpublish
        end
        
        collection do
          get :stats
        end
      end
      
      # ==================== PAYMENT METHODS ====================
      resources :payment_methods, path: 'payment-methods' do
        member do
          patch :set_default
          post :verify
        end
        
        collection do
          get :stats
        end
      end
      
      # Alias for underscore version (some frontend components use payment_methods)
      get 'payment_methods', to: 'payment_methods#index', as: 'payment_methods_underscore_list'
      get 'payment_methods/:id', to: 'payment_methods#show', as: 'payment_methods_underscore_show'
      post 'payment_methods', to: 'payment_methods#create', as: 'payment_methods_underscore_create'
      patch 'payment_methods/:id', to: 'payment_methods#update', as: 'payment_methods_underscore_update'
      delete 'payment_methods/:id', to: 'payment_methods#destroy', as: 'payment_methods_underscore_destroy'
      patch 'payment_methods/:id/set_default', to: 'payment_methods#set_default', as: 'payment_methods_underscore_set_default'
      post 'payment_methods/:id/verify', to: 'payment_methods#verify', as: 'payment_methods_underscore_verify'
      get 'payment_methods/stats', to: 'payment_methods#stats', as: 'payment_methods_underscore_stats'
      
      # ==================== PAYMENTS ====================
      resources :payments do
        member do
          post :cancel
          post :refund
          post :void
        end
        
        collection do
          get :stats
          get :export
        end
      end
      
      # ==================== INVOICES ====================
      resources :invoices do
        member do
          post :send_invoice
          post :send_sms
          post :mark_paid
          post :cancel
          post :finalize
          get :pdf
          get :draw_schedule_pdf
          post :mark_inventory_used, path: 'mark-inventory-used'  # Manual inventory override
        end
        
        collection do
          get :stats
          post :convert_from_quote, path: 'convert-from-quote'  # Quote → Invoice conversion
          post :tax_preview  # A stand-alone home sale's tax by the state's rules (E119)
        end
      end

      resources :draw_schedule_templates do
        member do
          post :set_default
          get :preview
        end
      end

      resources :invoice_terms_templates do
        member do
          post :set_default
        end
      end

      resources :invoice_notes_templates do
        member do
          post :set_default
        end
      end
      
      # ==================== LOANS ====================
      resources :loans do
        member do
          post :activate
          post :mark_defaulted, path: 'mark-defaulted'
          post :record_payment, path: 'record-payment'
          post :record_manual_payment, path: 'record-manual-payment'
          get :documents
          post :documents, action: :upload_documents
          delete 'documents/:document_id', action: :destroy_document
          get :amortization_data, path: 'amortization-data'
        end
        
        collection do
          get :stats
          post :calculate_schedule, path: 'calculate-schedule'
          get :search_borrowers, path: 'search-borrowers'
        end
      end
      
      # ==================== BROCHURES ====================
      resources :brochures do
        member do
          post :share
          get :engagement
        end
        
        collection do
          get :stats
          get :templates
          post :bulk_share
        end
      end
      
      # ==================== BROCHURE TEMPLATES ====================
      resources :brochure_templates, path: 'brochure-templates', only: [:index, :show, :create, :update, :destroy]
      
      # ==================== COMPANY DOMAINS (CUSTOM DOMAINS) ====================
      resources :company_domains, path: 'company-domains' do
        collection do
          get :hostname_advice, path: 'hostname-advice'
        end
        member do
          post :verify
          post :check_dns, path: 'check-dns'
          post :activate
          post :deactivate
          # SES sending identity
          post :enable_email, path: 'enable-email'
          post :check_email, path: 'check-email'
          post :disable_email, path: 'disable-email'
          get  :domain_connect, path: 'domain-connect'
        end
      end
      
      # ==================== RBAC ROLES ====================
      resources :roles do
        member do
          get :permissions
          put :permissions, action: :set_permissions
          post :clone
          post :toggle_visibility
        end
        
        collection do
          get :system, action: :system_roles, as: :system
        end
      end
      
      # ==================== RBAC RESOURCES ====================
      resources :resources, only: [:index, :show, :create, :update, :destroy]
      
      # ==================== RBAC ACTIONS ====================
      resources :actions, only: [:index, :show, :create, :update, :destroy]
      
      # ==================== RBAC SCOPES ====================
      resources :scopes, only: [:index, :show, :create, :update, :destroy]
      
      # ==================== RBAC PERMISSIONS ====================
      scope path: 'permissions', controller: 'permissions' do
        get 'check', action: :check
        get 'user/:user_id', action: :user_permissions
        post 'bulk_check', action: :bulk_check
      end
      
      # ==================== COMPANIES ====================
      resources :companies, only: [] do
        collection do
          get :accessible
        end
      end
      
      # ==================== LOCATIONS ====================
      resources :locations do
        collection do
          get :accessible
        end
        
        member do
          post :restore
          get :users
          get :available_users, path: 'available-users'
          post :assign_user, path: 'assign-user'
          delete 'remove_user/:user_id', action: :remove_user, as: :remove_user
          get :metrics
          get :stats
          get :activities
          patch :save_communication_settings
          delete :clear_communication_settings
        end
        
        collection do
          get :stats
          post :bulk_activate
          post :bulk_deactivate
          post :bulk_delete
        end
        
        # ==================== BANK ACCOUNTS (Nested under Locations) ====================
        resources :bank_accounts, path: 'bank-accounts', only: [:index, :create, :update, :destroy] do
          member do
            post :sync_to_zego, path: 'sync-to-zego'
            patch :update_display, path: 'update-display'
          end
        end
        
        # ==================== LOCATION MANUFACTURERS (Warranty System) ====================
        resources :manufacturers, only: [:index, :create, :update, :destroy], controller: 'locations/manufacturers'
      end
      
      # ==================== LAND MANAGEMENT ====================
      # Land + home packages (a lot and a home sold together)
    resources :land_home_packages, path: 'land-home-packages', only: [:index, :create, :update, :destroy] do
      collection { get :suggested_price }
    end

    resources :land_parcels, path: 'land-parcels' do
        collection do
          get :stats
          get :export
          post :bulk_delete
        end
      end
      
      # ==================== USERS (COMPANY USERS) ====================
      resources :users, only: %i[index show create update destroy] do
        member do
          post :restore
          post :reset_mfa
          get :mfa_status
          get :locations, action: :user_locations
          post :assign_location, path: 'assign-location'
          delete 'remove_location/:location_id', action: :remove_location, as: :remove_location
        end

        collection do
          get :assignable  # Get users filtered by context (service, sales, finance, etc.)
          post :bulk_activate
          post :bulk_deactivate
          get 'me/signature', action: :my_signature
          put 'me/signature', action: :update_my_signature
        end
      end
      
      # ==================== ACTIVITIES ====================
      
      # ==================== MFA (Multi-Factor Authentication) ====================
      scope path: 'mfa', controller: 'mfa' do
        # Shared MFA routes
        get 'status', action: :status
        post 'disable', action: :disable
        
        # TOTP routes (keep existing)
        post 'enroll', action: :enroll
        post 'verify', action: :verify
        post 'backup_codes/regenerate', action: :regenerate_backup_codes
        
        # SMS routes (new - parallel to TOTP)
        post 'sms/enroll', action: :sms_enroll
        post 'sms/verify', action: :sms_verify
        post 'sms/resend', action: :sms_resend
        post 'sms/disable', action: :sms_disable
      end
      get 'activities/recent', to: 'activities#recent'
      
      # ==================== QUOTES ====================
      resources :quotes do
        member do
          post :send, to: 'quotes#send_quote'
          post :accept
          post :reject
          get :pdf
          get :tags
          post :tags, to: 'quotes#add_tags'
          delete 'tags/:tag_name', to: 'quotes#remove_tag'
          post :mark_parts_used, path: 'mark-parts-used'
        end
        
        collection do
          get :stats
          get :export
          get :search_parts, path: 'search-parts'
          post :tax_preview
        end
        
        # Quote Inventory Usages (Parts tracking)
        resources :quote_inventory_usages, only: [:index, :create, :destroy], path: 'inventory-usages' do
          member do
            post :mark_used, path: 'mark-used'
          end
        end
      end
      
      # Account activity reminders (for marking as sent)
      post 'account_activities/:id/mark_reminder_sent', to: 'account_activities#mark_reminder_sent'
      
      # Contact activity reminders (for marking as sent)
      post 'contact_activities/:id/mark_reminder_sent', to: 'contact_activities#mark_reminder_sent'
      
      # ==================== COMMISSIONS ====================
      resources :commissions do
        member do
          post :approve
          post :reject
          post :mark_paid, path: 'mark-paid'
          get :audit_trail, path: 'audit-trail'
        end
        
        collection do
          get :stats
          post :calculate
        end
      end
      
      # ==================== COMMISSION PLANS ====================
      resources :commission_plans, path: 'commission-plans' do
        member do
          post :activate
          post :deactivate
          get :components
          get :available_components, path: 'available-components'
          post :add_component, path: 'add-component'
          delete 'remove-component/:component_id', to: 'commission_plans#remove_component'
          patch :reorder_components, path: 'reorder-components'
          get :guide
          get :test_options, path: 'test-options'
          post :test_deal, path: 'test-deal'
          get :usage
          post :new_version, path: 'new-version'
        end
        
        collection do
          get :stats
          get :settings
          put :settings, action: :update_settings
        end
      end
      
      # ==================== COMMISSION COMPONENTS ====================
      resources :commission_components, path: 'commission-components' do
        member do
          post :toggle
          post :calculate  # Test calculation with sample deal
        end
        
        collection do
          get :options  # Get dropdown options for form
        end
      end
      
      # ==================== COMMISSION PAYMENTS ====================
      resources :commission_payments, path: 'commission-payments' do
        member do
          post :approve
          post :mark_paid, path: 'mark-paid'
          post :reverse
          post :undo_reversal, path: 'undo-reversal'
          get :statement
        end
        
        collection do
          get :my_commissions, path: 'my-commissions'
          get :stats
          get :dashboard
          get :reports_data, path: 'reports-data'
          post :export
          post :bulk_approve, path: 'bulk-approve'
          post :bulk_mark_paid, path: 'bulk-mark-paid'
          post :bulk_mark_paid_detailed, path: 'bulk-mark-paid-detailed'
          post :generate_for_deal, path: 'generate-for-deal'
          get 'preview-for-deal/:deal_id', action: :preview_for_deal, as: :preview_for_deal
        end
      end
      
      # ==================== COMMISSION RULES ====================
      resources :commission_rules, path: 'commission-rules' do
        member do
          post :calculate
        end
      end

      # ==================== BUDGETS ====================
      resources :budgets do
        member do
          post :lock
          post :unlock
          post :activate
          post :deactivate
          post :archive
          get  :variance_report, path: 'variance-report'
          get  :pl_overview,     path: 'pl-overview'
        end
        collection do
          post :copy_from_prior_year, path: 'copy-from-prior-year'
          post :wizard
          post :ai_suggest, path: 'ai-suggest'
          post :rebuild_consolidated, path: 'rebuild-consolidated'
          get  :data_coverage, path: 'data-coverage'
          get  :stats
        end
      end
      
      # ==================== PORTAL USERS ====================
      resources :portal_users, path: 'portal_users' do
        member do
          post :generate_proxy_token
        end
        collection do
          get :stats
          post :password_reset
          post :invite
        end
      end
      
      # ==================== PARTS & INVENTORY MODULE ====================
      # Manufacturers
      resources :manufacturers do
        member do
          get :parts
        end
        collection do
          get :stats
          get :autocomplete
        end
      end
      
      # Part Categories
      resources :part_categories, path: 'part-categories' do
        collection do
          get :tree
        end
      end
      
      # Parts
      resources :parts do
        member do
          get :stock_by_location, path: 'stock-by-location'
          get :transaction_history, path: 'transaction-history'
          post :upload_image, path: 'upload-image'
          delete 'delete-image/:image_index', action: :delete_image, as: :delete_image
        end
        collection do
          get :stats
          get :export  # Export parts to CSV
          get :autocomplete  # Autocomplete suggestions
          get :find_by_identifier  # Get full part details by SKU/Barcode
          get :manufacturer_names  # List all manufacturer names with counts
          post :rename_manufacturer  # Rename manufacturer across all parts
          delete :delete_manufacturer  # Delete if unused
          post :rename_part_name  # Rename part name across all parts
          delete :delete_part_name  # Delete if unused
        end
      end
      
      # Company-level dealer-installed item defaults (Max Advance two-tier system, tier 1).
      # Seeded from 21st Mortgage; copied to each new lender as its starting schedule.
      resources :company_allowance_defaults,
                only: [:index, :show, :create, :update, :destroy] do
        collection do
          post :seed          # idempotent (re)seed of 21st defaults
          post :sync_lenders  # push defaults to lenders missing them (gap-fill only)
        end
      end

      # Lenders (lightweight managed list for the deal quick-add dropdown + Finance settings)
      resources :lenders do
        # Max Advance Phase 2 — per-lender calculation schedule (Finance settings).
        resources :allowance_items, controller: 'lender_allowance_items',
                  only: [:index, :show, :create, :update, :destroy]
        resources :deletion_items, controller: 'lender_deletion_items',
                  only: [:index, :show, :create, :update, :destroy]
        # Singular: one markup/VEP config per lender; create/update both upsert.
        resource :markup_config, controller: 'lender_markup_configs',
                 only: [:show, :create, :update]
      end

      # Suppliers
      resources :suppliers do
        member do
          get :parts
        end
        collection do
          get :stats
        end
      end
      
      # Purchase Orders
      resources :purchase_orders, path: 'purchase-orders' do
        member do
          post :send_to_supplier, path: 'send'
          post :cancel
          get :receiving_history, path: 'receiving-history'
          post :post_to_accounting
          # A factory PO (backlog E51): the home arrived.
          post :receive_home, path: 'receive-home'
          # Homes already in inventory the PO can be received into.
          get :receive_candidates, path: 'receive-candidates'
          post :email
        end
        collection do
          get :stats
        end
        # Changes to a factory order already sent (backlog E52).
        resources :change_orders, path: 'change-orders', controller: 'purchase_order_change_orders', only: %i[index create update] do
          collection do
            post :keep # the factory's order stays as sent although the sheet differs
          end
          member do
            post :email
            post :approve
            post :void
            get :pdf
          end
        end
      end
      
      # Bins
      resources :bins do
        collection do
          get :stats
          post :transfer
        end
      end
      
      # Inventory Transactions
      resources :inventory_transactions, path: 'inventory-transactions', only: [:index, :show] do
        collection do
          post :receive
          post :transfer
          post :adjust
          post :consume
          post :return, action: :return_inventory
        end
      end
      
      # Stock Balances
      resources :stock_balances, path: 'stock-balances', only: [:index] do
        collection do
          get :summary
          get 'by_part/:part_id', action: :by_part, as: :by_part
          get 'by_location/:location_id', action: :by_location, as: :by_location
        end
        member do
          post :reserve
          post :release
        end
      end
      
      # Reorder Rules
      resources :reorder_rules, path: 'reorder-rules' do
        collection do
          get :needs_reorder, path: 'needs-reorder'
        end
      end
      
      # ==================== CONTACTS ====================
      resources :contacts do
        # Team files (RecordFiles concern). Not the buyer-portal documents.
        member do
          get    'files',                  action: :files
          post   'files',                  action: :upload_file
          delete 'files/:file_id',         action: :destroy_file
          get    'files/:file_id/download', action: :download_file
        end
        member do
          # Find & merge duplicates. :id is always the SURVIVOR; the record being
          # merged away is named as duplicate_id in the body, so a mis-sent
          # request cannot retire the record the user is looking at.
          get  :duplicates
          post :merge_preview
          post :merge
          get :tags, to: 'contacts#tags'  # Get tags for contact
          post :tags, to: 'contacts#add_tags'
          delete 'tags/:tag_name', to: 'contacts#remove_tag'
          patch :opt_in_email, to: 'contacts#opt_in_email'
          patch :opt_out_email, to: 'contacts#opt_out_email'
          patch :opt_in_sms, to: 'contacts#opt_in_sms'
          patch :opt_out_sms, to: 'contacts#opt_out_sms'
          get :deals
          get :quotes
          get :portal_status
          get :documents
          post :documents, action: :upload_documents
        end
        
        collection do
          get :stats
          post :bulk_create
          post :check_duplicate
          post :check_duplicates
          post :quick_create
          # Bulk add tags across the whole filtered set (select-all-matching),
          # not just the visible page. Accepts contact_ids OR filter.
          post :bulk_add_tags
        end

        # Contact Communications
        resources :communications, controller: 'contact_communications', only: [:index] do
          collection do
            post :email
            post :sms
            post :log
          end
        end
        
        # Contact Activities
        resources :activities, controller: 'contact_activities' do
          member do
            post :complete
            post :cancel
          end
          collection do
            get :reminders
          end
        end
        
      end
      
      # ==================== REPORTS ====================
      resources :reports do
        collection do
          post :run
          get :modules
          get :fields
        end
        member do
          post :share
          delete :unshare
          get :export
        end
      end

      # ==================== ACCOUNTS ====================
      # Followers on a lead, account, contact or deal (backlog E86)
      get 'followers', to: 'followers#show'
      put 'followers', to: 'followers#update'

      # Who on the account is a Buyer / Co-Buyer / Co-Signer / Guarantor on an
      # open deal (badges on the account's contacts).
      get 'accounts/:account_id/deal_people', to: 'account_deal_people#index'

      resources :accounts do
        # Team files (RecordFiles concern). Not the buyer-portal documents.
        member do
          get    'files',                  action: :files
          post   'files',                  action: :upload_file
          delete 'files/:file_id',         action: :destroy_file
          get    'files/:file_id/download', action: :download_file
        end
        member do
          # Find & merge duplicates. :id is always the SURVIVOR; the record being
          # merged away is named as duplicate_id in the body, so a mis-sent
          # request cannot retire the record the user is looking at.
          get  :duplicates
          post :merge_preview
          post :merge
          post :convert_to_customer
          get :tags, to: 'accounts#tags'  # Get tags for account
          post :tags, to: 'accounts#add_tags'
          delete 'tags/:tag_name', to: 'accounts#remove_tag'
          get :deals
          get :contacts  # Account contacts list
          get 'communications/rollup', to: 'accounts#communications_rollup'  # Communication rollup across all contacts
        end
        
        collection do
          get :stats
          get :industries
          get :export
          post :convert_lead
          post :bulk_update
          # Soft duplicate lookup for the New Account form (name/email/phone match).
          post :check_duplicates
        end
        
        # Nested resources for accounts
        resources :contacts, only: [:index], controller: 'contacts'
        resources :activities, controller: 'account_activities' do
          member do
            post :complete
            post :cancel
          end
          collection do
            get :reminders
          end
        end
        resources :messages, controller: 'account_messages', only: [:index, :create]
        
        # Account Communications
        resources :communications, controller: 'account_communications', only: [:index] do
          collection do
            post :email
            post :sms
            post :log
          end
        end
        
        member do
          get :insights
          get :score
        end
      end
      
      # ==================== OAUTH EMAIL CONNECTIONS ====================
      scope path: 'oauth-email', controller: 'oauth_email' do
        get  'authorize',   action: :authorize
        get  'callback',    action: :callback
        delete 'disconnect', action: :disconnect
      end

      # ==================== QUICKBOOKS INTEGRATION ====================
      namespace :integrations do
        scope path: 'quickbooks' do
          get 'authorize', to: 'quickbooks_oauth#authorize'
          get 'callback', to: 'quickbooks_oauth#callback'
          get 'status', to: 'quickbooks_oauth#status'
          delete 'disconnect', to: 'quickbooks_oauth#disconnect'
          post 'refresh_token', to: 'quickbooks_oauth#refresh_token'
          
          # Sync Routes - Use settings controller for these
          post 'sync/full', to: 'quickbooks_settings#sync_all_entities'
          post 'sync/incremental', to: 'quickbooks_sync#incremental'
          post 'sync/entity', to: 'quickbooks_settings#sync_entity'
          get 'sync/status', to: 'quickbooks_sync#status'
          get 'sync/logs', to: 'quickbooks_sync#logs'
          get 'sync/mappings', to: 'quickbooks_sync#mappings'
          delete 'sync/mappings/:id', to: 'quickbooks_sync#delete_mapping'
          post 'sync/mappings/:id/retry', to: 'quickbooks_sync#retry_mapping'
          
          get 'settings', to: 'quickbooks_settings#show'
          put 'settings', to: 'quickbooks_settings#update'
          delete 'settings', to: 'quickbooks_settings#destroy'
          get 'settings/accounts', to: 'quickbooks_settings#accounts'
          post 'settings/test', to: 'quickbooks_settings#test_connection'
          get 'settings/entity/:entity_type', to: 'quickbooks_settings#entity_settings'
          get 'sync_overview', to: 'quickbooks_settings#sync_overview'
          post 'sync_off', to: 'quickbooks_settings#sync_off'
          put 'settings/entity/:entity_type', to: 'quickbooks_settings#update_entity_settings'
          get 'settings/mappings', to: 'quickbooks_settings#field_mappings'
          post 'settings/mappings', to: 'quickbooks_settings#create_field_mapping'
          post 'settings/mappings/defaults', to: 'quickbooks_settings#create_default_mappings'
          put 'settings/mappings/:id', to: 'quickbooks_settings#update_field_mapping'
          delete 'settings/mappings/:id', to: 'quickbooks_settings#delete_field_mapping'
          get 'settings/sync_logs', to: 'quickbooks_settings#sync_logs'
          get 'settings/sync_logs/:id', to: 'quickbooks_settings#sync_log_details'
          
          # Chart of Accounts & Account Mapping
          get 'settings/chart_of_accounts', to: 'quickbooks_settings#chart_of_accounts'
          get 'settings/account_mappings', to: 'quickbooks_settings#account_mappings'
          put 'settings/account_mappings', to: 'quickbooks_settings#update_account_mappings'
          
          # Custom Fields & Custom Field Mapping
          get 'settings/custom_fields', to: 'quickbooks_settings#custom_fields'
          get 'settings/custom_field_mappings', to: 'quickbooks_settings#custom_field_mappings'
          put 'settings/custom_field_mappings', to: 'quickbooks_settings#update_custom_field_mappings'
          
          # QuickBooks Field Schemas (for dropdowns)
          get 'settings/quickbooks_fields', to: 'quickbooks_settings#quickbooks_fields'
          
          # Phase 4 Sync Endpoints - Manual Sync Operations
          post 'sync/entity', to: 'quickbooks_settings#sync_entity'
          post 'sync/all', to: 'quickbooks_settings#sync_all_entities'
        end

        # ==================== FACEBOOK INTEGRATION (OAuth) ====================
        scope path: 'facebook' do
          get    'authorize',    to: 'facebook#authorize'
          get    'callback',     to: 'facebook#callback'
          post   'connect_page', to: 'facebook#connect_page'
          get    'status',       to: 'facebook#status'
          get    'ad_accounts',  to: 'facebook#ad_accounts'
          post   'link_ad_account', to: 'facebook#link_ad_account'
          delete 'disconnect',   to: 'facebook#disconnect'
        end
      end

      # ==================== FACEBOOK INTEGRATIONS (CRUD) ====================
      resources :facebook_integrations, path: 'facebook-integrations' do
        member do
          post :refresh_token
          get  :lead_log
          post :import_leads
          get  :import_status
        end
      end

      # ==================== SOCIAL ACCOUNTS ====================
      resources :social_accounts, path: 'social-accounts' do
        member do
          post :refresh_token
          post :disconnect
        end
        collection do
          get :stats
        end
      end

      # ==================== SOCIAL POSTS ====================
      # The blog version of a social post.
      get  'social-blog/settings', to: 'social_blog#settings'
      put  'social-blog/settings', to: 'social_blog#update_settings'
      post 'social-blog/generate', to: 'social_blog#generate'
      post 'social-blog/address', to: 'social_blog#address'
      get  'social-posts/:social_post_id/blog', to: 'social_blog#show'
      put  'social-posts/:social_post_id/blog', to: 'social_blog#upsert'
      post 'social-posts/:social_post_id/blog/publish', to: 'social_blog#publish'

      resources :social_posts, path: 'social-posts' do
        member do
          post :approve
          post :publish
          post :schedule
          post :duplicate
          # Email approval links. GET renders a confirmation page and changes
          # nothing; POST is what actually acts. Email security scanners fetch
          # every link in a message, so a GET that mutates gets triggered by a
          # robot before the recipient ever sees the mail.
          get   :skip
          post  :skip
          get   :email_approve
          post  :email_approve
          get   :email_approve_without_blog
          post  :email_approve_without_blog
          get   :email_decline
          post  :email_decline
        end
        collection do
          post :generate
          get  :intent_options
          get  :stats
          get  :seasonal_suggestions
        end
      end

      # ==================== SOCIAL POST SCHEDULES ====================
      resources :social_post_schedules, path: 'social-post-schedules' do
        member do
          post :activate
          post :pause
          post :test_approval_email
        end
        collection do
          get :preview
        end
      end

      # ==================== META CATALOG FEED (public) ====================
      get   'meta/catalog/:company_id/feed', to: 'meta_catalog#feed'
      get   'meta/catalog/info',             to: 'meta_catalog#info'
      post  'meta/catalog/regenerate_token', to: 'meta_catalog#regenerate_token'
      patch 'meta/catalog/settings',         to: 'meta_catalog#update_settings'

      # ==================== SOCIAL ATTRIBUTION DASHBOARD ====================
      get 'social/attribution',      to: 'social_attribution#index'
      get 'social/rep_leaderboard',  to: 'social_attribution#rep_leaderboard'
      get 'social/advisor',          to: 'social_attribution#advisor'

      # ==================== AD CAMPAIGNS ====================
      resources :ad_campaigns, path: 'ad-campaigns' do
        member do
          post :pause
          post :resume
          get  'ad-sets', action: :ad_sets
        end
        collection do
          post :launch
          post :sync
          get  :roi_summary
          get  'ad-options',     action: :ad_options
          get  'lead-forms',     action: :lead_forms
          get  'catalog-status', action: :catalog_status
        end
      end

      # ==================== SOCIAL MEDIA UPLOADS ====================
      post 'social-media/upload', to: 'social_media_uploads#create'

      # ==================== BRAND HEALTH ====================
      get 'brand-health', to: 'brand_health#show'
      # A page post id is "{page_id}_{post_id}", so the param has to allow the
      # underscore and must not be split on a dot.
      post   'brand-health/posts/:post_id/like', to: 'brand_health#like',
             constraints: { post_id: %r{[0-9_]+} }
      delete 'brand-health/posts/:post_id/like', to: 'brand_health#unlike',
             constraints: { post_id: %r{[0-9_]+} }

      # ==================== SOCIAL COMMENTS ====================
      resources :social_comments, path: 'social-comments' do
        member do
          post :reply
          post :hide
          post :unhide
        end
        collection do
          post :mark_all_read
          post :sync
        end
      end

      # ==================== SOCIAL MEDIA SETTINGS ====================
      scope path: 'social-media-settings', controller: 'social_media_settings' do
        get    '', action: :show
        patch  '', action: :update
        put    '', action: :update
      end

      namespace :platform do
        resources :quickbooks_settings, only: [] do
          collection do
            get '', action: :show
            put '', action: :update
            get :stats
            get :companies
            get :logs
            post :sync_all
          end
        end
      end

      # Integration field map — mappable partner-API fields per module (+ custom
      # fields) for the "Export field map" action next to the API keys.
      get 'integration/field_map', to: 'integration_fields#field_map'

      # ==================== PARTNER API KEY MANAGEMENT ====================
      # MCP connector: consent screen and connected AI apps (backlog E53)
      get 'oauth/consent', to: 'oauth_consents#show'
      post 'oauth/consent', to: 'oauth_consents#create'
      get 'connected-apps/activity', to: 'connected_apps#activity'
      put 'connected-apps/settings', to: 'connected_apps#update_settings'
      post 'connected-apps/changes/:change_id/undo', to: 'connected_apps#undo_change'
      post 'connected-apps/:id/undo_recent', to: 'connected_apps#undo_recent'
      resources :connected_apps, only: [:index, :destroy], path: 'connected-apps'

      # The signed-in person's saved list filters (leads, contacts, accounts, deals)
      get 'me/list-filters', to: 'list_filters#show'
      put 'me/list-filters', to: 'list_filters#update'

      # Phone system integration (3CX): status, recent calls, template download
      get 'phone-system', to: 'phone_system#show'
      post 'phone-system/three-cx-template', to: 'phone_system#three_cx_template'
      delete 'phone-system/three-cx', to: 'phone_system#disconnect'

      resources :api_keys, only: [:index, :show, :create, :update, :destroy], path: 'api-keys' do
        collection do
          get :available_resources
          get :partner_info
          post :bulk
        end
        member do
          post :revoke
        end
      end

      # ==================== WEBHOOK MANAGEMENT ====================
      resources :webhook_endpoints, only: [:index, :show, :create, :update, :destroy], path: 'webhook-endpoints' do
        collection do
          get :available_events
        end
        member do
          post :test
        end
        resources :deliveries, only: [:index, :show], controller: 'webhook_deliveries'
      end

      # ==================== CUSTOM FIELDS ====================
      resources :custom_fields, only: [:index, :create, :update, :destroy] do
        member do
          get :migrations
          post :migrations, action: :create_migrations
          post :options, action: :add_option
        end
        collection do
          get :migration_recommendations
        end
      end

      # ==================== CUSTOM FIELD FILE/IMAGE UPLOADS ====================
      resources :custom_field_uploads, only: [:create] do
        collection do
          delete :destroy, action: :destroy
        end
      end

      # ==================== ENTITY BUYERS (Co-Buyers, Guarantors, Cosigners) ====================
      resources :deals, only: [] do
        resources :buyers, controller: 'entity_buyers', only: [:index, :create, :update, :destroy] do
          # Account contacts not yet on the deal, offered as "Add as Co-Buyer?"
          get :suggestions, on: :collection
        end
      end
      resources :quotes, only: [] do
        resources :buyers, controller: 'entity_buyers', only: [:index, :create, :update, :destroy]
      end
      resources :invoices, only: [] do
        resources :buyers, controller: 'entity_buyers', only: [:index, :create, :update, :destroy]
      end

      # ==================== PAGE LAYOUTS ====================
      get 'page_layouts/:module_name', to: 'page_layouts#show'
      patch 'page_layouts/:module_name', to: 'page_layouts#update'
      post 'page_layouts/:module_name/reset', to: 'page_layouts#reset'
      get 'page_layouts/:module_name/field_definitions', to: 'page_layouts#field_definitions'

      # Field option overrides (company-specific dropdown customization)
      get 'page_layouts/:module_name/field_option_overrides', to: 'page_layouts#field_option_overrides'
      put 'page_layouts/:module_name/field_option_overrides/:field_key', to: 'page_layouts#update_field_option_override'
      delete 'page_layouts/:module_name/field_option_overrides/:field_key', to: 'page_layouts#delete_field_option_override'

      # ==================== AGREEMENTS & E-SIGN ====================
      resources :agreement_categories, only: [:index, :create, :update, :destroy]

      # The website's Credit Application tile finds or makes the dealer's form.
      post 'credit_application_forms/website', to: 'credit_application_forms#website'
      get 'credit_applications/start_options', to: 'credit_applications#start_options'
      post 'credit_applications/start', to: 'credit_applications#start'
      post 'credit_applications/new_customer', to: 'credit_applications#new_customer'
      get 'credit_applications/for_lead', to: 'credit_applications#for_lead'
      post 'credit_applications/:id/send_again', to: 'credit_applications#send_again'
      resources :agreement_templates do
        collection do
          get :ai_scan_usage, action: :ai_scan_usage_info
          post :multi_state_create
          patch :multi_state_update
          delete :delete_group
          get :state_groups
        end
        member do
          post :duplicate
          post :preview
          post :vision_scan
          get :cached_scan
          patch :save_scan_mappings
          delete :clear_scan_cache
          post :upload_example_document
          delete :remove_example_document
          post :smart_scan
          get 'custom_fields', to: 'agreement_templates#list_custom_fields'
          post 'custom_fields', to: 'agreement_templates#add_custom_field'
          post 'custom_fields/reorder', to: 'agreement_templates#reorder_custom_fields'
          post 'custom_fields/validate_formula', to: 'agreement_templates#validate_formula'
          patch 'custom_fields/:field_key', to: 'agreement_templates#update_custom_field'
          delete 'custom_fields/:field_key', to: 'agreement_templates#remove_custom_field'
        end
      end

      # Forms picked together for one agreement (Quick Print, or several templates).
      resources :agreement_forms, only: [:index] do
        post :combine, on: :collection
        get :dealer_signers, on: :collection
      end

      resources :agreements do
        collection do
          get :ai_scan_usage, to: 'agreements#ai_scan_usage_info'
        end
        member do
          post :send_agreement
          # Hand this screen to a buyer at the desk; nothing is emailed or texted.
          post :sign_in_person
          post :void
          post :remind
          post :remind_signer
          post :duplicate
          post :save_as_template
          get :audit_log
          get :download
          # A filled copy drawn as real PDF text, for printing on paper.
          get :print_copy
          post :rebuild_from_deal_sheet
          get :share_options
          post :share
          post :locked_copy
          post :renew_sharing
          post :send_password
          get :certificate
          post :prepare_signature
          put :preparer_sign
          post :calculate
          # Rows added or changed on the agreement, offered back to its deal.
          get :deal_changes, to: 'agreement_deal_changes#show'
          post :deal_changes, to: 'agreement_deal_changes#create'
          post :vision_scan
          post :upload_signed_document
          get 'custom_fields', to: 'agreements#list_custom_fields'
          post 'custom_fields', to: 'agreements#add_custom_field'
          post 'custom_fields/validate_formula', to: 'agreements#validate_formula_field'
          patch 'custom_fields/:field_key', to: 'agreements#update_custom_field'
          delete 'custom_fields/:field_key', to: 'agreements#remove_custom_field'
        end

        collection do
          get :stats
          get :entity_context
          post :preview_calculate
        end

        # Nested signers
        post 'signers', to: 'agreements#add_signer'
        patch 'signers/:signer_id', to: 'agreements#update_signer'
        delete 'signers/:signer_id', to: 'agreements#remove_signer'

        # Nested attachments
        post 'attachments', to: 'agreements#add_attachment'
        delete 'attachments/:attachment_id', to: 'agreements#remove_attachment'
      end

      # Agreement Documents (upload, delete, merge & merge preview)
      post 'agreement_documents/upload', to: 'agreement_documents#upload'
      delete 'agreement_documents', to: 'agreement_documents#delete'
      post 'agreement_documents/merge', to: 'agreement_documents#merge'
      post 'agreement_documents/merge_preview', to: 'agreement_documents#merge_preview'

      # Agreement Merge Fields (definitions)
      get 'agreement_merge_fields', to: 'agreement_merge_fields#index'

      # First time on a screen: offer its tour or video (E120 phase 2).
      get 'first_use', to: 'first_use#show'
      post 'first_use/record', to: 'first_use#record'
      get 'first_use/settings', to: 'first_use#settings'
      put 'first_use/settings', to: 'first_use#update_settings'

      # What's new pop-up after sign-in (E120).
      get 'announcements', to: 'announcements#index'
      get 'announcements/next', to: 'announcements#next'
      post 'announcements/:id/record', to: 'announcements#record'
      post 'announcements/:id/progress', to: 'announcements#progress'

      # Help center Videos tab (E88).
      get 'training_videos', to: 'training_videos#index'
      post 'training_videos/:id/progress', to: 'training_videos#progress'
      put 'training_assignments/new_users', to: 'training_assignments#new_users'
      resources :training_assignments, only: %i[index create destroy]

      # Help article screenshots (E89): the nightly run's recipes and pictures.
      get 'help_screenshots/recipes', to: 'help_screenshots#recipes'
      post 'help_screenshots/:key/capture', to: 'help_screenshots#capture', constraints: { key: /[a-z0-9-]+/ }

      # ==================== UNIFIED KNOWLEDGE BASE / SMART HELP ====================
      # Smart search + navigate + articles (read-only for end users).
      # Admin-side CRUD lives under api/admin/knowledge.
      scope :knowledge, controller: :knowledge do
        post   'search',                action: :search
        get    'navigate',              action: :navigate
        get    'for_screen',            action: :for_screen
        get    'learn_map',             action: :learn_map
        get    'articles',              action: :articles
        get    'articles/:slug',        action: :article, constraints: { slug: %r{[^/]+} }
        # IMPORTANT: generate must come before the :slug routes below so it
        # doesn't get caught as a slug.
        post   'articles/generate',     action: :generate_article
        post   'articles',              action: :create_article
        patch  'articles/:slug',        action: :update_article, constraints: { slug: %r{[^/]+} }
        delete 'articles/:slug',        action: :delete_article, constraints: { slug: %r{[^/]+} }
        post   'record_search',         action: :record_search
        get    'categories',            action: :categories
        post   'categories',            action: :manage_category
      end

      # A client's own onboarding list, in Getting started (E97).
      scope :onboarding, controller: :onboarding do
        get  '', action: :index, as: :onboarding
        post 'items/:id/done', action: :done
        post 'items/:id/reopen', action: :reopen
        post 'items/:id/note', action: :note
        post 'items/:id/files', action: :upload
        get  'items/:id/files/:file_id', action: :download
      end

      # In-app guidance: usage events and summary (backlog E75).
      scope :guide, controller: :guide do
        post 'events',    action: :events
        get  'usage',     action: :usage
        get  'assistant', action: :assistant_status
        post 'assistant', action: :assistant
        get   'checklist', action: :checklist
        patch 'checklist', action: :update_checklist
        get   'tips',         action: :tips
        post  'tips/dismiss', action: :dismiss_tip
        get   'team',         action: :team
      end

      # Interactive guided tours (list/start/complete/step tracking).
      resources :tours, only: %i[index show create update destroy] do
        collection do
          get   :pause_state
          patch :pause_state, action: :set_pause_state
          get   :for_check
        end
        member do
          post :start
          post :complete
          post :step_complete
          post :dismiss
          post :check_results
          post :approve
          post :unapprove
        end
      end

      # ==================== EMAIL CAMPAIGNS ====================
      resources :campaigns do
        collection do
          post :ai_generate
          post 'ai_generate/:generation_id/accept', action: :ai_accept, as: :ai_accept
          post 'ai_generate/:generation_id/refine', action: :ai_refine, as: :ai_refine
          get  'ai_generate/:generation_id/preview_render', action: :ai_preview_render, as: :ai_preview_render
          get :sms_status
          get :templates, to: 'campaign_templates#index'
          get :merge_fields
          get :audience_field_schema
        end
        member do
          post :duplicate
          post :start
          post :pause
          # How much of the audience holds consent, asked before start so the
          # skip is on screen rather than discovered in the send numbers.
          get  :consent_coverage
          # Whether there is anyone to send as. Owner mode resolves per
          # recipient, so this cannot be answered by looking at the campaign.
          get  :sender_coverage
          # The dealer asserting that this audience opted in with them. Writes
          # consent, so it sits behind campaigns:update, not :read.
          post :confirm_audience_consent
          post :refine_with_ai
          post :resume
          post :reopen
          post :archive
          post :test_send
          get :preview
          get :stats
          get :analytics_timeseries
          get :engagement
          get 'engagement/by_step', action: :engagement_by_step
          get 'engagement/by_link', action: :engagement_by_link
          get 'audience/members', action: :audience_members
          post 'audience/exclude_members', action: :exclude_audience_members
        end
        resource :audience, controller: 'campaign_audiences', only: [:create, :update] do
          post :preview
          post :recompute
          post :acknowledge_sms_compliance
        end
        resources :enrollments, controller: 'campaign_enrollments', only: [:index, :show] do
          member { post :unenroll }
        end
        resources :events, controller: 'campaign_events', only: [:index]
        resources :sends, controller: 'campaign_sends', only: [:index, :show]
        resources :steps, controller: 'campaign_steps', only: [:create, :update, :destroy] do
          member do
            post :upload_attachment
            delete :remove_attachment
            patch :update_attachment_mode
          end
        end
        resources :campaign_uploads, only: [:create], path: 'uploads' do
          collection do
            delete :destroy
          end
        end
      end

      resources :campaign_templates, only: [:index, :show] do
        member { post :instantiate }
      end

      resources :campaign_suppressions, only: [:index, :create, :destroy]

      resources :audiences do
        member do
          post :preview
          post :refresh
          post :archive
          post :unarchive
          get :members
          get :export, defaults: { format: 'csv' }
          post :add_members
          post :remove_members
        end
        collection do
          post :preview_dry_run
          post :ai_generate
          post :ai_refine
          post :ai_accept
        end
      end

      resources :email_senders, only: [:index] do
        collection { put :signature }
      end

      resources :location_email_connections, path: 'location-email-connections' do
        member do
          post :test
          post :set_default
          post :send_verification
        end
      end

      resource :company_email_connection, path: 'company-email-connection', only: [:show, :create, :update, :destroy] do
        member do
          post :test
          post :send_verification
        end
      end

      # ==================== ACCOUNTING MODULE ====================
      resources :chart_of_accounts do
        collection do
          post :import
        end
      end

      resources :journal_entries do
        member do
          post :void
          post :upload_attachment
          delete :delete_attachment
        end
      end

      resource :accounting_settings, only: [:show, :update] do
        get :tax_rates_for_state
        get :counties # every county in a state, for county tax (E119)
        get :line_names # the dealer's add-ons, fees and options, for No tax (E119)
        get :no_tax_reapply, action: :no_tax_reapply_preview # what re-applying a state's Items not taxed list would change
        post :no_tax_reapply # re-apply it to open deals
      end

      resources :deal_approvals, only: [:show, :update] do
        collection do
          get :pending
          get :stats
          post :bulk_approve_commissions
        end
        member do
          post :approve
          post :approve_commission
        end
      end

      resources :fiscal_periods, only: [:index] do
        collection do
          post :generate
        end
        member do
          post :close
          post :reopen
        end
      end

      resources :account_links do
        collection do
          post :resolve
        end
      end

      get 'accounting/reports/trial_balance', to: 'accounting_reports#trial_balance'
      get 'accounting/reports/general_ledger', to: 'accounting_reports#general_ledger'
      get 'accounting/reports/profit_and_loss', to: 'accounting_reports#profit_and_loss'
      get 'accounting/reports/balance_sheet', to: 'accounting_reports#balance_sheet'
      get 'accounting/reports/ar_aging', to: 'accounting_reports#ar_aging'
      get 'accounting/reports/ap_aging', to: 'accounting_reports#ap_aging'
      get 'accounting/reports/source_entries', to: 'accounting_reports#source_entries'
      get 'accounting/reports/deal_profitability', to: 'accounting_reports#deal_profitability'
      get 'accounting/reports/floor_plan', to: 'accounting_reports#floor_plan'
      get 'accounting/floor_plan_homes/summary', to: 'floor_plan_homes#summary'
      get 'accounting/floor_plan_homes', to: 'floor_plan_homes#index'
      post 'accounting/floor_plan_homes', to: 'floor_plan_homes#create'
      patch 'accounting/floor_plan_homes/:id', to: 'floor_plan_homes#update'
      delete 'accounting/floor_plan_homes/:id', to: 'floor_plan_homes#destroy'
      get 'accounting/reports/departmental_pnl', to: 'accounting_reports#departmental_pnl'
      get 'accounting/reports/project_profitability', to: 'accounting_reports#project_profitability'
      get 'accounting/reports/project_budget', to: 'accounting_reports#project_budget'
      get 'accounting/reports/deal_funding', to: 'accounting_reports#deal_funding'
      get 'accounting/reports/sales_tax_summary', to: 'accounting_reports#sales_tax_summary'
      get 'accounting/reports/cash_flow_statement', to: 'accounting_reports#cash_flow_statement'
      get 'accounting/reports/cash_flow_forecast', to: 'accounting_reports#cash_flow_forecast'
      get 'accounting/dashboard', to: 'accounting_reports#dashboard'
      get 'accounting/locations', to: 'accounting_reports#accounting_locations'
      get 'accounting/register', to: 'account_registers#show'

      # Inventory Stock List & GP Snapshot (read-only)
      get 'inventory/reports/stock_list', to: 'inventory_reports#stock_list'
      # Salesperson GP Pipeline "Cheat Sheet" (read-only)
      get 'inventory/reports/salesperson_gp_pipeline', to: 'inventory_reports#salesperson_gp_pipeline'

      # Copy a contact's or account's address onto its open deals and contacts.
      get  'address_spread/:source_type/:source_id', to: 'address_spreads#show',
                                                     constraints: { source_type: /contact|account/ }
      post 'address_spread/:source_type/:source_id', to: 'address_spreads#create',
                                                     constraints: { source_type: /contact|account/ }

      resources :deals, only: [] do
        collection do
          get :open_balances, to: 'deal_payments#open_balances'
        end
        member do
          post :record_payment, to: 'deal_payments#record_payment'
          post :email_receipt, to: 'deal_payments#email_receipt_action'
          post :create_invoice, to: 'deal_payments#create_invoice'
          get :funding, to: 'deal_payments#funding'
          post :sync_invoice, to: 'deal_payments#sync_invoice'
          post :post_invoice_payments, to: 'deal_payments#post_invoice_payments'
        end
        resource :accounting, controller: 'deal_accounting', only: [:show] do
          post :calculate
          post :post_closing
        end
      end

      resources :recurring_journal_entries do
        member do
          post :generate_now
        end
      end

      # ==================== BANKING & RECONCILIATION ====================
      resources :bank_accounts, only: [:index, :create, :update] do
        collection do
          get :check_enabled
        end
        resources :transactions, controller: 'bank_transactions', only: [:index, :show] do
          member do
            post :categorize
            post :match
            post :exclude
            post :unmatch
            get  :suggestions
            post :apply_payment
            get  :payment_options
          end
          collection do
            post :auto_match
            post :import_csv
            post :bulk_action
          end
        end
      end

      post 'bank_feeds/session', to: 'bank_feeds#session_start'
      post 'bank_feeds/connect', to: 'bank_feeds#connect'

      scope 'bank_accounts/:bank_account_id/feed', controller: 'bank_account_feeds' do
        post :create_session
        post :complete_connection
        post :sync
        post :disconnect
        get  :status
        post :request_balance
        get  :balance
      end

      resources :bank_rules do
        collection do
          post :test
          post :create_from_transaction
        end
      end

      resources :bank_reconciliations do
        member do
          post :toggle_item
          post :clear_all
          post :unclear_all
          post :complete
          post :add_adjustment
          post :undo
        end
      end

      resources :recurring_bills do
        member do
          post :generate_now
        end
      end

      resources :bills do
        collection do
          post :bulk_action
          post :scan_receipt
        end
        member do
          post   :void
          post   :record_payment
          post   :upload_attachment
          delete :delete_attachment
        end
      end

      resources :cash_receipts, only: [:index, :show, :create, :destroy] do
      collection do
      get :open_invoices
      get :customers
      end
      member do
      post :void
      post :apply_to_invoice
      post :unapply
      end
      end

      # Unassigned Location Items
      scope 'accounting/unassigned_items', controller: 'accounting/unassigned_items' do
        get '', action: :index
        get 'count', action: :count
        patch 'assign', action: :assign
      end

    # Year-End Close
      get 'accounting/year_end_close/preview', to: 'accounting_year_end_close#preview'
      post 'accounting/year_end_close/execute', to: 'accounting_year_end_close#execute'

      resources :record_transactions, only: [:create], path: 'record-transactions'

      resources :printed_checks, only: [:index, :create] do
        collection do
          post :print_batch
          post :reprint
          get  :check_settings
        end
        member do
          post :void
        end
      end

      resources :accounting_imports, only: [:index, :show] do
        collection do
          post :preview
          post :run_import
          post :parse_iif
          post :parse_csv
          # Switching from QuickBooks Online (Accounting::QboMigration)
          post :migrations, action: :create_migration
        end
        member do
          get   :migration
          patch :migration, action: :update_migration
          get   :accounts
          patch :accounts, action: :update_accounts
          post  'accounts/suggest', action: :suggest_accounts
          get   :banks
          patch :banks, action: :update_banks
          post  'banks/create', action: :create_banks
          post  :go_live
          get   :uncleared
          put   :uncleared, action: :update_uncleared
          post  'uncleared/bank_balances', action: :bank_balances
          get   'uncleared/bank_differences', action: :bank_differences
          post  'uncleared/from_bank', action: :uncleared_from_bank
          post  'uncleared/refresh', action: :uncleared_refresh
          get   :lists
          put   :lists, action: :update_lists
          get   'lists/search', action: :search_lists
          get   :trial_invoices
          put   :trial_invoices, action: :update_trial_invoices
          get   :prior_bills
          put   :prior_bills, action: :update_prior_bills
          get   :history
          put   :history, action: :update_history
          get   'history/archive/:entity', action: :history_archive
          post  'history/:mode', action: :start_history
          get   :preview, action: :migration_preview
          post  :post, action: :post_migration
          post  :rollback, action: :rollback_migration
        end
      end

      scope :quickbooks, controller: :quickbooks do
        get    :authorize
        get    :callback
        post   :exchange_token
        get    :status
        delete :disconnect
        post   :sync
        get    :qb_accounts
        get    :sync_logs
        patch  :update_settings
      end
    end
  end

  # ==================== EMAIL CAMPAIGN TRACKING (PUBLIC) ====================
  get  '/t/:token',  to: 'campaign_tracking#click', as: :campaign_click
  get  '/u/:token',  to: 'campaign_tracking#unsubscribe_show', as: :campaign_unsubscribe_show
  post '/u/:token',  to: 'campaign_tracking#unsubscribe_confirm', as: :campaign_unsubscribe_confirm
  # Proactive Outreach links (E105).
  get  '/o/v/:token', to: 'outreach_tracking#video', as: :outreach_video
  get  '/o/r/:token', to: 'outreach_tracking#report', as: :outreach_report
  get  '/o/u/:token', to: 'outreach_tracking#unsubscribe_page', as: :outreach_unsubscribe_page
  post '/o/u/:token', to: 'outreach_tracking#unsubscribe', as: :outreach_unsubscribe

  # A rep's contact card, linked from play texts and emails ({{contact_card_link}}).
  get  '/vc/:token', to: 'contact_cards#show', as: :contact_card, constraints: { token: %r{[^/]+} }

  # "Refer a friend" — public, no-auth (the React page lives at /r/:token on the FE).
  get  '/api/referrals/:token', to: 'public/referrals#show',   as: :public_referral_show
  post '/api/referrals/:token', to: 'public/referrals#create', as: :public_referral_create

  # One-time setup endpoint for Render free tier
  namespace :api do
    get 'setup', to: 'setup#create'
    post 'setup', to: 'setup#create'
    get 'setup/sources', to: 'setup#create_sources'
    post 'setup/sources', to: 'setup#create_sources'
  end

  # Phase 5A - Unified Login Authentication
  namespace :api do
    namespace :auth do
      post 'login', to: 'login#create'
      post 'logout', to: 'login#destroy'
      post 'refresh', to: 'login#refresh'
      get 'verify', to: 'login#verify'
      get 'me', to: 'login#me'
      # Re-verify the signed-in user's own password (e.g. Deal Desk "Employee View" reveal).
      post 'verify_password', to: 'login#verify_password'
      # One sign-in for several companies (E68 5a)
      get 'accounts', to: 'login#accounts'
      post 'switch_account', to: 'login#switch_account'

      # Password Reset
      post 'request_password_reset', to: 'password_reset#request_reset'
      post 'verify_reset_token', to: 'password_reset#verify_token'
      post 'reset_password', to: 'password_reset#reset_password'
      
      # Magic Link
      post 'request_magic_link', to: 'magic_link#request_magic_link'
      get 'verify_magic_link', to: 'magic_link#verify_magic_link'
      
      # MFA (Multi-Factor Authentication) - Login Flow
      scope path: 'mfa', controller: 'mfa' do
        post 'request_code'
        post 'verify_code'
        get 'settings'
        patch 'toggle'
      end
      
      # Impersonation (Platform Admin Only)
      post 'impersonate', to: 'impersonation#create'
      post 'stop_impersonation', to: 'impersonation#destroy'
      delete 'impersonation', to: 'impersonation#destroy'
      
      # Phase 6 - Token Management
      resource :tokens, only: [] do
        post :refresh, on: :collection
        post :validate, on: :collection
        delete :logout, on: :collection
      end
    end
    
    # MFA (Multi-Factor Authentication) - Phase 3: User Enrollment
    scope path: 'mfa' do
      # Status
      get 'status', to: 'mfa#status'
      
      # Enrollment
      post 'enroll/start', to: 'mfa#enroll_start'
      post 'enroll/verify', to: 'mfa#enroll_verify'
      
      # Backup Codes
      get 'backup-codes', to: 'mfa#backup_codes_status'
      post 'backup-codes/regenerate', to: 'mfa#regenerate_backup_codes'
      
      # Disable
      post 'disable', to: 'mfa#disable'
      
      # Login Verification (Phase 4)
      post 'verify-login', to: 'mfa#verify_login'
    end
    
    # Phase 6 - Unified Invitation System (User Invitations)
    # NOTE: Public invitation endpoints are declared at the top of the api namespace
    
    # Authenticated invitation endpoints
    resources :invitations, only: [:show, :destroy] do
      member do
        post :resend
      end
    end
    
    # Company-scoped invitations
    scope path: 'companies/:company_id' do
      get 'invitations', to: 'invitations#index'
      post 'invitations', to: 'invitations#create'
    end
  end

  # Mount ActionCable for WebSocket notifications
  mount ActionCable.server => '/cable'

  namespace :api, defaults: { format: :json } do
    # ==================== INVITATIONS (User Invitations) ====================
    # NOTE: Public invitation endpoints are declared at the top of the first api namespace (line ~26)
    
    # ==================== COMPANIES API ====================
    resources :companies, only: [] do
      resources :users, controller: 'companies/users' do
        collection do
          get :available_roles, path: 'available-roles'
          get :pending_invitations, path: 'pending-invitations'
          post :resend_all_invitations, path: 'resend-all-invitations'
          post :bulk_invite, path: 'bulk-invite'
        end
        
        member do
          post :resend_invitation
          post :restore
          get :other_logins, path: 'other-logins'
        end
      end
      
      # Alias invitations to users controller for frontend compatibility
      resources :invitations, controller: 'companies/users', only: [:index, :create] do
        member do
          post :resend, action: :resend_invitation
          delete '', action: :destroy
        end
      end
    end
    
    # ==================== SETTINGS API ====================
    get 'settings/tenant_basic', to: 'settings#tenant_basic'  # Basic tenant info for all authenticated users
    get 'settings/tenant', to: 'settings#tenant'  # Full tenant settings (requires company_settings permission)
    get 'settings/platform', to: 'settings#platform'  # Get platform defaults
    get 'settings/scoped', to: 'settings#show_scoped'  # Fetch a single setting by key + scope_type + scope_id
    get 'settings', to: 'settings#show_scoped'          # GET /api/settings?key=...&scope_type=...&scope_id=...
    patch 'settings', to: 'settings#update'
    put 'settings', to: 'settings#update'  # Support PUT for company settings
    delete 'settings', to: 'settings#destroy'  # Reset to platform defaults
    patch 'settings/branding', to: 'settings#update_branding'
    get 'settings/quotes', to: 'settings#quotes'
    patch 'settings/quotes', to: 'settings#update_quotes'
    get 'settings/pipeline_stages', to: 'settings#pipeline_stages'
    patch 'settings/pipeline_stages', to: 'settings#update_pipeline_stages'
    
    # Custom Fields
    get 'settings/custom_fields', to: 'settings#custom_fields'
    post 'settings/custom_fields', to: 'settings#create_custom_field'
    patch 'settings/custom_fields/:id', to: 'settings#update_custom_field'
    delete 'settings/custom_fields/:id', to: 'settings#destroy_custom_field'
    
    # ==================== UPLOADS API ====================
    get 'uploads/*path', to: 'uploads#show', format: false  # Serve uploaded files
    post 'uploads/logo', to: 'uploads#logo'
    post 'uploads', to: 'uploads#create'
    delete 'uploads', to: 'uploads#destroy'

    # ==================== CRM NAMESPACE ====================
    namespace :crm do
      # ==================== INBOX AND LEAD ASSISTANT (E96) ====================
      resources :conversations, only: %i[index show] do
        collection { get :for_record }
        member do
          post :read
          post :assign
          post :snooze
          post :done
          post :reopen
          post :take_over
          post :hand_back
          # A website chat (E96): its messages, and a rep's reply in it.
          get :chat_messages
          post :chat_reply
          # Quinn AI's email reply waiting for approval.
          post :send_draft
          post :discard_draft
        end
      end
      resource :lead_assistant_settings, only: %i[show update] do
        # Read the dealer's own website for FAQs and About text (E96).
        post :read_site
      end
      resource :sms_registration, only: %i[show update] do
        post :submit
      end
      # Proactive Outreach (E105): DealerTide and Renter Insight only.
      resource :proactive_outreach, only: %i[show update], controller: 'proactive_outreach' do
        post :load_starter
      end
      resources :outreach_content_items, only: %i[create update destroy] do
        collection { post :import_from_campaigns }
      end
      # Everything messaging one lead or contact, with Stop (E105 follow-up).
      get  'automations', to: 'automations#index'
      post 'automations/stop', to: 'automations#stop'
      post 'automations/stop_all', to: 'automations#stop_all'
      resources :outreach_waves, only: %i[index show create update destroy] do
        member do
          post :draft
          post :approve_all
          post :start
          post :pause
          post :resume
          get :results
          get :skipped
          post :add_targets
          delete 'targets/:target_id', action: :remove_target
          patch 'targets/:target_id', action: :review_target
        end
      end
      resources :assistant_questions, only: %i[index] do
        member do
          post :answer
          post :dismiss
        end
      end

      # ==================== SOURCES ====================
      resources :sources, only: %i[index create update destroy] do
        member { get :stats }
        collection { get :stats }
      end

      # ==================== LEAD STATUSES ====================
      # Tenant-configurable lead status list (parallel to sources). Backs the
      # status dropdown on the lead form and the status filter on the lead list.
      resources :lead_statuses, only: %i[index create update destroy] do
        collection { post :reorder }
      end

      # ==================== TAGS ====================
      resources :tags, only: %i[index create update destroy] do
        member do
          get :analytics
        end
        collection do
          post :assign
          get 'entity/:entity_type/:entity_id', to: 'tags#entity_tags'
        end
      end
      delete 'tags/assignments/:id', to: 'tags#remove_assignment'

      # ==================== AI INSIGHTS (Non-Lead-Scoped) ====================
      resources :ai_insights, only: [] do
        member { post :mark_read }
      end

      # ==================== REMINDERS (Non-Lead-Scoped) ====================
      resources :reminders, only: [] do
        member do
          post :complete
          patch :complete
        end
      end

      # ==================== LEAD SCORES ====================
      resources :lead_scores, only: [] do
        collection do
          get ':lead_id', to: 'lead_scores#show'
          post ':lead_id/calculate', to: 'lead_scores#calculate'
        end
      end

      # ==================== COMMUNICATIONS (Non-Lead-Scoped) ====================
      # These routes accept lead_id in the request body
      post 'communications/email', to: 'communications#email'
      post 'communications/sms', to: 'communications#sms'

      # ==================== ACTIVITIES (Collection Endpoints) ====================
      # Collection endpoints for aggregating activities across all entities
      get 'leads/activities', to: 'activities#lead_activities'
      get 'accounts/activities', to: 'activities#account_activities'
      get 'contacts/activities', to: 'activities#contact_activities'
      get 'deals/activities', to: 'activities#deal_activities'

      # ==================== LEADS ====================
      resources :leads, only: %i[index show create update destroy] do
        # Team files (RecordFiles concern). Not the buyer-portal documents.
        member do
          get    'files',                  action: :files
          post   'files',                  action: :upload_file
          delete 'files/:file_id',         action: :destroy_file
          get    'files/:file_id/download', action: :download_file
        end
        member do
          # Find & merge duplicates. :id is always the SURVIVOR; the record being
          # merged away is named as duplicate_id in the body, so a mis-sent
          # request cannot retire the record the user is looking at.
          get  :duplicates
          post :merge_preview
          post :merge
          # Marketing consent entered by staff, for contacts a dealer already
          # holds consent for (an old CRM, a signed form, a conversation).
          # Stored with its own source so it never masquerades as a consent the
          # person gave us on a form.
          patch :marketing_consent, path: 'marketing-consent'
          # Consent to texts about the inquiry, entered by staff (E105).
          patch :text_consent, path: 'text-consent'
        end

        collection do
          # Soft duplicate lookup for the New Lead form (email/phone match).
          post :check_duplicates

          # Bulk reassign — handles the "rep quit, move all of their leads" case in
          # one query. Accepts lead_ids OR filter (status_category/search/owner_id).
          post :bulk_reassign

          # Bulk add tags — "select all matching" tagging across every page, not
          # just the visible selection. Accepts lead_ids OR the same filter.
          post :bulk_add_tags

          # Bulk field update (status/owner) across the whole filtered set, not
          # just the visible page. Accepts lead_ids OR the same filter.
          post :bulk_update

          # Kanban view: leads grouped by status, capped per column.
          get :kanban
        end

        # Member routes (actions on specific lead)
        member do
          # Notes
          post :notes
          
          # Conversion
          post :convert

          # Copy the profile onto a fresh lead at the top of the pipeline.
          post :clone

          # Scoring
          get :score, to: 'lead_scores#show'
          post 'score/calculate', to: 'lead_scores#calculate'

          # Health Score
          get  :health_score,              to: 'lead_scores#health_score'
          post :recalculate_health_score,  to: 'lead_scores#recalculate_health_score'
          get  :score_history,             to: 'lead_scores#score_history'

          # Custom field migration integrity check
          get :conversion_integrity_check
        end

        # Nested resources

        # Activities — aliased to LeadActivitiesController so
        # /api/crm/leads/:lead_id/activities/:id follows the same convention as
        # accounts/contacts (which point at their own *_activities controllers).
        # The previous declaration omitted `controller:` and defaulted to
        # Api::Crm::ActivitiesController, which is aggregation-only and has no
        # RESTful actions — every DELETE/POST/PATCH under this route 404'd with
        # AbstractController::ActionNotFound. Broke Task Center bulk-delete for
        # every lead-activity row (staging 291-row runaway couldn't be cleared).
        resources :activities, controller: 'lead_activities', only: %i[index create update destroy]

        # Communications
        resources :communications, only: %i[index create] do
          collection do
            post :send_email
            post :send_sms
          end
        end
        # Alternative communication routes
        post 'communications/email', to: 'communications#send_email'
        post 'communications/sms', to: 'communications#send_sms'

        # AI Insights
        resources :ai_insights, only: %i[index] do
          collection { post :generate }
        end
        # Alternative hyphenated routes for AI Insights
        get 'ai-insights', to: 'ai_insights#index'
        post 'ai-insights/generate', to: 'ai_insights#generate'

        # Reminders
        resources :reminders, only: %i[index create update destroy] do
          member do
            post :complete
            patch :complete
          end
        end

        # Tasks
        resources :tasks, only: %i[create update destroy], controller: 'lead_tasks'
        
        # Lead Activities (unified activities)
        resources :lead_activities, only: %i[index show create update destroy] do
          member do
            post :complete
            post :cancel
          end
          collection do
            get :reminders
          end
        end

        # Lead reminders endpoint (for activity notifications)
        get 'reminders/upcoming', to: 'lead_activities#reminders'
        post 'lead_activities/:id/mark_reminder_sent', to: 'lead_activities#mark_reminder_sent'

        # Tags (lead-scoped)
        get 'tags', to: 'tags#entity_tags_for_lead'
        post 'tags', to: 'tags#assign_to_lead'
        delete 'tags/:tag_id', to: 'tags#remove_from_lead'
      end

      # ==================== NURTURE ====================
      namespace :nurture do
        resources :sequences, only: %i[index create update destroy] do
          collection { post :bulk }
          resources :steps, only: %i[index create update destroy] do
            member do
              post :upload_attachment
              delete :remove_attachment
              post :send_test
            end
          end
        end

        resources :enrollments, only: %i[index create update destroy] do
          collection { post :bulk }
          member { post :trigger_step }
        end

        resources :templates, only: %i[index create update destroy] do
          collection { post :bulk }
          member { delete 'attachments/:attachment_id', to: 'templates#delete_attachment' }
        end

        # AI Template Generation
        resources :ai_templates, only: [] do
          collection do
            post :generate
            post :save
          end
        end

        # AI Sequence Generation
        resources :ai_sequences, only: [] do
          collection do
            post :generate
            post :save
          end
        end
      end

      # ==================== INTAKE ====================
      namespace :intake do
        resources :forms do
          collection do
            post :bulk
            get :lead_fields
          end
        end

        resources :submissions, only: %i[index create] do
          collection { post :bulk }
        end
      end

      # ==================== DEALS (SALES PIPELINE) ====================
      resources :deals, only: %i[index show create update destroy] do
        # Team files (RecordFiles concern). Not the buyer-portal documents.
        member do
          get    'files',                  action: :files
          post   'files',                  action: :upload_file
          delete 'files/:file_id',         action: :destroy_file
          get    'files/:file_id/download', action: :download_file
        end
        collection do
          get :metrics
          get :forecast
          get :by_stage
          get :owners
          # The walk-in: customer, contact and deal in one save (Tom, 2026-12-14).
          post :quick_start
          get :quick_start_people
          post :quick_start_tax
        end
        
        member do
          post :move_stage
          get :deletion_check
          get :tags
          post :tags, to: 'deals#add_tags'
          delete 'tags/:tag_name', to: 'deals#remove_tag'
          get :commission_breakdown # Commission economics breakdown
          get :max_advance # Max Advance (lender cap) for this deal's vehicle (Phase 4a)
          post :max_advance # Same, but with CURRENT (unsaved) line items in the body for live preview
          get :financials # NEW: Get deal financials (permission-gated)
          patch :financials, to: 'deals#update_financials' # NEW: Update deal financials (permission-gated)
          get :service_tickets # NEW: Get service tickets for this deal
          get :sales_tax # A home sale's tax by the state's rules (E119)
        end
        
        # Commission Payments (nested under deals)
        resources :commission_payments, only: [:index], controller: 'commission_payments', path: 'commissions' do
          collection do
            post :preview
            post :refresh
            get :worksheet
            post :adjustments, action: :create_adjustment
            delete 'adjustments/:adjustment_id', action: :destroy_adjustment
          end
        end
        
        # Deal Activities (unified activities)
        resources :deal_activities, only: %i[index show create update destroy] do
          member do
            post :complete
            post :cancel
          end
          collection do
            get :reminders
          end
        end
        
        # Deal reminders endpoint (for activity notifications)
        post 'deal_activities/:id/mark_reminder_sent', to: 'deal_activities#mark_reminder_sent'
        
        # Nested resources for deals
        resources :products, only: %i[index show create update destroy], controller: 'deal_products' do
          collection do
            post :bulk_create
          end
        end
        
        resources :stage_histories, only: %i[index show create], controller: 'deal_stage_histories'
        
        resources :approvals, only: %i[index show create update destroy] do
          member do
            post :approve
            post :reject
            post :cancel
          end
        end
        
        # Win/Loss Report (singular resource - one per deal)
        resource :win_loss_report, only: %i[show create update destroy], controller: 'win_loss_reports'
      end
      
      # Win/Loss Reports collection routes (not deal-scoped)
      resources :win_loss_reports, only: %i[index] do
        collection do
          get :summary
          get :trends
        end
      end
      
      # ==================== COMMISSIONS ====================
      # Commission Plans
      resources :commission_plans, path: 'commission-plans', only: %i[index show create update destroy] do
        collection do
          get :stats
        end
        
        member do
          post :activate
          post :deactivate
          get :components
          get :available_components, path: 'available-components'
          post :add_component, path: 'add-component'
          delete 'remove-component/:component_id', to: 'commission_plans#remove_component'
          patch :reorder_components, path: 'reorder-components'
        end
      end
      
      # Commission Components
      resources :commission_components, path: 'commission-components', only: %i[index show create update destroy] do
        collection do
          get :stats
        end
        
        member do
          post :activate
          post :deactivate
        end
      end
      
      # Commission Payments (top-level routes)
      resources :commission_payments, path: 'commission-payments', only: %i[index show create update destroy] do
        collection do
          get :stats
          post :bulk_approve
          post :bulk_pay
        end
        
        member do
          post :approve
          post :pay
          post :reverse
        end
      end
      
      # ==================== APPROVALS (Non-Deal-Scoped) ====================
      # Root-level approval routes for listing all approvals
      resources :approvals, only: %i[index show] do
        member do
          post :approve
          post :reject
          post :escalate
        end
      end
      
      # ==================== TERRITORIES ====================
      resources :territories, only: %i[index show create update destroy] do
        member do
          get :stats
          post :assign_user
        end
      end
      
      # ==================== CONTACTS ====================
      resources :contacts, only: %i[index show create update destroy] do
        # Contact Activities (unified activities)
        resources :activities, controller: 'contact_activities', only: %i[index show create update destroy] do
          member do
            post :complete
            post :cancel
          end
          collection do
            get :reminders
          end
        end
        
        # Contact reminders endpoint (for activity notifications)
        post 'activities/:id/mark_reminder_sent', to: 'contact_activities#mark_reminder_sent'
      end
    end

    # ==================== COMPANY SETTINGS ====================
    namespace :company do
      resource :settings, only: %i[show update] do
        post :test_email, on: :collection
        post :send_test_email, on: :collection
        post :test_sms, on: :collection
      end
      
      # Company Manufacturers (Warranty System)
      # Company-owned manufacturer CRUD (distinct from selecting a global one)
      post   'manufacturers/owned',     to: 'manufacturers#create_owned'
      patch  'manufacturers/owned/:id', to: 'manufacturers#update_owned'
      delete 'manufacturers/owned/:id', to: 'manufacturers#destroy_owned'
      post   'manufacturers/import',    to: 'manufacturers#import'
      resources :manufacturers, only: [:index, :create, :update, :destroy]

      # Company Security Settings
      scope path: ':company_id/security' do
        get 'settings', to: 'security_settings#show'
        patch 'settings', to: 'security_settings#update'
        get 'mfa_stats', to: 'security_settings#mfa_stats'
      end
    end

    # ==================== ADMIN NAMESPACE (Platform Admin Only) ====================
    namespace :admin do
      # First-use offers across every dealer (E120 phase 2).
      get 'first_use', to: 'first_use#index'
      put 'first_use', to: 'first_use#update'

      # What's new announcements (E120).
      resources :announcements, only: %i[index create update destroy] do
        member { get :stats }
      end

      # Training videos for the help center (E88).
      resources :training_videos, only: %i[index create update destroy] do
        collection { put :settings }
        member do
          post :upload
          post :reset_share_link
        end
      end

      # Help article screenshots (E89).
      resources :knowledge_screenshots, only: %i[index create update destroy] do
        member { post :text_checked }
      end

      # Who is on a tenant site right now, and who has just left. Cross-tenant
      # on purpose: this is the platform operator's view.
      # Which dealers have the AI connector and how much they use it (E53).
      get 'ai_connector_usage', to: 'ai_connector_usage#index'
      get 'assistant_questions', to: 'assistant_questions#index'
      # What Quinn AI costs per dealer this month: AI tokens and messages (E96).
      get 'assistant_usage', to: 'assistant_questions#usage'
      get 'sms_registrations', to: 'sms_registrations#index'
      patch 'sms_registrations/:id', to: 'sms_registrations#update'
      post 'sms_registrations/:id/send_to_carriers', to: 'sms_registrations#send_to_carriers'
      post 'sms_registrations/:id/check', to: 'sms_registrations#check'
      # Shared texting numbers for Quinn AI and which dealers may use them (E96).
      get 'assistant_pool', to: 'assistant_pool#show'
      patch 'assistant_pool', to: 'assistant_pool#update'
      post 'assistant_pool/companies/:company_id', to: 'assistant_pool#add_company'
      delete 'assistant_pool/companies/:company_id', to: 'assistant_pool#remove_company'

      resources :live_visitors, only: [:index] do
        collection do
          get :history
        end
      end

      # Admin Buyers (Portal Users for Admin View)
      resources :buyers, only: [:index]
      
      # Admin Documents (Documents across all clients)
      resources :documents, only: [:index, :show, :create, :update, :destroy] do
        member do
          get :download
        end
      end
      
      resources :manufacturers do
        member do
          post :activate
          post :deactivate
        end
      end

      # Factory decor sheets and the finish samples read from them.
      get    'catalog_swatches', to: 'catalog_swatches#index'
      get    'catalog_swatches/color_checks', to: 'catalog_swatches#color_checks'
      post   'catalog_swatches/upload', to: 'catalog_swatches#upload'
      patch  'catalog_swatches/:id', to: 'catalog_swatches#update'
      delete 'catalog_swatches/sheets/:id', to: 'catalog_swatches#destroy_sheet'
      delete 'catalog_swatches/:id', to: 'catalog_swatches#destroy'

      # TrueView lab: AI renderings of model photos, every image model side by side.
      get  'trueview_lab', to: 'trueview_lab#index'
      get  'trueview_lab/finishes', to: 'trueview_lab#finishes'
      get  'trueview_lab/drawn', to: 'trueview_lab#drawn'
      get  'trueview_lab/runs', to: 'trueview_lab#runs'
      post 'trueview_lab/runs', to: 'trueview_lab#create_run'
      get  'trueview_lab/runs/:id', to: 'trueview_lab#show_run'
      get  'trueview_lab/review', to: 'trueview_lab#review'
      post 'trueview_lab/layers/:id/flag', to: 'trueview_lab#flag_layer'
      post 'trueview_lab/outlines/:id/flag', to: 'trueview_lab#flag_outline'
      post 'trueview_lab/photos', to: 'trueview_lab#choose_photos'
      post 'trueview_lab/photos/hide', to: 'trueview_lab#hide_photo'
      get  'trueview_lab/factory_runs/scopes', to: 'trueview_lab#factory_run_scopes'
      get  'trueview_lab/factory_runs/estimate', to: 'trueview_lab#factory_run_estimate'
      get  'trueview_lab/factory_runs', to: 'trueview_lab#factory_runs'
      post 'trueview_lab/factory_runs', to: 'trueview_lab#create_factory_run'
      post 'trueview_lab/factory_runs/:id/stop', to: 'trueview_lab#stop_factory_run'
      get  'trueview_lab/tint', to: 'trueview_lab#tint'
      put  'trueview_lab/tint', to: 'trueview_lab#update_tint'
      post 'trueview_lab/factory_runs/:id/continue', to: 'trueview_lab#continue_factory_run'
      post 'trueview_lab/layers/:id/approve', to: 'trueview_lab#approve_layer'
      get  'trueview_lab/attention', to: 'trueview_lab#attention'
      get  'trueview_lab/held', to: 'trueview_lab#held'
      get  'trueview_lab/held/auto', to: 'trueview_lab#held_auto'
      post 'trueview_lab/held/auto/look', to: 'trueview_lab#look_through_auto'
      post 'trueview_lab/held/close_out', to: 'trueview_lab#close_out_held'
      post 'trueview_lab/held/:key/show', to: 'trueview_lab#show_held'
      get  'trueview_lab/held/:key', to: 'trueview_lab#held_group'
      get    'trueview_transfer', to: 'trueview_transfer#export'
      post   'trueview_transfer', to: 'trueview_transfer#import'
      # Dealer agreement packages (Agreements::PackageInstaller): which exist, and installing one for a company.
      get    'agreement_packages', to: 'agreement_packages#index'
      post   'agreement_packages', to: 'agreement_packages#create'
      # Client onboarding checklists (E97).
      get    'onboarding_template', to: 'onboarding#template'
      post   'onboarding_template', to: 'onboarding#create_template'
      patch  'onboarding_template/:id', to: 'onboarding#update_template'
      delete 'onboarding_template/:id', to: 'onboarding#destroy_template'
      get    'onboarding', to: 'onboarding#index'
      get    'onboarding/:company_id', to: 'onboarding#show'
      post   'onboarding/:company_id/start', to: 'onboarding#start'
      post   'onboarding/:company_id/intro', to: 'onboarding#intro'
      post   'onboarding/:company_id/items', to: 'onboarding#create_item'
      patch  'onboarding/:company_id/items/:id', to: 'onboarding#update_item'
      delete 'onboarding/:company_id/items/:id', to: 'onboarding#destroy_item'
      post   'onboarding/:company_id/items/:id/done', to: 'onboarding#done'
      post   'onboarding/:company_id/items/:id/reopen', to: 'onboarding#reopen'
      post   'onboarding/:company_id/items/:id/seen', to: 'onboarding#seen'
      post   'onboarding/:company_id/items/:id/not_needed', to: 'onboarding#not_needed'
      post   'onboarding/:company_id/items/:id/note', to: 'onboarding#note'
      post   'onboarding/:company_id/items/:id/files', to: 'onboarding#upload'
      get    'onboarding/:company_id/items/:id/files/:file_id', to: 'onboarding#download'
      post   'onboarding/:company_id/items/:id/save_to_standard', to: 'onboarding#save_to_standard'
      post   'onboarding/:company_id/followers', to: 'onboarding#add_follower'
      delete 'onboarding/:company_id/followers/:user_id', to: 'onboarding#remove_follower'
      get    'truebuild_factories', to: 'truebuild_factories#index'
      put    'truebuild_factories/ready_share', to: 'truebuild_factories#update_ready_share'
      post   'truebuild_factories/:id/preview', to: 'truebuild_factories#preview'
      post   'truebuild_factories/:id/release', to: 'truebuild_factories#release'
      put    'truebuild_factories/:id/links', to: 'truebuild_factories#update_links'
      delete 'truebuild_factories/:id/release', to: 'truebuild_factories#unrelease'
      get    'truebuild_catalog_reviews', to: 'truebuild_catalog_reviews#index'
      post   'truebuild_catalog_reviews/:id/decide', to: 'truebuild_catalog_reviews#decide'
      post   'truebuild_catalog_reviews/:id/restore', to: 'truebuild_catalog_reviews#restore'

      # ==================== TRUEBUILD PRICE BOOKS (Platform Admin Only) ====================
      # Factory price packages imported once for every dealer. See CatalogPriceBooksController.
      resources :catalog_price_books do
        collection do
          get :factories
        end
        member do
          post :upload
          post :extract
          get  :items
          patch 'items/:item_id', action: :update_item, as: :update_item
          post :bulk_review
          post :auto_resolve
          get  :catalog
          get  :link_sources
          post :link_catalog
          post :publish
          # Colors that shared one option across sets get one each (Publisher.split_colors!).
          post :split_colors
          # Series a plant no longer builds or sells (Catalog::RetiredSeries).
          get :series
          post :retire_series
          get  'documents/:document_id/download', action: :download_document, as: :download_document
          post 'documents/:document_id/retry', action: :retry_document, as: :retry_document
          get  'documents/:document_id/tabs', action: :tabs, as: :document_tabs
          patch 'documents/:document_id/tabs', action: :update_tabs, as: :update_document_tabs
          patch 'documents/:document_id/plant', action: :update_plant, as: :update_document_plant
          post 'refresh_media'
          # What Claude and admins decided about its options (CatalogOptionDecisionsController).
          get  'option_decisions', to: 'catalog_option_decisions#index'
          post 'option_review', to: 'catalog_option_decisions#review'
          get  'options', to: 'catalog_option_decisions#options'
          # Correcting prices after publishing (CatalogPriceCorrectionsController).
          get   'prices', to: 'catalog_price_corrections#prices'
          patch 'prices/:kind/:price_id', to: 'catalog_price_corrections#update_price'
          get   'corrections', to: 'catalog_price_corrections#corrections'
        end
      end
      get  'catalog_price_requests', to: 'catalog_price_corrections#requests'
      post 'catalog_price_requests/:id/apply', to: 'catalog_price_corrections#apply'
      post 'catalog_price_requests/:id/dismiss', to: 'catalog_price_corrections#dismiss'
      post 'catalog_price_requests/:id/keep', to: 'catalog_price_corrections#keep'
      get  'catalog_option_requests', to: 'catalog_price_corrections#option_requests'
      post 'catalog_option_requests/:id/apply', to: 'catalog_price_corrections#apply_option'
      post 'catalog_option_requests/:id/keep', to: 'catalog_price_corrections#keep_option'
      post 'catalog_option_requests/:id/dismiss', to: 'catalog_price_corrections#dismiss_option'
      get   'option_decisions/patterns', to: 'catalog_option_decisions#patterns'
      patch 'option_decisions/:id', to: 'catalog_option_decisions#update'
      post  'option_decisions', to: 'catalog_option_decisions#create'

      # ==================== CATALOG SOURCES (Surface B — Platform Admin Only) ====================
      resources :catalog_sources do
        collection do
          get :adapter_options  # per-adapter form metadata (e.g. Clayton Epic regions)
          get  :clayton_home_centers        # typeahead for the Add Clayton Dealer picker
          get  :clayton_plant_lines         # a Clayton plant's model lines, by town or site
          post :refresh_clayton_directory   # force re-crawl of the Clayton retailer directory
          post :upload_snapshot             # load a captured Trove catalog without shell access
          get  :cavco_retailers             # typeahead for the Add Cavco Dealer picker
          post :refresh_cavco_directory     # rebuild the Cavco retailer directory
          get  :timber_creek_dealers           # typeahead for the Add Timber Creek Dealer picker
          post :refresh_timber_creek_directory # rebuild the Timber Creek retailer directory
        end
        member do
          post :test     # dry-run discover+parse, inline extraction rates (no ingest)
          post :run_now  # enqueue an immediate run
          get  :runs     # scrape_runs history for this source
          post :seed_inventory # one-time onboarding import of a Cavco dealer's real lot
        end
      end

      # ==================== KNOWLEDGE BASE ADMIN (Platform Admin Only) ====================
      # Questions the help assistant handed to support (E118).
      get   'guide/flags',     to: 'guide_flags#index'
      patch 'guide/flags/:id', to: 'guide_flags#update', constraints: { id: /\d+/ }

      # Release queue: help drafted for what changed in each build (E75).
      scope 'guide/releases', controller: :guide_releases do
        get  '',                     action: :index
        post 'check',                action: :check
        post 'digest',               action: :digest
        post 'tour_draft',           action: :tour_draft
        get  'adoption',             action: :adoption
        get  'gaps',                 action: :gaps
        post 'gaps',                 action: :draft_gap
        patch 'items/:id',           action: :update,  constraints: { id: /\d+/ }
        post 'items/:id/approve',    action: :approve, constraints: { id: /\d+/ }
        post 'items/:id/reject',     action: :reject,  constraints: { id: /\d+/ }
        post 'items/:id/redraft',    action: :redraft, constraints: { id: /\d+/ }
      end

      # Resource-dispatched CRUD — ?resource=modules|features|articles|tours|...
      scope :knowledge, controller: :knowledge do
        get    'analytics',           action: :analytics
        get    'analytics/:kind',     action: :analytics_kind, constraints: { kind: /searches|tours|articles/ }
        get    ':resource',           action: :index
        post   ':resource',           action: :create
        get    ':resource/:id',       action: :show,    constraints: { id: /\d+/ }
        patch  ':resource/:id',       action: :update,  constraints: { id: /\d+/ }
        put    ':resource/:id',       action: :update,  constraints: { id: /\d+/ }
        delete ':resource/:id',       action: :destroy, constraints: { id: /\d+/ }
      end
    end

    # ==================== PLATFORM SETTINGS ====================
    namespace :platform do
      # ==================== SUBSCRIPTION PLANS ====================
      resources :subscription_plans, path: 'subscription-plans' do
        member do
          post :set_modules
          patch :set_module_config
        end
        collection do
          get :modules
          get :templates
        end
      end
      
      # ==================== TENANTS (TENANT MANAGEMENT) ====================
      resources :tenants do
        # Tenant Subscription Management
        resource :subscription, only: [:show, :create, :update], controller: 'tenant_subscriptions' do
          post :cancel
          post :suspend
          post :activate
        end
        
        # Tenant Module Overrides
        get :modules, to: 'tenant_subscriptions#modules'
        post 'modules/override', to: 'tenant_subscriptions#override_module'
        delete 'modules/override/:module_key', to: 'tenant_subscriptions#remove_override'
        post 'modules/bulk_override', to: 'tenant_subscriptions#bulk_override'
        patch 'modules/config', to: 'tenant_subscriptions#update_module_config'

        # Per-tenant export controls (JSON format gate, limits, alert threshold)
        get   'export_settings', to: 'tenant_export_settings#show'
        patch 'export_settings', to: 'tenant_export_settings#update'

        member do
          get :check_domain_dns
          post :verify_domain
          post :generate_domain_token
          post :send_owner_invitation  # NEW: Send tenant owner invitation
          patch :update_owner_invitation  # NEW: Update owner invitation details
        end
        collection do
          get :check_subdomain_available
          get :check_domain_available
        end

        # Twilio SMS Provisioning (Platform Admin)
        post   'twilio/provision',   to: 'twilio_provisioning#provision'
        delete 'twilio/deprovision', to: 'twilio_provisioning#deprovision'
        get    'twilio/status',      to: 'twilio_provisioning#status'
      end

      # SMS Usage Dashboard (Platform Admin)
      get   'sms_usage',                        to: 'sms_usage#index'
      get   'sms_usage/:company_id',            to: 'sms_usage#show'
      patch 'sms_usage/:company_id/set_limit',  to: 'sms_usage#set_limit'

      get   'email_usage',                       to: 'email_usage#index'
      get   'email_usage/:company_id',           to: 'email_usage#show'
      patch 'email_usage/:company_id/set_limit', to: 'email_usage#set_limit'

      # Platform-side user monitoring. No tenant-facing equivalent, by design.
      resources :user_watches, only: %i[index show create destroy] do
        member do
          get :report
          get :timeline
        end
      end

      resource :settings, only: %i[show update] do
        post :test_email, on: :collection
        post :test_sms, on: :collection
      end

      # ==================== PLATFORM COMMUNICATIONS ====================
      # Unified communications API for all entity types
      get 'communications/:entity_type/:entity_id/history', to: 'communications#history'
      get 'communications/:entity_type/:entity_id/stats', to: 'communications#stats'
      get 'communications/:entity_type/:entity_id/channels', to: 'communications#channels'
      delete 'communications/:entity_type/:entity_id/messages/:id', to: 'communications#destroy'
      post 'communications/email', to: 'communications#email'
      post 'communications/sms', to: 'communications#sms'
      
      # Communication templates - Namespaced RESTful routes
      namespace :communications do
        resources :templates, only: [:index, :show, :create, :update, :destroy] do
          member do
            post :test
          end
        end
      end
      
      # ==================== SYNDICATION PARTNERS ====================
      resources :syndication_partners, path: 'syndication-partners' do
        member do
          patch :toggle
          post :regenerate_token, path: 'regenerate-token'
        end
      end
    end
  end

  # Phase 4A & 4B - Portal (Portal User System)
  namespace :api do
    namespace :portal do
      # Phase 4A - Authentication (Portal Users)
      post 'auth/login', to: 'auth#login'
      post 'auth/request_magic_link', to: 'auth#request_magic_link'
      post 'auth/magic-link', to: 'auth#request_magic_link'
      get 'auth/verify_magic_link', to: 'auth#verify_magic_link'
      get 'auth/claim_design', to: 'auth#claim_design'
      post 'auth/request_reset', to: 'auth#request_reset'
      # Alias for request_reset. Used to point at a nonexistent auth#forgot_password,
      # so anything hitting this path got a 404 instead of a reset email.
      post 'auth/forgot-password', to: 'auth#request_reset'
      post 'auth/reset-password', to: 'auth#reset_password'
      patch 'auth/reset_password', to: 'auth#reset_password'
      get 'auth/profile', to: 'auth#profile'
      get 'auth/verify_invitation', to: 'auth#verify_invitation'
      post 'auth/complete_registration', to: 'auth#complete_registration'
      
      # Phase 4B - Quote Management
      get 'truebuild_designs', to: 'truebuild_designs#index'
      post 'truebuild_designs/:id/shared', to: 'truebuild_designs#shared'
      resources :quotes, only: [:index, :show] do
        member do
          patch :accept
          patch :reject
        end
      end
      
      # Phase 4C - Communications
      # `threads` must be declared before `resources :communications`, otherwise
      # GET /communications/:id matches first and the request lands on #show with
      # id="threads", which 404s.
      get 'communications/threads', to: 'communications#threads'
      resources :communications, only: [:index, :show, :create] do
        member do
          patch :mark_as_read
        end
      end
      post 'communications/:thread_id/reply', to: 'communications#create'
      
      # Phase 4E - Document Management
      resources :documents, only: [:index, :show, :create, :destroy] do
        member do
          get :download
        end
      end

      # Mobile push device registration for the portal app
      resources :push_subscriptions, path: 'push-subscriptions', only: [:index, :create, :destroy],
                                     constraints: { id: /[^\/]+/ } do
        collection do
          post :test
          patch :opt_in, path: 'opt-in'
        end
      end

      # Biometric unlock (Face ID / fingerprint). Enrolment only: the token
      # exchange is shared with staff and contractors at
      # /api/v1/device-sessions/exchange, because a token identifies its own
      # owner and three copies would only add three ways to disagree.
      resources :device_sessions, path: 'device-sessions', only: [:index, :create, :destroy] do
        collection do
          delete :destroy_all, path: ''
        end
      end

      # Phase 4D - Communication Preferences
      get 'preferences', to: 'preferences#show'
      patch 'preferences', to: 'preferences#update'
      get 'preferences/history', to: 'preferences#history'
      
      # Portal Settings (Branding & Modules)
      get 'settings/branding', to: 'settings#branding'
      get 'settings/modules', to: 'settings#modules'
      
      # Phase 4F - Loans with Payment Processing
      resources :loans, only: [:index, :show] do
        member do
          get :payments
          post :make_payment
        end
      end
      
      # Phase 4F - Payment Methods (Saved Payment Methods)
      resources :payment_methods, only: [:index, :destroy], path: 'payment-methods' do
        member do
          post :set_default
        end
      end
      
      # Phase 4G - Invoices with Payment Processing
      resources :invoices, only: [:index, :show] do
        member do
          get :payments
          post :make_payment
          get :download
        end
        
        collection do
          get :stats
        end
      end
      
      # Portal Project Progress
      resources :projects, only: [:index, :show] do
        collection do
          get :pending_approvals  # Cross-project list of work awaiting buyer review (dashboard tile)
        end
        member do
          post :acknowledge_task  # POST body: { phase_id:, task_id: }
          # Client review actions on a completed contractor assignment.
          # POST body: { notes: } (required for request_revision)
          post 'reviews/:assignment_id/approve',          action: :approve
          post 'reviews/:assignment_id/request_revision', action: :request_revision
          post 'reviews/:assignment_id/reject',           action: :reject
        end
      end

      # Portal Service Tickets
      resources :service_tickets, only: [:index, :show, :create], path: 'service-tickets' do
        member do
          post :notes # Customer replies to a customer-facing note thread
        end
      end

      # Portal Agreements
      resources :agreements, only: [:index, :show] do
        member do
          get :download
        end
      end
    end
  end

  # ==================== CONTRACTOR PORTAL ====================
  namespace :api do
    namespace :contractor do
      # Authentication
      post 'sessions/magic_link', to: 'sessions#magic_link'
      post 'sessions/verify', to: 'sessions#verify'
      post 'sessions/login', to: 'sessions#login'

      # Biometric unlock (Face ID / fingerprint). Enrolment only: the token
      # exchange is shared with staff and contractors at
      # /api/v1/device-sessions/exchange, because a token identifies its own
      # owner and three copies would only add three ways to disagree.
      resources :device_sessions, path: 'device-sessions', only: [:index, :create, :destroy] do
        collection do
          delete :destroy_all, path: ''
        end
      end

      # Dashboard
      get 'dashboard', to: 'dashboard#index'

      # Profile
      get 'profile', to: 'profile#show'
      patch 'profile', to: 'profile#update'
      post 'profile/set_password', to: 'profile#set_password'
      post 'profile/sync_credentials', to: 'profile#sync_credentials'

      # Branding
      get 'branding', to: 'branding#show'

      # Projects
      resources :projects, only: [:index, :show] do
        # Invoices sent from the portal become draft bills (E68)
        resources :invoices, only: [:index, :create]
      end

      # Bid requests sent to me, and my answers (E68 step 4)
      resources :bids, only: [:index, :show] do
        member do
          post :submit
          post :decline
          # Files sent with the bid (E87)
          post 'files', action: :upload_file
          delete 'files/:file_id', action: :remove_file
        end
      end

      # Tasks
      resources :tasks, only: [:index, :show] do
        member do
          patch :update_status
          patch :toggle_checklist_item
          patch :add_note
          post :submit_for_review
          get :work_logs
          post :work_logs, action: :create_work_log
        end
      end

      # Service Tickets
      resources :service_tickets, only: [:index, :show], path: 'service-tickets' do
        member do
          patch :update_status
          patch :add_note
          post :submit_for_review
          get :work_logs
          post :work_logs, action: :create_work_log
          # Vendor confirms what was actually done on one complaint.
          patch 'issues/:issue_id', action: :confirm_issue
        end
      end

      # Uploads
      post 'uploads', to: 'uploads#create'
      delete 'uploads', to: 'uploads#destroy'
    end
  end

  # ==================== PARTNER API (API Key Auth) ====================
  namespace :api do
    namespace :partner do
      namespace :v1 do
        # Health check
        get 'ping', to: 'ping#show'

        # Tier 1 - Core CRM Resources
        resources :contacts, only: [:index, :show, :create, :update, :destroy]
        resources :leads, only: [:index, :show, :create, :update, :destroy]
        resources :accounts, only: [:index, :show, :create, :update, :destroy]
        resources :deals, only: [:index, :show, :create, :update, :destroy]

        # Tier 2 - Operations & Inventory
        resources :vehicles, only: [:index, :show, :create, :update, :destroy]
        resources :invoices, only: [:index, :show, :create, :update, :destroy]
        resources :service_tickets, only: [:index, :show, :create, :update, :destroy], path: 'service-tickets'
        resources :quotes, only: [:index, :show, :create, :update, :destroy]

        # Tier 3 - Organization & Finance
        resources :locations, only: [:index, :show, :create, :update, :destroy]
        resources :users, only: [:index, :show]
        resources :payments, only: [:index, :show, :create, :update, :destroy]
        resources :loans, only: [:index, :show, :create, :update, :destroy]

        # Phone systems (3CX CRM template): caller lookup, create lead, call journaling
        match 'phone/lookup', to: 'phone#lookup', via: [:get, :post]
        post 'phone/contacts', to: 'phone#create_contact'
        post 'phone/calls', to: 'phone#calls'
        post 'phone/chats', to: 'phone#chats'

        # Webhooks
        get 'webhook-events', to: 'webhook_events#index'
        resources :webhook_endpoints, only: [:index, :show, :create, :update, :destroy], path: 'webhook-endpoints' do
          resources :deliveries, only: [:index, :show], controller: 'webhook_deliveries'
        end
      end
    end
  end

end

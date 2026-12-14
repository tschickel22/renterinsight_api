module Api
  module Crm
    class DealsController < ApplicationController
      before_action :set_company_scope
      before_action :set_deal, only: [:show, :update, :destroy, :deletion_check, :move_stage, :tags, :add_tags, :remove_tag, :service_tickets, :max_advance, :sales_tax]
      include RecordFiles
      record_files_for :deal, finder: :set_deal, resource: 'deals'
      include PostedDealChanges
      include FollowedRecords
      # An edit to an approved deal posts the difference and updates its invoice.
      around_action :keep_posted_deal_in_step, only: [:update]

      # GET /api/crm/deals
      def index
        return unless authorize_action!('deals', 'read')
        
        # Company deals narrowed by RBAC location access + the active location
        # filter (shared with #owners so the Owner dropdown matches the list).
        deals = deals_in_location_scope

        # DEFAULT VIEW SCOPING: Sales reps see only their own deals unless explicitly requesting broader view
        # Admins and users with 'read_all' permission can expand to see all deals
        view_scope = params[:view] # 'my', 'team', 'all'

        # One account's or contact's own Deals tab lists every deal on that
        # record, whoever owns it: "My Deals" there hid a buyer's deals from
        # everyone but the owner (and anyone on a copied admin role).
        # Location access above still applies.
        record_page = params[:account_id].present? || params[:contact_id].present?

        unless current_user.effective_admin? || view_scope == 'all' || record_page
          # Default to "My Deals" for non-admin users
          # Deals they follow count as theirs too (backlog E86).
          deals = deals.where('deals.user_id = ? OR deals.primary_salesperson_id = ? OR deals.assigned_to = ?',
                              current_user.id, current_user.id, current_user.email)
                       .or(deals.followed_by(current_user.id))
        end

        deals = deals.includes(:account, :contact, :co_applicant_contact, :territory, :user, :location, :deal_products, :commission_plan, :followers)
        deals = apply_sort(deals)

        # Filter by account if provided (support both account_id and customer_id for backward compatibility)
        if params[:account_id].present?
          deals = deals.where(account_id: params[:account_id])
        elsif params[:customer_id].present?
          # customer_id can refer to either account_id or contact_id
          deals = deals.where('account_id = ? OR contact_id = ?', params[:customer_id], params[:customer_id])
        end
        
        # Filter by contact if provided
        deals = deals.where(contact_id: params[:contact_id]) if params[:contact_id].present?
        
        # Filter by stage if provided (one, or a comma list)
        stages = list_param(params[:stage])
        deals = deals.where(stage: stages) if stages.any?
        
        # Filter by territory if provided
        deals = deals.where(territory_id: params[:territory_id]) if params[:territory_id].present?
        
        # Filter by owner if provided
        deals = deals.where(user_id: params[:user_id]) if params[:user_id].present?

        # Owner (several, or 'unassigned'/'null'), follower and "mine" (owned
        # or followed). See FollowedRecords.
        deals = apply_follower_filters(deals)

        # Filter by status
        case params[:status]
        when 'open'
          deals = deals.open_for(@company)
        when 'won'
          deals = deals.won(@company)
        when 'lost'
          deals = deals.lost(@company)
        end

        # Apply search filter
        if params[:search].present?
          deals = deals.matching_text(params[:search])
        end
        
        # Count BEFORE pagination
        total_count = deals.count
        
        # Paginate
        page = (params[:page] || 1).to_i
        per_page = (params[:per_page] || 50).to_i
        per_page = [per_page, 200].min  # Cap at 200
        deals = deals.offset((page - 1) * per_page).limit(per_page)

        # Batch-load the most recent polymorphic Note per deal so the list/cards/
        # kanban views can show a Notes preview with hover details — without N+1
        # queries. Postgres DISTINCT ON keeps just the first row per entity_id;
        # the inner ORDER BY makes "first" mean "most recent".
        page_ids = deals.map(&:id).map(&:to_s)
        last_notes_by_deal = if page_ids.any?
          Note.where(entity_type: 'deal', entity_id: page_ids)
              .order(Arel.sql('entity_id, created_at DESC'))
              .select('DISTINCT ON (entity_id) entity_id, content, created_at, created_by_name')
              .each_with_object({}) { |n, acc| acc[n.entity_id.to_i] = n }
        else
          {}
        end

        # A quote links to a deal through its Deal Sheet, so the quote form lists those.
        with_sheet = DealHomeBuild.where(deal_id: deals.map(&:id), live: true).pluck(:deal_id).to_set

        render json: {
          deals: deals.map { |d|
            n = last_notes_by_deal[d.id]
            deal_json(d).merge(
              lastNote: n ? { content: n.content, createdAt: n.created_at, createdByName: n.created_by_name } : nil,
              hasDealSheet: with_sheet.include?(d.id)
            )
          },
          meta: {
            total: total_count,
            page: page,
            per_page: per_page,
            total_pages: (total_count.to_f / per_page).ceil
          }
        }
      end

      # GET /api/crm/deals/owners
      # Distinct deal owners within the caller's scope, so the Owner filter only
      # lists users who actually own deals (not every company user). Honors the
      # same RBAC + location scoping as the list, so the options match what's
      # visible. Includes a hasUnassigned flag for the "Unassigned" option.
      def owners
        return unless authorize_action!('deals', 'read')

        deals = deals_in_location_scope

        owner_ids      = deals.where.not(owner_id: nil).distinct.pluck(:owner_id)
        has_unassigned = deals.where(owner_id: nil).exists?

        owners = @company.users.where(id: owner_ids).map do |u|
          { id: u.id, name: u.name, email: u.email }
        end.sort_by { |o| o[:name].to_s.downcase }

        render json: { owners: owners, hasUnassigned: has_unassigned }
      end

      # Quick Deal (Tom, 2026-12-14). Never includes company_id: the account,
      # contact and deal are all built through @company.
      QUICK_START_PERSON = %i[first_name last_name email phone street city state zip country].freeze
      QUICK_START_DEAL = %i[name stage vehicle_id value down_payment trade_allowance trade_payoff expected_close_date source_id
                            delivery_street delivery_city delivery_state delivery_zip].freeze

      # What to do about someone already here (Deals::QuickStart).
      QUICK_START_MATCH = %i[mode type id].freeze

      # POST /api/crm/deals/quick_start
      #   buyer: { ...person }, co_buyer: { ...person }, deal: { ...deal },
      #   lines: [{ template_id | allowance_id, name, price, quantity, taxable }]
      # The walk-in. One save makes the customer, the contact, an optional
      # co-buyer and the deal with its home line, so an agreement can print
      # straight away instead of the rep entering a lead and converting it while
      # the buyer waits. See Deals::QuickStart.
      def quick_start
        return unless authorize_action!('deals', 'create')

        buyer = params.require(:buyer).permit(*QUICK_START_PERSON)
        co_buyer = params[:co_buyer].present? ? params.require(:co_buyer).permit(*QUICK_START_PERSON) : nil
        deal_attrs = params[:deal].present? ? params.require(:deal).permit(*QUICK_START_DEAL) : {}
        lines = params.permit(lines: Deals::ExtraLines::KEYS)[:lines] || []

        starter = Deals::QuickStart.new(company: @company, user: current_user, location_id: quick_start_location_id)
        result = ActiveRecord::Base.transaction do
          starter.call(buyer: buyer, co_buyer: co_buyer, deal: deal_attrs, lines: lines,
                       buyer_match: params.permit(buyer_match: QUICK_START_MATCH)[:buyer_match],
                       co_buyer_match: params.permit(co_buyer_match: QUICK_START_MATCH)[:co_buyer_match])
        end
        starter.notify_reps

        render json: {
          accountId: result.account.id,
          contactId: result.contact.id,
          coBuyerId: result.co_buyer&.id,
          dealId: result.deal.id,
          dealNumber: result.deal.deal_number,
          # The rep is told when we filed this on someone already here rather
          # than making a second copy of them.
          reusedContact: result.reused_contact,
          # The account the co-buyer was on before, when they were moved to this one.
          coBuyerMovedFrom: result.co_buyer_moved_from,
          convertedLead: result.lead.present?,
          # Named when the deal went to someone else (the lead's salesperson).
          dealOwnerName: (result.deal.owner&.name if result.deal.owner_id != current_user.id),
          customerName: [result.contact.first_name, result.contact.last_name].compact.join(' ')
        }, status: :created
      rescue Deals::QuickStart::AlreadyHere => e
        people = Deals::WalkInPeople.new(company: @company, user: current_user)
        render json: { error: e.message, who: e.who, people: e.people.map { |p| people.as_json_for(p) } }, status: :conflict
      rescue Deals::QuickStart::Problem => e
        render json: { error: e.message }, status: :unprocessable_entity
      rescue ActiveRecord::RecordInvalid => e
        render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end

      # GET /api/crm/deals/quick_start_people?search=  (the search box)
      #                                    ?email=&phone=  (who they belong to)
      def quick_start_people
        return unless authorize_action!('deals', 'create')

        people = Deals::WalkInPeople.new(company: @company, user: current_user)
        found = params[:search].present? ? people.search(params[:search]) : people.matching(email: params[:email], phone: params[:phone])
        render json: { people: found.map { |p| people.as_json_for(p) } }
      end

      # POST /api/crm/deals/quick_start_tax
      #   buyer: { state, zip }, deal: { ...deal }, lines: [...]
      # The sales tax and total this Quick Deal would save with. Saves nothing.
      def quick_start_tax
        return unless authorize_action!('deals', 'create')

        render json: Deals::QuickStartTax.new(company: @company, location_id: quick_start_location_id).call(
          buyer: params.permit(buyer: %i[state zip])[:buyer] || {},
          deal: params.permit(deal: QUICK_START_DEAL)[:deal] || {},
          lines: params.permit(lines: Deals::ExtraLines::KEYS)[:lines] || []
        )
      rescue Deals::QuickStart::Problem => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/crm/deals/by_stage
      def by_stage
        return unless authorize_action!('deals', 'read')
        
        stage = params[:stage]
        if stage.blank?
          render json: { error: 'Stage parameter is required' }, status: :bad_request
          return
        end
        
        # STRICT TENANT ISOLATION: Only show deals from current company
        deals = @company.deals.where(stage: stage)

        # Location filter (param overrides header; legacy = strict header narrowing)
        deals = filter_deals_by_location(deals) do |scope|
          Current.location_filtered? ? scope.where(location_id: Current.location_id) : scope
        end

        deals = deals.includes(:account, :contact, :co_applicant_contact, :territory, :user, :location, :deal_products)
                    .order(created_at: :desc)
        
        render json: deals.map { |d| deal_json(d) }
      end

      # GET /api/crm/deals/metrics
      def metrics
        return unless authorize_action!('deals', 'read')
        
        # STRICT TENANT ISOLATION: Only metrics for current company
        company_deals = @company.deals.active

        # Location filter (param overrides header; legacy = strict header narrowing)
        company_deals = filter_deals_by_location(company_deals) do |scope|
          Current.location_filtered? ? scope.where(location_id: Current.location_id) : scope
        end

        # DEFAULT VIEW SCOPING: Apply same scoping as index action
        view_scope = params[:view] # 'my', 'team', 'all'
        
        unless current_user.effective_admin? || view_scope == 'all'
          # Default to "My Deals" for non-admin users
          company_deals = company_deals.where('deals.user_id = ? OR deals.primary_salesperson_id = ? OR deals.assigned_to = ?',
                                             current_user.id, current_user.id, current_user.email)
                                       .or(company_deals.followed_by(current_user.id))
        end

        # The same owner / follower / mine filters as the list, so the tiles
        # agree with it.
        company_deals = apply_follower_filters(company_deals)

        # Overall metrics
        total_value = company_deals.open_for(@company).sum(:value)
        total_count = company_deals.open_for(@company).count
        won_value = company_deals.won(@company).sum(:value)
        won_count = company_deals.won(@company).count
        lost_count = company_deals.lost(@company).count
        
        # Win rate
        closed_count = won_count + lost_count
        win_rate = closed_count > 0 ? (won_count.to_f / closed_count * 100).round(2) : 0
        
        # Average deal size
        avg_deal_value = total_count > 0 ? (total_value / total_count).round(2) : 0
        
        # By stage - using lowercase normalized stages
        by_stage = company_deals.open_for(@company).group(:stage).count
        value_by_stage = company_deals.open_for(@company).group(:stage).sum(:value)
        
        # Recent activity
        recent_created = company_deals.where('created_at >= ?', 30.days.ago).count
        recent_won = company_deals.where('won_at >= ?', 30.days.ago).count
        recent_lost = company_deals.where('lost_at >= ?', 30.days.ago).count
        
        render json: {
          total: {
            value: total_value,
            count: total_count,
            avgValue: avg_deal_value
          },
          won: {
            value: won_value,
            count: won_count
          },
          lost: {
            count: lost_count
          },
          winRate: win_rate,
          byStage: by_stage.transform_keys(&:to_s),
          valueByStage: value_by_stage.transform_keys(&:to_s),
          recent: {
            created: recent_created,
            won: recent_won,
            lost: recent_lost
          }
        }
      end

      # GET /api/crm/deals/forecast
      def forecast
        return unless authorize_action!('deals', 'read')
        
        # STRICT TENANT ISOLATION: Only forecast for current company
        # Calculate forecast by territory and time period
        period = params[:period] || 'month' # month, quarter, year
        
        date_field = case period
        when 'quarter'
          '3 months'
        when 'year'
          '12 months'
        else
          '1 month'
        end
        
        # Every open deal in this company's own pipeline (not a fixed list of
        # stage names, which custom pipelines never matched), skipping any
        # soft-deleted deal.
        forecast_deals = @company.deals.active.open_for(@company)
                            .where('expected_close_date <= ?', date_field.to_s.split.first.to_i.send(date_field.split.last).from_now)
        
        # Location filter (param overrides header; legacy = strict header narrowing)
        forecast_deals = filter_deals_by_location(forecast_deals) do |scope|
          Current.location_filtered? ? scope.where(location_id: Current.location_id) : scope
        end

        total_forecast = forecast_deals.sum(:value)
        weighted_forecast = forecast_deals.sum('value * probability / 100')
        
        by_territory = {}
        # STRICT TENANT ISOLATION: Only show territories for current company
        @company.territories.each do |territory|
          territory_deals = forecast_deals.where(territory_id: territory.id)
          by_territory[territory.id] = {
            name: territory.name,
            totalValue: territory_deals.sum(:value),
            weightedValue: territory_deals.sum('value * probability / 100'),
            count: territory_deals.count
          }
        end
        
        render json: {
          period: period,
          totalForecast: total_forecast,
          weightedForecast: weighted_forecast,
          byTerritory: by_territory
        }
      end

      # GET /api/crm/deals/:id
      def show
        return unless authorize_action!('deals', 'read')

        render json: deal_json(@deal, detailed: true)
      end

      # GET /api/crm/deals/:id/sales_tax
      # A home sale's tax by the state's rules (E119), as approval will post
      # it: the state and county lines, the counties to choose from, and
      # whether the deal's lines follow these rules (a deal with no Deal
      # Sheet that is not yet posted) or keep their own rates.
      def sales_tax
        return unless authorize_action!('deals', 'read')

        # The county from the address, worked out again now (E119): a deal
        # whose address changed since it was last taxed shows today's county.
        # A won or posted deal keeps the county and tax it closed with.
        unless @deal.cost_snapshotted?
          before = @deal.tax_county
          Tax::CountyLookup.sync!(@deal)
          Tax::DealLines.refresh!(@deal.reload) if @deal.tax_county.to_s != before.to_s
        end
        lines = Tax::DealLines.new(@deal)
        home_sale = Tax::DealTax.home_sale?(@deal)
        home_type = Tax::DealTax.home_type_of(Tax::DealTax.home_of(@deal))
        # A deal with a Deal Sheet: the sheet's own figures.
        tax = if @deal.home_build then @deal.home_build.totals.to_h['tax']&.deep_symbolize_keys
              elsif home_sale then lines.result.except(:rules)
              end
        lookup = Tax::CountyLookup.new(@deal)
        render json: { home_sale: home_sale, rules_apply: home_sale && (@deal.home_build.present? || lines.applies?),
                       tax_county: @deal.reload.tax_county, tax_county_source: @deal.tax_county_source,
                       county_lookup: lookup.needed? ? lookup.call : nil, county_from: lookup.preferred,
                       county_choices: tax&.dig(:county, :choices) || [], tax: tax,
                       # The Deliver to block: where the buyer takes the home and the site's county.
                       deliver_to: Tax::DeliverTo.for(@deal),
                       # A modular home: the rep says whether the dealer installs it (its own rate).
                       modular: home_type == 'modular', modular_installed: Tax::DealTax.modular_installed?(@deal),
                       won: @deal.cost_snapshotted? }
      end

      # GET /api/crm/deals/:id/max_advance
      # Lender Max Advance for this deal's vehicle (Phase 4a surfacing), with a status
      # classifying the deal's home line-item price against the caps. Cost-derived, so it
      # additionally requires deals:read:view_cost_details (mirrors deal_json cost gating).
      def max_advance
        return unless authorize_action!('deals', 'read')

        unless current_user&.has_permission?('deals', 'read', scope: 'view_cost_details')
          return render json: { error: 'Forbidden - cost details permission required',
                                required_permission: 'deals:read:view_cost_details' }, status: :forbidden
        end

        vehicle = @deal.vehicle
        # Lender: explicit ?lender_id= override (live preview from the deal's lender picker)
        # falls back to the deal's saved lender.
        lender =
          if params[:lender_id].present?
            @company.lenders.active.find_by(id: params[:lender_id]) || @deal.lender
          else
            @deal.lender
          end

        # LIVE PREVIEW: when the client passes the current (possibly unsaved) line items, use
        # them — so adding a home + packages mid-edit immediately resolves allowances and
        # recomputes caps WITHOUT requiring a save. Otherwise fall back to the deal's saved
        # deal_products. Both go through the SAME resolver so behavior is identical.
        if params[:items].present?
          home_price, deal_items = items_from_params(params[:items])
        else
          home_price = nil
          deal_items = deal_addon_items_for(@deal)
        end

        # Home line-item price is the BASE of the financed package. From the passed items when
        # previewing; otherwise the LIVE home line item price (what the rep currently sees),
        # falling back to selling_price, then all-lines total, for legacy deals.
        if home_price.nil? || home_price.to_f <= 0
          home_price = @deal.home_line_item_price
          home_price = @deal.selling_price if home_price.nil? || home_price.to_f <= 0
          home_price = @deal.line_items_price if home_price.nil? || home_price.to_f <= 0
        end
        home_price = home_price.to_f

        # Dealer-installed item allowances on the deal drive the CONFIGURED max advance; base
        # is computed alongside. resolve_items returns BOTH the calculator adds and a display
        # list flagging each line allowance-backed vs dealer-add-on.
        resolved = MaxAdvanceSurfacing.resolve_items(company: @company, items: deal_items)
        adds = resolved[:adds]

        # COMPARED (financed) PRICE = home price + the SELLING PRICES of the qualified
        # (allowance-backed) add-ons. That's the apples-to-apples figure against the caps,
        # which themselves are home + those add-ons' allowances. Non-qualified add-ons
        # (no lender allowance) are EXCLUDED — they sit outside the financed portion (shown
        # in the worksheet's "not advanced by lender" group). The gap between a qualified
        # add-on's selling price and its allowance is the unfinanceable overage, which the
        # GREEN/YELLOW/RED flag surfaces.
        qualified_addons_price = resolved[:line_items].sum { |li| li[:allowance_backed] ? li[:price].to_f * (li[:qty].to_i.positive? ? li[:qty].to_i : 1) : 0.0 }
        price = (home_price + qualified_addons_price).round(2)

        result = MaxAdvanceSurfacing.evaluate(
          vehicle: vehicle, lender: lender, deal: @deal, price: price, adds: adds
        )

        render json: {
          dealId: @deal.id,
          vehicleId: vehicle&.id,
          vehicleName: vehicle&.display_name,
          lenderId: lender&.id,
          lenderName: lender&.name,
          comparedPrice: price,                 # home + qualified add-on selling prices (financed package)
          homePrice: home_price,                # home line only
          qualifiedAddonsPrice: qualified_addons_price.round(2),
          standardMsp: result[:standard_msp],   # CONFIGURED (base + selected allowances)
          maximumMsp: result[:maximum_msp],
          baseStandardMsp: result[:base_standard_msp],  # bare home, no adds
          baseMaximumMsp: result[:base_maximum_msp],
          addsCount: adds.size,
          status: result[:status],            # within_standard | within_maximum | over_maximum | null
          reason: result[:reason],            # null, or why MSP couldn't be computed
          flag: result[:reason] ? MaxAdvanceSurfacing.flag_for(result[:reason]) : nil,
          breakdown: result[:breakdown],
          lineItems: resolved[:line_items],   # deal's add-ons, allowance-flagged (for the worksheet)
          # Lenders the rep can pick from the deal's Max Advance bar (so they don't have to
          # leave the deal to set one). hasSchedule flags which have a markup config.
          availableLenders: @company.lenders.active.by_name.map { |l| { id: l.id, name: l.name, hasSchedule: l.markup_config.present? } }
        }
      end

      # POST /api/crm/deals
      # FIX: Improved error handling for deal creation
      def create
        return unless authorize_action!('deals', 'create')
        
        # STRICT TENANT ISOLATION: Create deal within current company
        create_attrs = deal_params
        site_county = create_attrs.delete(:site_county)
        deal = @company.deals.new(create_attrs)
        if site_county.present?
          begin
            deal.sale_details = deal.sale_details.to_h.merge('county' => SiteCounty.canonical(deal.delivery_state, site_county))
          rescue ArgumentError => e
            return render json: { error: e.message }, status: :unprocessable_entity
          end
        end
        
        # Auto-assign owner to current user if not specified
        deal.owner_id ||= current_user&.id
        deal.user_id ||= current_user&.id

        # Copy addresses from contact or account if not already set
        if deal.billing_street.blank?
          if deal.contact_id.present?
            contact = @company.contacts.find_by(id: deal.contact_id)
            PipelineCopyService.contact_to_deal(contact, deal) if contact
          elsif deal.account_id.present?
            account = @company.accounts.find_by(id: deal.account_id)
            if account
              deal.billing_street  ||= account.billing_street
              deal.billing_city    ||= account.billing_city
              deal.billing_state   ||= account.billing_state
              deal.billing_zip     ||= account.billing_postal_code
              deal.billing_country ||= account.billing_country
              deal.delivery_street  ||= account.shipping_street
              deal.delivery_city    ||= account.shipping_city
              deal.delivery_state   ||= account.shipping_state
              deal.delivery_zip     ||= account.shipping_postal_code
              deal.delivery_country ||= account.shipping_country
            end
          end
        end
        
        # Auto-assign location from selector (if user selected a specific location)
        deal.location_id ||= Current.location_id if Current.location_id.present?
        
        # RBAC fallback: Location-tier users auto-assign to their first location if no selector
        if deal.location_id.nil? && current_user.uses_rbac? && !current_user.effective_admin?
          location_ids = permission_service.accessible_location_ids
          deal.location_id ||= location_ids.first if location_ids.any?
        end
        
        if deal.save
          # FIX: Safely create stage history with error handling
          begin
            deal.deal_stage_histories.create(
              stage: deal.stage,
              changed_by_id: current_user_id,
              notes: 'Deal created'
            )
          rescue => e
            # Log the error but don't fail the request
            Rails.logger.error "Failed to create stage history: #{e.message}"
          end
          
          render json: deal_json(deal, detailed: true), status: :created
        else
          render json: { errors: deal.errors.full_messages }, status: :unprocessable_entity
        end
      rescue => e
        # FIX: Catch any unexpected errors and return meaningful message
        Rails.logger.error "Deal creation failed: #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        render json: { error: "Failed to create deal: #{e.message}" }, status: :internal_server_error
      end

      # PATCH/PUT /api/crm/deals/:id
      def update
        return unless authorize_action!('deals', 'update')
        
        old_stage = @deal.stage

        # Merge custom_field_values rather than replace (preserves other custom fields)
        if params[:deal][:custom_field_values].present?
          existing = @deal.custom_field_values || {}
          merged = existing.merge(params[:deal][:custom_field_values].to_unsafe_h)
          params[:deal][:custom_field_values] = merged
        end
        
        if (problem = signed_terms_problem)
          return render json: { error: problem }, status: :conflict
        end

        attrs = deal_params.to_h.with_indifferent_access
        # A county the rep picks is theirs; cleared, it goes back to the address lookup (E119).
        attrs = attrs.merge(tax_county_source: attrs[:tax_county].present? ? 'rep' : nil) if attrs.key?(:tax_county)
        if attrs.key?(:delivery_point) && !%w[deliver lot].include?(attrs[:delivery_point])
          return render json: { error: 'delivery_point must be deliver or lot' }, status: :unprocessable_entity
        end
        # The homesite's county lives with the agreement's site details ('' goes back to the site ZIP's).
        if attrs.key?(:site_county)
          site_county = attrs.delete(:site_county)
          begin
            site_county = SiteCounty.canonical(attrs[:delivery_state] || @deal.delivery_state, site_county)
          rescue ArgumentError => e
            return render json: { error: e.message }, status: :unprocessable_entity
          end
          attrs = attrs.merge(sale_details: @deal.sale_details.to_h.merge('county' => site_county).compact)
        end
        # Installed by the dealer, on a modular home: kept with the sale details, it sets the tax rate.
        if attrs.key?(:modular_installed)
          installed = ActiveModel::Type::Boolean.new.cast(attrs.delete(:modular_installed)) == true
          if @deal.cost_snapshotted? && installed != Tax::DealTax.modular_installed?(@deal)
            return render json: { error: 'This deal is won, so its tax is what it closed with.' }, status: :conflict
          end

          details = (attrs[:sale_details] || @deal.sale_details).to_h
          attrs = attrs.merge(sale_details: installed ? details.merge('modular_installed' => true) : details.except('modular_installed'))
        end
        if @deal.update(attrs)
          # Where the home goes and the buyer's county decide the tax (E119). The trade
          # can lower the taxed price, and with the payments it sets what the buyer owes.
          if (@deal.saved_changes.keys & %w[tax_county tax_county_source delivery_state delivery_zip billing_state billing_zip delivery_point contact_id sale_details
                                             trade_allowance trade_payoff contract_down_payment additional_payment]).any? ||
             attrs.key?(:tax_county)
            Tax::DealLines.refresh!(@deal)
            @deal.reload
          end
          # Track stage change
          if old_stage != @deal.stage
            begin
              @deal.deal_stage_histories.create(
                stage: @deal.stage,
                previous_stage: old_stage,
                changed_by_id: current_user_id,
                notes: params[:stage_change_notes]
              )
            rescue => e
              Rails.logger.error "Failed to create stage history: #{e.message}"
            end

            # Auto-set actual_close_date when deal is won
            if @deal.stage_is_won? && @deal.actual_close_date.blank?
              @deal.update_column(:actual_close_date, Date.today)
            end
          end

          render json: deal_json(@deal, detailed: true)
        else
          render json: { errors: @deal.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # POST /api/crm/deals/:id/move_stage
      def move_stage
        return unless authorize_action!('deals', 'update')
        
        new_stage = params[:stage]
        notes = params[:notes]
        
        if new_stage.blank?
          render json: { error: 'Stage is required' }, status: :bad_request
          return
        end
        
        old_stage = @deal.stage
        
        if @deal.update(stage: new_stage)
          # Create stage history
          begin
            @deal.deal_stage_histories.create(
              stage: new_stage,
              previous_stage: old_stage,
              changed_by_id: current_user_id,
              notes: notes
            )
          rescue => e
            Rails.logger.error "Failed to create stage history: #{e.message}"
          end

          # Auto-set actual_close_date when deal is won
          if @deal.stage_is_won? && @deal.actual_close_date.blank?
            @deal.update_column(:actual_close_date, Date.today)
          end
          
          render json: deal_json(@deal, detailed: true)
        else
          render json: { errors: @deal.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # GET /api/crm/deals/:id/tags
      def tags
        return unless authorize_action!('deals', 'read')
        
        # Get tags through the association
        tags = @deal.tags.map do |tag|
          {
            id: tag.id,
            name: tag.name,
            description: tag.description,
            color: tag.color,
            category: tag.category,
            type: tag.try(:tag_type),
            isSystem: tag.try(:is_system),
            isActive: tag.try(:is_active),
            usageCount: tag.usage_count,
            createdBy: tag.try(:created_by),
            createdAt: tag.created_at,
            updatedAt: tag.updated_at
          }.compact
        end
        
        render json: tags
      end

      # POST /api/crm/deals/:id/tags
      def add_tags
        return unless authorize_action!('deals', 'update')
        
        tag_names = params[:tags] || []
        tag_names = tag_names.split(',') if tag_names.is_a?(String)
        
        tag_names.each do |tag_name|
          # Find or create tag within current company scope
          tag = @company.tags.find_or_create_by!(name: tag_name.strip) do |new_tag|
            new_tag.color = '#6B7280'
            new_tag.is_active = true
            new_tag.created_by = current_user&.id&.to_s || 'system'
          end
          
          # Create tag assignment using polymorphic association
          TagAssignment.find_or_create_by!(
            tag: tag,
            entity_type: 'Deal',
            entity_id: @deal.id
          ) do |assignment|
            assignment.company_id = @company.id
            assignment.assigned_by = current_user&.id&.to_s || 'system'
            assignment.assigned_at = Time.current
          end
        end
        
        # Reload tags association to get updated list
        @deal.reload
        render json: deal_json(@deal, detailed: true)
      end

      # DELETE /api/crm/deals/:id/tags/:tag_name
      def remove_tag
        return unless authorize_action!('deals', 'update')
        
        # Find tag within company scope
        tag = @company.tags.find_by(name: params[:tag_name])
        
        if tag
          # Remove tag assignment using polymorphic association
          TagAssignment.where(
            tag: tag,
            entity_type: 'Deal',
            entity_id: @deal.id
          ).destroy_all
        end
        
        # Reload tags association to get updated list
        @deal.reload
        render json: deal_json(@deal, detailed: true)
      end

      # DELETE /api/crm/deals/:id
      def destroy
        return unless authorize_action!('deals', 'delete')

        Deals::Deletion.new(@deal).destroy!
        head :no_content
      rescue Deals::Deletion::Blocked => e
        render json: { error: "This deal can't be deleted yet.", blockers: e.blockers }, status: :unprocessable_content
      end

      # GET /api/crm/deals/:id/deletion_check
      # What would stop this deal being deleted, so the page can say so before asking.
      def deletion_check
        return unless authorize_action!('deals', 'delete')

        render json: { blockers: Deals::Deletion.new(@deal).blockers }
      end

      # GET /api/crm/deals/:id/service_tickets
      def service_tickets
        return unless authorize_action!('service', 'read')
        
        # STRICT TENANT ISOLATION: Only show service tickets from the same company
        tickets = @deal.service_tickets.includes(:account, :contact, :vehicle)
        
        # Apply location filter if needed
        if Current.location_filtered?
          tickets = tickets.where(location_id: Current.location_id)
        end
        
        tickets = tickets.order(created_at: :desc)
        
        render json: {
          data: tickets.map { |ticket| serialize_service_ticket(ticket) }
        }
      end

      private

      # Same location rule as #create: the selector, else a location-limited user's
      # first location. Without one they could not see their own quick deal.
      def quick_start_location_id
        return Current.location_id if Current.location_id.present?

        permission_service.accessible_location_ids.first if current_user.uses_rbac? && !current_user.effective_admin?
      end

      # Trade and payments print on the contract. Once it is signed or out for
      # signature they change with the sheet, which says how; a save that leaves
      # them as they are is fine.
      def signed_terms_problem
        build = @deal.home_build
        problem = build && Agreements::DealSheetLock.edit_problem(build)
        return nil unless problem

        changed = deal_params.to_h.slice('trade_allowance', 'trade_payoff', 'down_payment', 'contract_down_payment', 'additional_payment')
                             .any? { |key, value| value.to_d != @deal[key].to_d }
        changed ? "#{problem} Trade and payments are on the contract: unlock the sheet to change them." : nil
      end

      def posted_deal = @deal

      # Sorting used to be client-side over the loaded page only, so on a
      # multi-page list the "sorted" order was really just the current 50 rows
      # rearranged. Whitelisted columns keep this injection-safe; anything
      # unrecognised falls back to newest-first rather than erroring.
      #
      # Owner and location sort by the name shown in the table, not the id —
      # ordering by owner_id would look arbitrary to anyone reading the column.
      SORTABLE_COLUMNS = {
        'name'              => 'LOWER(deals.name)',
        'value'             => 'deals.value',
        'stage'             => 'deals.stage',
        'probability'       => 'deals.probability',
        'expectedCloseDate' => 'deals.expected_close_date',
        'expected_close_date' => 'deals.expected_close_date',
        'customerName'      => 'LOWER(deals.customer_name)',
        'lastActivity'      => 'deals.last_activity_at',
        'last_activity_at'  => 'deals.last_activity_at',
        'createdAt'         => 'deals.created_at',
        'created_at'        => 'deals.created_at',
        'owner'             => 'LOWER(sort_owners.first_name), LOWER(sort_owners.last_name)',
        'location'          => 'LOWER(sort_locations.name)'
      }.freeze

      JOINED_SORTS = {
        'owner'    => 'LEFT JOIN users AS sort_owners ON sort_owners.id = deals.owner_id',
        'location' => 'LEFT JOIN locations AS sort_locations ON sort_locations.id = deals.location_id'
      }.freeze

      def apply_sort(scope)
        key    = params[:sort_by].to_s
        column = SORTABLE_COLUMNS[key]
        return scope.order(created_at: :desc) if column.blank?

        direction = params[:sort_dir].to_s.casecmp('desc').zero? ? 'DESC' : 'ASC'
        scope = scope.joins(JOINED_SORTS[key]) if JOINED_SORTS.key?(key)

        # NULLS LAST so empty owners/dates sink instead of leading the list, and
        # :id last so paging can't reshuffle rows that tie.
        ordered = column.split(', ').map { |c| "#{c} #{direction} NULLS LAST" }.join(', ')
        scope.order(Arel.sql(ordered)).order(:id)
      end

      # Company deals narrowed by RBAC location access + the active location
      # filter, WITHOUT the my/all owner scoping. Shared by #index and #owners
      # so the Owner dropdown only lists owners of deals the caller can see.
      def deals_in_location_scope
        base = if current_user.uses_rbac? && !current_user.effective_admin?
          location_ids = permission_service.accessible_location_ids
          location_ids.any? ? or_followed(@company.deals, @company.deals.where(location_id: location_ids)) : @company.deals
        else
          @company.deals
        end

        # One account's deals (its page) are listed whatever location the
        # selector is on: a buyer's deals at another lot are still theirs.
        # RBAC location access above still applies.
        return filter_deals_by_location(base) { |scope| scope } if params[:account_id].present?

        filter_deals_by_location(base) { |scope| scope.for_current_location }
      end

      # Shared location filtering for the deals list and its tile/metric actions
      # so they always agree. An explicit location_id param overrides the
      # X-Location-ID selector header:
      #   'all'  => no header narrowing (every location already in scope)
      #   <id>   => that single location, access-checked against RBAC + company
      #   absent => the action's legacy header behavior, supplied as a block
      def filter_deals_by_location(scope)
        location_param = params[:location_id].to_s
        return scope if location_param == 'all'

        if location_param.present?
          loc_id  = location_param.to_i
          allowed = current_user.effective_admin? ||
                    !current_user.uses_rbac? ||
                    permission_service.accessible_location_ids.include?(loc_id)
          return (allowed && @company.locations.exists?(id: loc_id)) ? scope.where(location_id: loc_id) : scope.none
        end

        block_given? ? yield(scope) : scope
      end

      def serialize_service_ticket(ticket)
        {
          id: ticket.id,
          ticketNumber: ticket.ticket_number,
          title: ticket.title,
          description: ticket.description,
          status: ticket.status,
          priority: ticket.priority,
          assignedTo: ticket.assigned_to,
          scheduledDate: ticket.scheduled_date&.iso8601,
          accountId: ticket.account_id,
          accountName: ticket.account&.name,
          contactId: ticket.contact_id,
          contactName: ticket.contact ? "#{ticket.contact.first_name} #{ticket.contact.last_name}".strip : nil,
          vehicleId: ticket.vehicle_id,
          vehicleName: ticket.vehicle&.display_name,
          dealId: ticket.deal_id,
          createdAt: ticket.created_at&.iso8601,
          updatedAt: ticket.updated_at&.iso8601
        }
      end

      def set_company_scope
        unless current_user
          Rails.logger.error "🚫 [DealsController] No authenticated user found"
          render json: { error: 'Authentication required' }, status: :unauthorized
          return
        end
        
        # Use current_company_id which respects X-Company-ID header for platform admins
        company_id = current_company_id
        
        unless company_id.present?
          Rails.logger.error "🚫 [DealsController] No company context available"
          render json: { error: 'No company context' }, status: :forbidden
          return
        end
        
        @company = ::Company.find_by(id: company_id)
        
        if @company.nil?
          Rails.logger.error "🚫 [DealsController] Company #{company_id} not found"
          render json: { error: 'Company not found' }, status: :not_found
          return
        end
        
        Rails.logger.info "✅ [DealsController] Company scope set: #{@company.name} (ID: #{@company.id})"
      end

      def set_deal
        # STRICT TENANT ISOLATION: Only access deals in same company
        # RBAC: Location-tier users only access their assigned locations
        @deal = if current_user.uses_rbac? && !current_user.effective_admin?  # Use RBAC-aware admin check
          location_ids = permission_service.accessible_location_ids
          if location_ids.any?
            or_followed(@company.deals, @company.deals.where(location_id: location_ids)).find(params[:id])
          else
            @company.deals.find(params[:id])
          end
        else
          @company.deals.find(params[:id])
        end
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Deal not found or access denied' }, status: :not_found
        return
      end

      def deal_params
        params.require(:deal).permit(
          :name, :account_id, :contact_id, :vehicle_id, :value, :stage, :probability,
          # Co-applicant link. Settable after conversion via the Applicants card
          # picker; Deal#co_applicant_contact_is_valid enforces same-company,
          # same-account, and not-the-primary. Blank clears it.
          :co_applicant_contact_id,
          :expected_close_date, :actual_close_date, :user_id, :assigned_to,
          :territory_id, :lead_source, :description, :notes,
          :win_reason, :loss_reason, :competitor,
          :customer_name, :source_id, :owner_id, :primary_salesperson_id, :delivery_date,
          # Economics fields
          # NOTE: selling_price and unit_cost are DERIVED, not input (Phase 2B).
          # selling_price mirrors the home line item's price (Deal#mirror_selling_price_from_home_line);
          # unit_cost is a passive mirror of the home cost (Deal#sync_vehicle_pricing).
          # Permitting them would let the client overwrite the source of truth.
          :pack_amount,
          :trade_allowance, :trade_payoff,
          :finance_reserve, :product_margin,
          :accessories_total, :doc_fee,
          :delivery_fee, :setup_fee, :skirting_fee,
          # Deposit (a.k.a. down payment): the up-front cash the buyer puts
          # toward the purchase. Reports read this column ("Deposit" in
          # Sales GP and Inventory reports).
          :down_payment, :down_payment_due_date,
          # The down payment written on the contract (Form 500). Not the deposit above.
          :contract_down_payment,
          # Lender: lender_id references the managed list and denormalizes to lender_name
          # (see Deal#denormalize_lender_name); lender_name still accepted as a free string.
          :lender_id, :lender_name, :payment_type,
          :deal_type, :vertical, :quantity,
          # Commission plan, and this deal's own split between two salespeople
          :commission_plan_id, :commission_split_primary_pct,
          # Deal Participants (for commission calculation)
          :sales_manager_id, :finance_manager_id, :desk_manager_id, :secondary_salesperson_id,
          # Addresses (billing + delivery)
          :billing_street, :billing_city, :billing_state, :billing_zip, :billing_country,
          :delivery_street, :delivery_city, :delivery_state, :delivery_zip, :delivery_country,
          # The buyer's county, for county tax (E119); where the buyer takes the
          # home and the homesite's county (the Deliver to block)
          :tax_county, :delivery_point, :site_county,
          # A modular home the dealer installs: its own tax rate (Tax::DealTax.type_rate)
          :modular_installed,
          # Custom fields (JSONB column - merged in update action, never replaced)
          custom_field_values: {}
          # NOTE: company_id is intentionally excluded - it should never change after creation
          # It's set via @company.deals.build and must remain immutable
        )
      end

      def current_user_id
        # This should be set by your authentication system
        # For now, returning nil - you'll need to implement this based on your auth
        current_user&.id
      end

      # Build the raw add-on item list from this deal's line items, for MaxAdvanceSurfacing
      # to resolve (-> calculator adds + display list). Both the deal's Max Advance caps and
      # the deal worksheet use the SAME resolution as the inventory worksheet, so they stay
      # consistent.
      #
      # A deal's add-ons can arrive two ways:
      #   1. Standard-item lines tagged `allowance:<id>` in notes (exact id match)
      #   2. Lines applied from an inventory PACKAGE (source:package) whose name matches a
      #      CompanyAllowanceDefault (e.g. "Air Conditioner", "Steps & Decks") — name match
      # resolve_items tries the id first, then the name; non-allowance items (Porch, custom)
      # are returned in the display list but excluded from adds (flag-don't-guess).
      #
      # The home line (notes include 'category:home' / 'source:home') is excluded — it's the
      # base, not an add-on.
      def deal_addon_items_for(deal)
        deal.deal_products.filter_map do |dp|
          notes = dp.notes.to_s
          next if notes.include?('category:home') || notes.include?('source:home')

          allowance_id = notes[/allowance:(\d+)/, 1]
          {
            name: dp.product_name.to_s,
            price: dp.unit_price.to_f,
            qty: dp.quantity.to_i.positive? ? dp.quantity.to_i : 1,
            allowance_default_id: allowance_id.presence&.to_i
          }
        end
      end

      # Parse client-sent CURRENT line items (live, possibly unsaved) for a Max Advance preview.
      # Returns [home_price, addon_items] where addon_items match the resolve_items shape. The
      # home line (category:'home') becomes the base price; every other line is an add-on
      # candidate (resolve_items decides which are allowance-backed). This lets the deal form
      # reflect a just-added home + its packages WITHOUT a save. Read-only: nothing is written.
      #
      # Each item: { name:, price:, qty:, category:, allowanceDefaultId? }.
      def items_from_params(items)
        list = items.respond_to?(:values) && !items.is_a?(Array) ? items.values : Array(items)
        home_price = 0.0
        addons = []
        list.each do |raw|
          it = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
          it = it.with_indifferent_access if it.respond_to?(:with_indifferent_access)
          name  = it[:name].to_s
          price = it[:price].to_f
          qty   = it[:qty].to_i.positive? ? it[:qty].to_i : 1
          cat   = it[:category].to_s
          if cat == 'home'
            home_price += price * qty
            next
          end
          addons << {
            name: name,
            price: price,
            qty: qty,
            allowance_default_id: it[:allowanceDefaultId].presence&.to_i
          }
        end
        [home_price, addons]
      end

      def deal_sheet_json(deal)
        live = deal.home_build
        return nil unless live

        { liveVersionId: live.id, liveVersionNumber: live.version_number, liveVersionName: live.version_name,
          versionCount: deal.home_builds.count }
      end

      def deal_json(deal, detailed: false)
        # Check if user has permission to view cost details
        can_view_costs = current_user&.has_permission?('deals', 'read', scope: 'view_cost_details') || false
        
        base = {
          id: deal.id,
          dealNumber: deal.deal_number,
          name: deal.name,
          accountId: deal.account_id,
          accountName: deal.account&.name,
          contactId: deal.contact_id,
          contactName: deal.contact ? "#{deal.contact.first_name} #{deal.contact.last_name}".strip : nil,
          contactEmail: deal.contact&.email,
          contactPhone: deal.contact&.phone,
          # Co-applicant / co-borrower. Derived from the linked Contact rather
          # than stored on the deal, so edits to the contact show here with no
          # sync step. contactId is included so the UI can deep-link into that
          # contact's Communication tab.
          coApplicantContactId: deal.co_applicant_contact_id,
          coApplicantName: deal.co_applicant_contact ?
            "#{deal.co_applicant_contact.first_name} #{deal.co_applicant_contact.last_name}".strip : nil,
          coApplicantEmail: deal.co_applicant_contact&.email,
          coApplicantPhone: deal.co_applicant_contact&.phone,
          vehicleId: deal.vehicle_id,
          vehicleName: deal.vehicle&.display_name,
          vehicleInventoryId: deal.vehicle&.inventory_id,
          customerName: deal.customer_display_name,
          value: deal.calculated_value,  # Calculated: selling_price + deal_products total
          stage: deal.stage,
          probability: deal.probability,
          expectedCloseDate: deal.expected_close_date&.iso8601,
          actualCloseDate: deal.actual_close_date&.iso8601,
          deliveryDate: deal.delivery_date&.iso8601,
          userId: deal.user_id,
          userName: deal.user&.name,
          ownerId: deal.owner_id,
          owner: deal.owner ? { id: deal.owner.id, name: deal.owner.name, email: deal.owner.email } : nil,
          followers: deal.followers_json,
          primarySalespersonId: deal.primary_salesperson_id,
          
          # Deal Participants (for commission calculation)
          salesManagerId: deal.sales_manager_id,
          financeManagerId: deal.finance_manager_id,
          deskManagerId: deal.desk_manager_id,
          secondarySalespersonId: deal.secondary_salesperson_id,
          
          assignedTo: deal.assigned_to,
          territoryId: deal.territory_id,
          territoryName: deal.territory&.name,
          locationId: deal.location_id,
          locationName: deal.location&.name,
          leadSource: deal.lead_source,
          sourceId: deal.source_id,
          sourceName: deal.source&.name,
          description: deal.description,
          notes: deal.notes,
          wonAt: deal.won_at&.iso8601,
          lostAt: deal.lost_at&.iso8601,
          winReason: deal.win_reason,
          lossReason: deal.loss_reason,
          competitor: deal.competitor,
          customFieldValues: deal.custom_field_values || {},
          createdAt: deal.created_at&.iso8601,
          updatedAt: deal.updated_at&.iso8601,
          # Most recent activity timestamp on the deal — bumped by the
          # DealActivity callback whenever a call/email/task/etc. is logged,
          # and by Note when a quick-log note is added. Powers the Last
          # Activity column on the deals list & kanban.
          lastActivityAt: deal.last_activity_at&.iso8601,
          
          # Public economics fields (everyone can see)
          sellingPrice: deal.selling_price,
          tradeAllowance: deal.trade_allowance,
          tradePayoff: deal.trade_payoff,
          accessoriesTotal: deal.accessories_total,
          docFee: deal.doc_fee,
          deliveryFee: deal.delivery_fee,
          setupFee: deal.setup_fee,
          skirtingFee: deal.skirting_fee,
          # Deposit (persisted as `down_payment`; UI labels it "Deposit").
          # Reports also read `down_payment` — this is the single source of truth.
          downPayment: deal.down_payment,
          downPaymentDueDate: deal.down_payment_due_date&.iso8601,
          contractDownPayment: deal.contract_down_payment,
          dealType: deal.deal_type,
          vertical: deal.vertical,
          quantity: deal.quantity,
          
          # Addresses
          billingStreet: deal.billing_street,
          billingCity: deal.billing_city,
          billingState: deal.billing_state,
          billingZip: deal.billing_zip,
          billingCountry: deal.billing_country,
          deliveryStreet: deal.delivery_street,
          deliveryCity: deal.delivery_city,
          deliveryState: deal.delivery_state,
          deliveryZip: deal.delivery_zip,
          deliveryCountry: deal.delivery_country,
          deliveryPoint: deal.try(:delivery_point),
          siteCounty: deal.site_county_picked,
          taxCounty: deal.tax_county,
          
          # Commission plan info
          commissionPlanId: deal.commission_plan_id,
          commissionPlanName: deal.commission_plan&.name,

          # Lender (managed list). Returned so the deal form / Max Advance bar re-hydrate the
          # saved lender on reload — without these the picker shows blank even though lender_id
          # is persisted.
          lenderId: deal.lender_id,
          lenderName: deal.lender_name,
          paymentType: deal.payment_type,

          # GL / approval status (public flags — not cost data). gl_posted is set when the
          # deal is approved + posted to the GL from the Deal Approvals queue; the FE shows an
          # "Approved by Mgr" badge with the timestamp. commission_posted mirrors the second
          # accounting gate.
          glPosted: deal.gl_posted || false,
          glPostedAt: deal.gl_posted_at&.iso8601,
          # The invoice approval made for the deal. Record Payment on the deal
          # page needs it and never appeared without it.
          dealInvoiceId: deal.deal_invoice_id,
          commissionPosted: deal.commission_posted || false,
          commissionPostedAt: deal.commission_posted_at&.iso8601
        }
        
        # Private economics fields (finance only)
        if can_view_costs
          base.merge!({
            unitCost: deal.unit_cost,
            packAmount: deal.pack_amount,
            financeReserve: deal.finance_reserve,
            productMargin: deal.product_margin,
            
            # Calculated grosses (also finance only)
            frontGross: deal.front_gross,
            backGross: deal.back_gross,
            totalGross: deal.total_gross,
            commissionableFrontGross: deal.commissionable_front_gross,
            effectivePackAmount: deal.effective_pack_amount
          })
        end
        
        if detailed
          products_array = []
          
          # LEGACY FALLBACK ONLY (Phase 2B): the home is a real line item now. Inject
          # the synthetic 'primary-vehicle' line solely for genuinely legacy deals that
          # have NO line items AND NO home line — so their home price still renders.
          # Deals with a home line list it as a real deal_product below; no injection.
          if deal.deal_products.empty? && !deal.has_home_line_item? &&
             deal.selling_price.present? && deal.selling_price > 0
            products_array << {
              id: 'primary-vehicle',
              productId: deal.vehicle_id,
              productName: deal.vehicle_display_name || 'Primary Vehicle',
              productSku: deal.vehicle&.inventory_id,
              quantity: deal.quantity || 1,
              unitPrice: deal.selling_price,
              discount: 0,
              tax: 0,
              total: deal.selling_price,
              notes: 'Primary vehicle from deal'
            }
          end
          
          # Add all deal_products
          products_array.concat(deal.deal_products.map { |dp| deal_product_json(dp) })
          
          base.merge!(
            products: products_array,
            # Closed won with a price and no home cost: approval will refuse to post it,
            # so the deal page warns the rep. A flag, not cost data.
            costMissing: deal.stage_is_won? && !deal.gl_posted &&
              Accounting::DealAccountingService.new(deal).missing_cost_problem.present?,
            stageHistory: deal.deal_stage_histories.order(created_at: :desc).limit(10).map { |sh| stage_history_json(sh) },
            # The deal sheet version the deal's numbers come from, for the LIVE badge.
            dealSheet: deal_sheet_json(deal),
            # Purchase orders for this deal: the home order shows at the top of the deal.
            purchaseOrders: deal.purchase_orders.where(is_deleted: [false, nil]).order(:created_at).map { |po|
              { id: po.id, poNumber: po.po_number, kind: po.kind, status: po.status, total: po.total_amount.to_f,
                supplier: po.manufacturer&.name || po.supplier&.name, emailedAt: po.emailed_at&.iso8601,
                sentAt: po.sent_at&.iso8601, expectedDeliveryDate: po.expected_delivery_date&.iso8601,
                receivedDate: po.received_date&.iso8601 }
            }
          )
        end
        
        base
      end

      def deal_product_json(dp)
        {
          id: dp.id,
          productId: dp.product_id,
          productName: dp.product_name,
          productSku: dp.product_sku,
          quantity: dp.quantity,
          unitPrice: dp.unit_price,
          discount: dp.discount,
          discountType: dp.discount_type,
          tax: dp.tax,
          total: dp.total,
          notes: dp.notes
        }
      end

      def stage_history_json(sh)
        {
          id: sh.id,
          stage: sh.stage,
          stageName: @company.pipeline_stage_name(sh.stage),
          previousStage: sh.previous_stage,
          previousStageName: @company.pipeline_stage_name(sh.previous_stage),
          changedById: sh.changed_by_id,
          changedByName: sh.changed_by&.name,
          duration: sh.duration,
          notes: sh.notes,
          createdAt: sh.created_at&.iso8601
        }
      end
    end
  end
end

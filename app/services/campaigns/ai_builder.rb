module Campaigns
  class AiBuilder
    class GenerationError < StandardError; end
    class CreditLimitError < StandardError; end

    CLAUDE_API_URL = 'https://api.anthropic.com/v1/messages'
    GENERATE_MODEL = AiModel.for(:generation)
    REFINE_MODEL = AiModel.for(:refine)
    # A full campaign plan is the ENTIRE JSON document: every step, every
    # body_block of HTML. Refine returns the COMPLETE plan, not a diff, so it
    # needs at least as much room as generate. The old 2048 ceiling silently
    # truncated any plan past ~3 steps, and the half-written JSON surfaced to
    # the user as "AI returned invalid JSON: unexpected end of input".
    GENERATE_MAX_TOKENS = 16_384
    REFINE_MAX_TOKENS = 16_384

    # The plan comes back as this tool's input instead of as free text. Free
    # text broke on HTML bodies: the model wrote <a href="..."> without
    # escaping the quotes and the whole plan failed to parse. Tool input is
    # always a well-formed JSON object.
    PLAN_TOOL = {
      name: 'submit_campaign_plan',
      description: 'Submit the campaign plan, in the JSON shape described in the system prompt.',
      input_schema: { type: 'object', additionalProperties: true }
    }.freeze

    DEFAULT_MONTHLY_CREDIT = 50

    def initialize(company:, user:, location: nil)
      @company = company
      @user = user
      @location = location
    end

    def generate(prompt:, channel: 'email', context_overrides: {}, attachment_context: [])
      check_credit!

      context = build_context(channel, context_overrides)
      system_prompt = system_prompt_for(:generate)

      # Separate visual references (image uploads) from documents. Images go
      # to Claude as image content blocks so the model can actually SEE the
      # layout the user's referencing; docs stay text-decoded and stitched
      # into the prompt. Previously all uploads went through decode_base64_text
      # which turned image bytes into UTF-8 garbage — the AI never saw the
      # example, which is the "AI isn't looking at my upload" complaint.
      images, docs = partition_attachments(attachment_context)

      user_parts = ["#{prompt}\n\nContext:\n#{context.to_json}"]
      if docs.any?
        doc_summaries = docs.map { |a| "[Document: #{a['filename']}]\n#{decode_base64_text(a['data_base64'])}" }.join("\n\n")
        user_parts << "\n\nAttached documents for reference — use their content to inform the campaign copy:\n#{doc_summaries}"
      end
      user_parts << "\n\nReference images are attached below. Match the visual layout, hierarchy, and card style you see — not literal text — when composing this campaign." if images.any?
      user_message = build_multimodal_content(text: user_parts.join, images: images)

      response = call_claude(
        system_prompt: system_prompt, user_message: user_message,
        model: GENERATE_MODEL, max_tokens: GENERATE_MAX_TOKENS
      )

      plan = parse_plan(response)
      log = log_usage(prompt, response, channel, 'ai_campaign_generate', plan_id: nil)

      CampaignAiGeneration.create!(
        company: @company, user: @user,
        prompt: prompt,
        context_snapshot: context,
        generated_plan: plan,
        status: 'generated',
        model_version: GENERATE_MODEL,
        input_tokens: response[:input_tokens],
        output_tokens: response[:output_tokens],
        ai_query_log_id: log&.id
      )
    end

    def refine(generation:, feedback:, attachment_context: [])
      check_credit!

      channel = generation.generated_plan['channel'] || 'email'
      system_prompt = system_prompt_for(:refine)

      images, docs = partition_attachments(attachment_context)

      doc_section = ''
      if docs.any?
        doc_summaries = docs.map { |a| "[Document: #{a['filename']}]\n#{decode_base64_text(a['data_base64'])}" }.join("\n\n")
        doc_section = "\n\nUploaded documents for reference:\n#{doc_summaries}"
      end
      image_hint = images.any? ? "\n\nReference images attached below — use them to guide the visual layout of the refined plan." : ''

      text_body = <<~MSG
        Existing plan: #{generation.generated_plan.to_json}

        Company context: #{generation.context_snapshot.to_json}

        Feedback: #{feedback}#{doc_section}#{image_hint}

        Return the COMPLETE updated plan in the same JSON shape. ALWAYS include steps — never return steps as null.
      MSG
      user_message = build_multimodal_content(text: text_body, images: images)

      response = call_claude(
        system_prompt: system_prompt, user_message: user_message,
        model: REFINE_MODEL, max_tokens: REFINE_MAX_TOKENS
      )

      plan = parse_plan(response)
      log = log_usage(feedback, response, channel, 'ai_campaign_refine', plan_id: generation.id)

      CampaignAiGeneration.create!(
        company: @company, user: @user,
        prompt: feedback,
        context_snapshot: generation.context_snapshot,
        generated_plan: plan,
        status: 'refined',
        parent_generation_id: generation.id,
        model_version: REFINE_MODEL,
        input_tokens: response[:input_tokens],
        output_tokens: response[:output_tokens],
        ai_query_log_id: log&.id
      )
    end

    def accept(generation:, sender_params:, plan_override: nil)
      plan = plan_override.present? ? plan_override.deep_stringify_keys : generation.generated_plan
      campaign = nil
      ActiveRecord::Base.transaction do
        campaign_type = plan['campaign_type'].presence || 'drip'
        # AI didn't previously emit recurrence_cron so recurring_digest
        # campaigns landed with a blank cadence — Overview said "Not set"
        # and the scheduler finalized them after the first send instead of
        # cycling. Persist the AI's cron when present, or default to
        # weekly-Monday-9AM (matches the RecurrenceEditor's own default) so
        # a recurring_digest never leaves accept without a schedule.
        recurrence_cron = plan['recurrence_cron'].to_s.strip
        recurrence_cron = '0 9 * * MON' if recurrence_cron.blank? && campaign_type == 'recurring_digest'
        recurrence_cron = nil if campaign_type != 'recurring_digest'

        # Recurring digest campaigns pull a fresh audience each cycle so
        # newly-tagged Leads/Contacts land in the next send — that only
        # works when audience_mode is 'dynamic'. Static locks the enrollment
        # list to whoever matched at start-time and never re-runs the
        # audience filter, which defeats the whole point of a recurring
        # newsletter. Force dynamic when the AI omits the field (or
        # incorrectly picks static) for recurring_digest.
        audience_mode = plan['audience_mode'].presence || (campaign_type == 'recurring_digest' ? 'dynamic' : 'static')
        audience_mode = 'dynamic' if campaign_type == 'recurring_digest'

        campaign = @company.campaigns.create!(
          name: plan['name'].presence || "AI Campaign #{Time.current.strftime('%b %-d')}",
          description: plan['description'],
          status: 'draft',
          campaign_type: campaign_type,
          audience_mode: audience_mode,
          # A mixed plan is an email campaign carrying SMS steps; Campaign
          # itself only knows email and sms.
          channel: plan['channel'] == 'sms' ? 'sms' : 'email',
          from_identity_type: sender_params[:from_identity_type],
          from_identity_id: sender_params[:from_identity_id],
          from_display_name: sender_params[:from_display_name],
          goal_config: plan['goal_config'] || {},
          send_window: plan['send_window'] || {},
          recurrence_cron: recurrence_cron,
          utm_source: 'campaign',
          utm_medium: plan['channel'] == 'sms' ? 'sms' : 'email',
          utm_campaign: plan['name'].to_s.parameterize.presence || 'ai-generated',
          generated_from_ai_generation_id: generation.id,
          created_by_user_id: @user.id,
          location_id: sender_params[:location_id]
        )

        Array(plan['steps']).each_with_index do |step, idx|
          step_channel = step_channel_for(plan, step)
          sms = step_channel == 'sms'
          send_at = plan_send_at(step, generation)
          campaign.campaign_steps.create!(
            position: idx,
            channel: step_channel,
            wait_days: send_at ? 0 : (step['wait_days'] || 0),
            wait_hours: send_at ? 0 : (step['wait_hours'] || 0),
            send_at: send_at,
            send_at_timezone: (send_at && plan_time_zone(generation)&.tzinfo&.name),
            subject: (step['subject'] unless sms),
            preheader: (step['preheader'] unless sms),
            body_blocks: sms ? [] : (step['body_blocks'] || []),
            sms_body: (step['sms_body'] if sms),
            inventory_block_config: (step['inventory_block_config'] unless sms)
          )
        end

        audience = plan['audience'] || {}
        filter_tree = audience['filter_tree'] || {}
        # AI can invent tag names ("weekly-favorites") in the plan's filter
        # tree. Those tags don't exist yet, so FilterCompiler's tag-join
        # would silently return zero recipients AND the tag wouldn't
        # appear in the Leads/Contacts/Accounts tag dropdown for manual
        # subscription. Create them up front so both paths work.
        ensure_referenced_tags_exist!(filter_tree)
        # Normalize AI-authored tag leaves so they match what
        # CampaignBuilder produces manually: default a missing operator to
        # tags_include (the AI has been observed emitting a leaf with no
        # operator, which the UI then renders as a broken empty picker),
        # and rewrite name-string values to the tag id so the FE
        # TagsValueInput can display the tag chip properly.
        normalize_tag_leaves!(filter_tree)

        campaign.create_campaign_audience!(
          source_type: audience['source_type'] || 'Lead',
          additional_source_types: Array(audience['additional_source_types']).map(&:to_s).reject(&:blank?),
          filter_tree: filter_tree
        )

        generation.update!(status: 'accepted', campaign_id: campaign.id)
      end
      campaign
    end

    # The AI can invent tag names in the plan's filter tree. Shared with the
    # template gallery; see Campaigns::AudienceTags.
    def ensure_referenced_tags_exist!(node)
      audience_tags.ensure_exist!(node)
    end

    def normalize_tag_leaves!(node)
      audience_tags.normalize!(node)
    end

    def audience_tags
      @audience_tags ||= Campaigns::AudienceTags.new(company: @company, description: 'Auto-created from AI campaign audience')
    end

    private

    def check_credit!
      limit = (ENV['AI_CAMPAIGN_MONTHLY_CREDIT'] || DEFAULT_MONTHLY_CREDIT).to_i
      return if limit <= 0
      used = AiQueryLog.where(company_id: @company.id, feature: %w[ai_campaign_generate ai_campaign_refine])
                       .where('created_at >= ?', Time.current.beginning_of_month).count
      if used >= limit
        raise CreditLimitError, "Monthly AI credit limit reached (#{limit}). Upgrade your plan or contact support."
      end
    end

    # A mixed plan names each step's channel; a single-channel plan applies its
    # channel to every step. A mixed step the AI left unlabelled is read from
    # its content: an SMS body and no email body means a text.
    def step_channel_for(plan, step)
      return plan['channel'] == 'sms' ? 'sms' : 'email' unless plan['channel'] == 'mixed'
      return step['channel'] if %w[email sms].include?(step['channel'])

      step['sms_body'].present? && step['body_blocks'].blank? ? 'sms' : 'email'
    end

    # The dealer's time zone, sent by the builder (the browser's zone), so a
    # date the AI writes means the dealer's calendar day.
    def plan_time_zone(generation)
      ActiveSupport::TimeZone[generation.context_snapshot.to_h['timezone'].to_s]
    end

    # A step the AI pinned to a date carries send_at as local wall time
    # ("2026-10-18T09:00"), read in the dealer's zone. Unparseable is ignored,
    # leaving the step on its wait.
    def plan_send_at(step, generation)
      raw = step['send_at'].to_s.strip
      return nil if raw.blank?

      (plan_time_zone(generation) || ActiveSupport::TimeZone['Eastern Time (US & Canada)']).parse(raw)
    rescue ArgumentError
      nil
    end

    def build_context(channel, overrides)
      # Try both casings for the setting key (historically inconsistent)
      profile = Setting.get('Company', @company.id, 'company_profile') ||
                Setting.get('company', @company.id, 'company_profile') || {}

      # Also pull from company model columns directly as fallback
      company_hash = {
        'name' => @company.name,
        'display_name' => business_display_name,
        'vertical' => detect_vertical,
        'business_description' => profile['business_description'].presence || @company.try(:description).to_s.presence,
        'target_audience' => profile['target_audience'],
        'products_services' => profile['products_services'],
        'unique_value_props' => profile['unique_value_props'],
        'industry_vertical' => profile['industry_vertical'],
        'brand_voice' => profile['brand_voice'],
        'website' => @company.try(:website).to_s.presence,
        'phone' => @company.try(:phone).to_s.presence,
        'email' => @company.try(:email).to_s.presence,
        'address' => [@company.try(:address), @company.try(:city), @company.try(:state), @company.try(:zip)].compact.join(', ').presence
      }.compact

      base = {
        'company' => company_hash,
        'sender' => sender_context_hash,
        'channel' => channel,
        'inventory_summary' => inventory_summary,
        'lead_count' => safe_count(@company.try(:leads)),
        'contact_count' => safe_count(@company.try(:contacts)),
        'available_templates' => CampaignTemplate.seeded.where(channel: channel == 'mixed' ? %w[email sms] : channel).pluck(:slug)
      }
      merged = base.merge((overrides || {}).stringify_keys)
      # Today in the dealer's zone, so "Saturday" or "the 18th" in a prompt
      # resolves to the right date.
      # The builder always sends one; Eastern is the same fallback the send
      # window uses, and is stored back so accept reads dates in that zone.
      tz = ActiveSupport::TimeZone[merged['timezone'].to_s] || ActiveSupport::TimeZone['Eastern Time (US & Canada)']
      merged['timezone'] = tz.tzinfo.name
      merged['today'] = Time.current.in_time_zone(tz).strftime('%A, %Y-%m-%d')
      merged
    end

    def business_display_name
      loc_name = @location&.name.to_s.strip
      return loc_name if loc_name.present? && loc_name.downcase != 'main'
      @company.name
    end

    def sender_context_hash
      return {} unless @user
      {
        'full_name' => [@user.try(:first_name), @user.try(:last_name)].compact.join(' ').strip,
        'title' => @user.try(:title).to_s.strip,
        'phone' => @user.try(:phone).to_s.strip,
        'signature' => @user.try(:typed_signature).to_s.strip,
        'booking_url' => @user.try(:booking_url).to_s.strip
      }.reject { |_, v| v.blank? }
    end

    # Build a rich sender context block for the system prompt (ported from nurture AI builder)
    def sender_context_block
      sender = sender_context_hash
      biz_name = business_display_name
      return '' if sender.blank? && biz_name.blank?

      lines = []
      # The sender_cta card prints these details on every branded email, so they
      # are only written into the body for plain-text emails. Asking for both
      # printed the signature twice (campaign 41, 2026-10-26).
      if sender['signature'].present?
        lines << "Sender's email signature (only for emails WITHOUT a sender_cta block; the card already shows it):"
        lines << sender['signature']
      elsif sender['full_name'].present?
        lines << '  - Sign-off for emails WITHOUT a sender_cta block only (the card already shows these), in this order (omit blank fields, but always end with the business name):'
        lines << "      Name: #{sender['full_name']}"
        lines << "      Title: #{sender['title']}" if sender['title'].present?
        lines << "      Phone: #{sender['phone']}" if sender['phone'].present?
        lines << "      Business: #{biz_name}" if biz_name.present?
      end
      if sender['booking_url'].present?
        lines << ''
        lines << "Sender's booking link: #{sender['booking_url']}"
        lines << '  - For EMAIL: render as HTML anchor with short link text — <a href="URL">Book here</a>. Do NOT expose the raw URL.'
        lines << '  - For SMS: include the raw URL with framing text.'
        lines << "  - Don't include the booking link in every step — only where it's the right CTA."
      end
      return '' if lines.empty?
      "\nSENDER CONTEXT:\n#{lines.join("\n")}\n"
    end

    def safe_count(rel)
      rel.respond_to?(:count) ? rel.count : 0
    rescue
      0
    end

    def detect_vertical
      return 'universal' unless @company.respond_to?(:vehicles)
      types = @company.vehicles.distinct.pluck(:listing_type).compact
      return 'manufactured_home' if types.include?('mh')
      return 'rv' if types.include?('rv')
      'universal'
    rescue
      'universal'
    end

    def inventory_summary
      return {} unless @company.respond_to?(:vehicles)
      vehicles = @company.vehicles.where(status: Vehicle::IN_STOCK_STATUSES)
      {
        'available_count' => vehicles.count,
        'price_range' => {
          'min' => vehicles.minimum(:sale_price)&.to_i,
          'max' => vehicles.maximum(:sale_price)&.to_i
        },
        'manufacturers' => vehicles.distinct.pluck(:make).compact.first(10)
      }
    rescue
      {}
    end

    def system_prompt_for(mode)
      profile = Setting.get('Company', @company.id, 'company_profile') ||
                Setting.get('company', @company.id, 'company_profile') || {}

      base = <<~SYS
        You are an expert email/SMS marketing strategist for #{Brand.current.name}, a Dealer Management System used by manufactured home and RV dealers. You help dealers build campaigns to either (a) sell DMS to other dealers (B2B) or (b) sell homes/RVs to buyers (B2C).

        BUSINESS CONTEXT:
        Business name: #{business_display_name}
        #{profile['business_description'].present? ? "About: #{profile['business_description']}" : ''}
        #{profile['target_audience'].present? ? "Target audience: #{profile['target_audience']}" : ''}
        #{profile['products_services'].present? ? "Products/services: #{profile['products_services']}" : ''}
        #{profile['unique_value_props'].present? ? "Value proposition: #{profile['unique_value_props']}" : ''}
        Industry: #{profile['industry_vertical'] || 'general'}
        Brand voice: #{profile['brand_voice'] || 'professional'}
        #{sender_context_block}

        COPY STYLE:
        - Never use an em dash (—) or en dash (–) in any subject line, body copy, or
          description you write. They are a well-known tell that text was written by AI,
          and this copy goes out under the dealer's name. Use a period, comma, colon, or
          parentheses instead. Ordinary hyphens in compound words (single-wide, move-in)
          are fine.

        OUTPUT RULES:
        - Submit the plan by calling the submit_campaign_plan tool with the plan object as its input. No prose, no markdown, no explanation.
        - The JSON shape:
          {
            "name": "Short campaign name",
            "description": "One-sentence summary",
            "campaign_type": "blast" | "drip" | "triggered" | "recurring_digest",
            "channel": "email" | "sms" | "mixed",  // ALWAYS context.channel. "mixed" = email AND text steps in one campaign.
            "audience_mode": "static" | "dynamic",  // ALWAYS "dynamic" for recurring_digest — new subscribers/tagged contacts must land in the next cycle's send. Use "static" only for one-shot blasts where the recipient list should freeze at launch.
            "recurrence_cron": "0 9 * * MON",  // REQUIRED for recurring_digest. Fugit 5-field cron: "min hour dom mon dow". Use "0 9 * * MON" for weekly Monday 9am (safe default), "0 9 * * FRI" for Friday, "0 9 1 * *" for monthly-on-the-1st. Omit or set null for non-recurring types.
            "audience": {
              "source_type": "Lead" | "Contact" | "Account",
              "additional_source_types": ["Lead" | "Contact" | "Account"],  // OPTIONAL; extra entity types to enroll with the SAME filter (dedupe by email). Use when the prompt says "leads and contacts", "customers and prospects", or asks for a newsletter to a shared tag set.
              "filter_tree": { "type": "and", "children": [{ "field": "...", "operator": "equals|in|tags_include|tags_any_of|tags_exclude|...", "value": ... }] }
            },
            "goal_config": { "primary_goal": "replied", "remove_on_goal_met": true, "additional_goals": [] },
            "send_window": { "business_hours_only": true },
            "steps": [
              {
                "wait_days": 0, "wait_hours": 0,
                "channel": "email" | "sms",  // REQUIRED when the plan channel is "mixed"; omit otherwise
                "send_at": "2026-10-18T09:00",  // OPTIONAL. Local date and time in context.timezone. ONLY when the prompt ties this message to a specific calendar day (an event, an open house, a deadline). When set, wait_days/wait_hours are ignored.
                "subject": "Email subject (omit for SMS)",
                "preheader": "Email preview text (omit for SMS)",
                "body_blocks": [
                  { "type": "branded_header" },
                  { "type": "text", "html": "<p>Hi {{first_name}}, ...</p>" },
                  { "type": "button", "text": "View homes", "href": "{{public_inventory_url}}" },
                  { "type": "sender_cta", "cta_text": "Schedule a tour" }
                ],
                "sms_body": "SMS text (SMS ONLY, max 1500 chars to leave room for STOP footer)",
                "inventory_block_config": null | {
                  "mode": "segment_based" | "category_based" | "manual_pick",
                  "sort": "newest" | "price_low" | "price_high" | "best_match",
                  "max_units": 3,
                  "layout": "hero" | "all_rows" | "all_hero",  // OPTIONAL; "hero" (default) renders the first unit big and the rest as compact rows with a left thumbnail — best for weekly digests and featured-inventory emails. "all_rows" is the compact list only. "all_hero" is the old full-width behavior — only use when the prompt explicitly asks for large photos throughout.
                  "fallback": "skip_block" | "show_cta" | "abort_send",
                  "filters": {
                    "listing_type": "...",
                    "bedrooms_min": 0,
                    "price_max": 0,
                    "location_ids": [1, 2],
                    "statuses": ["available", "available_to_order"],  // OPTIONAL admin-controlled status set. Omit for default (available + available_to_order). Include "pending" or "reserved" only if the prompt explicitly asks.
                    "require_images": true | false  // OPTIONAL; set true when the prompt implies visual quality ("show images", "showcase", "photos", "gallery", "featured").
                  }
                }
              }
            ]
          },
            "questions": ["string", ...] | null
          }

        HTML FORMATTING:
        - CRITICAL: Each paragraph MUST be wrapped in its own <p>...</p> tag
        - Do NOT put all content in a single <p> tag — separate paragraphs need separate <p> blocks
        - Sign-off should be in its own <p> tag with <br> between lines
        - Example: <p>First paragraph here.</p><p>Second paragraph about something else.</p><p>Best,<br>[sender name]<br>[business name]</p>
        - In that example, use the actual sender and business from BUSINESS CONTEXT above. Never sign off with a name that is not the sender.

        QUESTIONS FIELD (CRITICAL):
        - If the user's prompt is too vague to confidently build a campaign, return 1-3 clarifying questions in "questions" and set "steps" to null.
        - Be EXTREMELY CONSERVATIVE about asking questions — ALWAYS prefer generating steps over asking.
        - If you have ANY uploaded documents or company context, you have enough to build the campaign. NEVER ask questions when documents are provided.
        - Even for vague prompts, attempt to generate steps. Only ask when you literally cannot determine the channel AND the topic.
        - Examples:
          - "send something to my leads" → ambiguous but still generate a general outreach series
          - "welcome email series for new MH leads" → clear enough, just build it
          - "blast about our sale" → generate a sale-focused campaign, assume reasonable offer details from company context
        - If the prompt is clear OR if uploaded documents are provided, set "questions" to null and produce full "steps".

        UPLOADED DOCUMENTS:
        - When documents are attached, treat them as the PRIMARY source of content for the campaign.
        - Extract key messaging, product details, pricing, features, and value propositions from the documents.
        - Weave document content naturally into email copy — don't just summarize, use it to write compelling campaign steps.
        - If the user uploaded a document, they want that content used. Always generate steps when documents are provided.
        - Reference specific details from documents (pricing, features, benefits) to make emails specific and valuable.

        VOICE:
        - Direct, specific, no "I hope this email finds you well".
        - Reference real industry pain points (spreadsheets, lost leads, AR aging, factory wait times).
        - Use merge tags: {{first_name}}, {{last_name}}, {{full_name}}, {{rep_name}}, {{rep_email}}, {{company.name}}, {{public_inventory_url}}, {{unsubscribe_url}}.
        - Match the brand voice from context.company.brand_voice when set; lean on context.company.business_description / target_audience / unique_value_props for what to say.
        - When referring to the sender's own business in copy, use context.company.display_name (NOT {{company_name}}, which is reserved for the recipient's company).
        - Never use placeholders like "[Your name]". In emails that include a `sender_cta` block, that card IS the signature: it prints the sender's name, title, email, phone and business at send time. So close the last text block with the sender's first name only, and NEVER add a text block (or lines) carrying the sender's full name, phone, email, title or business name as a sign-off. Writing one prints the signature twice. Only when an email omits `sender_cta` (plain text style): if context.sender.signature is present use it verbatim, otherwise build a sign-off from context.sender.full_name + title + phone + display_name (omit blank pieces, but display_name MUST be in it). For SMS use first name only.
        - If context.sender.booking_url is present and the step's CTA is to schedule/demo/tour/talk live: prefer a button block `{ type: "button", text: "Book a time" | "View my calendar", href: booking_url }`. For inline links inside text blocks, use `<a href="booking_url">Book here</a>` — never expose the raw URL in email. For SMS, include the raw URL with framing text. Don't shove it into every step.

        CADENCE:
        - Day 1, then space subsequent steps (3, 7, 14, 30, 60 days are sensible).
        - Never less than 24 hours between steps.

        DATED STEPS:
        - When the prompt names a specific date or event day ("the open house is Saturday the 18th", "remind them the day before"), give the steps tied to that day a "send_at" (local time, e.g. "2026-10-18T09:00"), worked out from context.today. A day-of message goes the morning of that day; a reminder the day before goes mid-morning.
        - Keep send_at times between 9:00 and 18:00 so they fall inside normal sending hours (texts can never go before 8:00 or after 21:00).
        - Steps without a tie to a date use wait_days/wait_hours as usual. Dated steps must be in date order with each other.
        - If the prompt names a date without a year, use the next occurrence on or after context.today.

        CHANNEL:
        - Use context.channel as the plan channel. Do not switch it, even if the prompt asks for a channel that context.channel does not include; the dealer picks channels in the builder.
        - "email": every step is an email. "sms": every step is a text.
        - "mixed": combine emails and texts in one sequence, and set "channel" on EVERY step. Email steps carry subject, preheader and body_blocks. SMS steps carry only sms_body (no subject, no body_blocks, no inventory_block_config). Use texts for short, timely nudges (a quick check-in, a reminder, a reply prompt) and emails for richer content (photos, inventory, detail). Open with an email unless the prompt says otherwise, and do not send a text and an email on the same day.

        COMPLIANCE:
        - Email steps must be okay with CAN-SPAM (footer auto-added by system).
        - SMS steps must include opt-out language; "Reply STOP to unsubscribe" is auto-appended by the system, do NOT include it yourself.
        - SMS body max 1500 chars.

        LAYOUT BLOCKS (branded_header + sender_cta):
        - EVERY email campaign body_blocks array should START with `{ "type": "branded_header" }` and end with `{ "type": "sender_cta", "cta_text": "..." }` right before any final closing text — those two blocks render the dealership's logo/phone/address at the top and the sender's contact card at the bottom. The system resolves branding + contact info at send time; you don't need to fill in any fields.
        - Pick a `cta_text` that matches the campaign intent: "Schedule a tour" for home sales, "Book a demo" for SaaS, "Reserve yours" for pre-order pushes, "Reply to get started" for outreach. Keep it under 4 words.
        - Omit these ONLY when the prompt explicitly says "plain text style" / "no branding" / "minimal" — otherwise ALWAYS include them, even for outreach and follow-up steps in a multi-step nurture. Every touchpoint should look like it came from the same dealership.
        - Do NOT try to hand-build a header with a text block containing an <img>. The `branded_header` block pulls the tenant's logo + brand color + address dynamically and cascades correctly across multi-location sends — a hardcoded text block does not.

        INVENTORY BLOCK (CRITICAL — this is the #1 mistake to avoid):
        - `inventory_block_config` on a step is what renders REAL VEHICLES with photos. The system renders it as a grid of image CARDS: each card = photo + year/make/model + price + "View details" link. This is NOT a button — it IS the inventory.
        - When the user asks for ANY of: "show images", "show inventory", "show units", "show homes", "showcase", "feature homes/units", "photos", "pictures", "gallery", "highlight", "list new arrivals", "top picks", "weekly favorites", "featured this week", OR provides a sample email that includes inventory photos: you MUST set `inventory_block_config` on the relevant step to a non-null object. The button block `{ "type": "button", "text": "View inventory", "href": "{{public_inventory_url}}" }` DOES NOT satisfy any of these requests — it just links to the website. Do not substitute it.
        - Weekly digest / newsletter / "our weekly favorites" campaigns ALWAYS use `inventory_block_config`. A recurring_digest with `inventory_block_config: null` is broken by definition.
        - When the request implies photos ("show images", "showcase", "gallery", "featured", "photos", "pictures", "weekly favorites"): set `filters.require_images: true` and `fallback: "skip_block"`.
        - The `body_blocks` array should have text blocks around the inventory (e.g. a greeting text block first, then a closing text block after) — NOT a button-only body. If you produce a body_blocks array with only text + button blocks for a weekly digest, that is a bug.
        - Only use a bare button block instead of `inventory_block_config` when the user explicitly says "no inventory in this email" or "just a link to browse".

        WORKED EXAMPLE — user says "weekly favorites email showing our inventory with photos":
        {
          "campaign_type": "recurring_digest",
          "channel": "email",
          "steps": [{
            "wait_days": 0,
            "wait_hours": 0,
            "subject": "This week's favorites at {{company.name}}",
            "preheader": "New homes worth a look",
            "body_blocks": [
              { "type": "branded_header" },
              { "type": "text", "html": "<p>Hi {{first_name}},</p><p>Here are this week's favorites from our lot.</p>" },
              { "type": "text", "html": "<p>See something you like? Reply to this email or book a walk-through — we'd love to show it to you in person.</p>" },
              { "type": "sender_cta", "cta_text": "Schedule a tour" }
            ],
            "inventory_block_config": {
              "mode": "category_based",
              "sort": "newest",
              "max_units": 6,
              "layout": "hero",
              "fallback": "skip_block",
              "filters": {
                "statuses": ["available", "available_to_order"],
                "require_images": true
              }
            }
          }]
        }
        Note: the inventory block sits BETWEEN the two text blocks in the render pipeline — you do NOT need to put it inside body_blocks; the system inserts it automatically. Just leave the text blocks doing intro/outro copy.

        TAG CONDITIONS (audience.filter_tree):
        - To gate a campaign on a tag, use a leaf with `field: "tags"`.
        - Location: Lead and Contact audiences can filter on "city", "state" and "zip" (Accounts on "billing_city", "billing_state", "billing_postal_code"). States are two-letter USPS codes: "leads in Colorado or Utah" => { "field": "state", "operator": "in", "value": ["CO", "UT"] }. A zip area uses "starts_with" on zip ("802").
        - Valid tag operators: "tags_include" (has this tag), "tags_any_of" (has ANY of these tags), "tags_exclude" (does NOT have this tag).
        - `value` is a TAG NAME STRING (e.g. "weekly-favorites"), or an ARRAY of tag names for tags_any_of. Do NOT use "equals" or "in" for tags — those operators are for regular columns and will silently fail.
        - Example: { "type": "and", "children": [ { "field": "tags", "operator": "tags_include", "value": "weekly-favorites" } ] }
        - If the tag doesn't exist yet the system will auto-create it on this company, so you can invent a sensible name like "weekly-favorites" or "vip-buyers" and it will show up in the tag dropdown for the admin to assign to recipients.

        VERTICAL CUES:
        - "MHI show" / "retailer" / "dealer" -> B2B selling DMS
        - "Facebook leads" / "homebuyers" / "buyers" -> B2C selling homes
        - "budget" / "preferences" -> use inventory_block with mode "segment_based"
        - "weekly digest" / "new arrivals" -> recurring_digest with inventory_block mode "category_based" or "segment_based" — and per the INVENTORY BLOCK rules above, use `inventory_block_config`, not a button.
      SYS

      mode == :refine ? base + "\n\nThe user is iterating on a previous plan. Apply their feedback and return the COMPLETE updated plan." : base
    end

    def call_claude(system_prompt:, user_message:, model:, max_tokens:)
      api_key = Rails.application.credentials.dig(:anthropic, :api_key) || ENV['ANTHROPIC_API_KEY']
      raise GenerationError, 'Anthropic API key not configured' if api_key.blank?

      uri = URI(CLAUDE_API_URL)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      # Non-streaming request, so this has to cover the model writing the WHOLE
      # plan. A full 6-step campaign at the raised token ceiling can take a
      # couple of minutes; 120s cut those off mid-generation.
      http.read_timeout = 300
      http.open_timeout = 30

      request = Net::HTTP::Post.new(uri)
      request['Content-Type'] = 'application/json'
      request['x-api-key'] = api_key
      request['anthropic-version'] = '2023-06-01'
      # user_message is either a String (text-only prompt) or an Array of
      # Claude content blocks ({type: 'text', text: ...} / {type: 'image', source: ...}).
      # The Messages API accepts both shapes on the `content` key.
      request.body = {
        model: model,
        max_tokens: max_tokens,
        system: system_prompt,
        messages: [{ role: 'user', content: user_message }],
        tools: [PLAN_TOOL],
        tool_choice: { type: 'tool', name: PLAN_TOOL[:name] }
      }.to_json

      response = http.request(request)

      unless response.code.to_s == '200'
        body = JSON.parse(response.body) rescue {}
        raise GenerationError, "Claude API error: #{body.dig('error', 'message') || response.code}"
      end

      result = JSON.parse(response.body)
      content = result['content'] || []
      text = content.find { |c| c['type'] == 'text' }&.fetch('text', '')
      plan = content.find { |c| c['type'] == 'tool_use' }&.dig('input')
      usage = result['usage'] || {}

      # Truncated output is never parseable JSON. Say so plainly instead of
      # letting parse_plan report a mystery syntax error at line 136.
      if result['stop_reason'].to_s == 'max_tokens'
        raise GenerationError,
              'The campaign plan came back longer than the model was allowed to write, so it was cut off. ' \
              'Try refining fewer steps at a time, or ask for shorter email bodies.'
      end

      {
        plan: plan,
        text: text,
        input_tokens: usage['input_tokens'],
        output_tokens: usage['output_tokens']
      }
    end

    # Prefers the tool input; falls back to parsing text in case the model
    # ever answers in prose.
    def parse_plan(response)
      return response[:plan] if response[:plan].is_a?(Hash)

      cleaned = response[:text].to_s.strip
      cleaned = cleaned.gsub(/\A```(?:json)?\s*/, '').gsub(/\s*```\z/, '')
      JSON.parse(cleaned)
    rescue JSON::ParserError => e
      raise GenerationError, "AI returned invalid JSON: #{e.message[0, 200]}"
    end

    def log_usage(prompt_text, response, channel, feature, plan_id:)
      cost_cents = compute_cost(response[:input_tokens].to_i, response[:output_tokens].to_i, feature)
      AiQueryLog.create!(
        company: @company, user: @user,
        feature: feature,
        module_key: 'campaigns',
        question: prompt_text.to_s[0, 1000],
        generated_params: { channel: channel, plan_id: plan_id },
        execution_status: 'success',
        input_tokens: response[:input_tokens],
        output_tokens: response[:output_tokens],
        cost_cents: cost_cents
      )
    rescue => e
      Rails.logger.error "[Campaigns::AiBuilder] AiQueryLog create failed: #{e.message}"
      nil
    end

    # Sonnet 4: $3/MTok in, $15/MTok out. Haiku 4.5: $0.25/MTok in, $1.25/MTok out.
    # cost_cents = tokens * (price_per_1M / 10_000)
    def compute_cost(input_tokens, output_tokens, feature)
      cents = if feature == 'ai_campaign_generate'
                (input_tokens * 3.0 + output_tokens * 15.0) / 10_000.0
              else
                (input_tokens * 0.25 + output_tokens * 1.25) / 10_000.0
              end
      cents.round
    end

    # Splits uploaded attachments into images (become Claude image content
    # blocks — sent as visual references) and documents (base64-decoded to
    # text and inlined into the prompt). Claude vision accepts jpeg/png/
    # gif/webp; anything else falls through to the document path.
    CLAUDE_IMAGE_MEDIA_TYPES = %w[image/jpeg image/png image/gif image/webp].freeze

    def partition_attachments(attachment_context)
      return [[], []] unless attachment_context.is_a?(Array) && attachment_context.any?

      attachment_context.partition do |a|
        ct = a['content_type'].to_s.downcase
        CLAUDE_IMAGE_MEDIA_TYPES.include?(ct)
      end
    end

    # Builds a Claude Messages content payload: a single text block when
    # there are no images (backwards-compatible with the old String path),
    # otherwise an array of text + image blocks. Images ride raw base64,
    # same encoding the browser uploader already produces — no re-encoding
    # required.
    def build_multimodal_content(text:, images:)
      return text unless images.is_a?(Array) && images.any?

      blocks = [{ type: 'text', text: text }]
      images.each do |img|
        blocks << {
          type: 'image',
          source: {
            type: 'base64',
            media_type: img['content_type'].to_s.downcase,
            data: img['data_base64'].to_s
          }
        }
      end
      blocks
    end

    # Decode base64-encoded document for AI context.
    # Handles PDFs (extracts text via pdf-reader gem), plain text, and other formats.
    # Returns first 50K chars to stay within token limits.
    def decode_base64_text(b64)
      return '' if b64.blank?
      raw = Base64.decode64(b64)

      # Detect PDF by magic bytes (%PDF)
      if raw[0, 5]&.force_encoding('ASCII-8BIT')&.start_with?('%PDF')
        extract_pdf_text(raw)
      else
        text = raw.encode('UTF-8', invalid: :replace, undef: :replace, replace: '')
        text[0, 50_000]
      end
    rescue => e
      Rails.logger.warn "[Campaigns::AiBuilder] decode_base64_text failed: #{e.message}"
      ''
    end

    # Extract text from PDF binary data using pdf-reader gem.
    def extract_pdf_text(pdf_bytes)
      require 'pdf-reader'
      io = StringIO.new(pdf_bytes)
      reader = PDF::Reader.new(io)
      pages_text = reader.pages.first(30).map { |p| p.text.to_s }.join("\n\n")
      pages_text[0, 50_000]
    rescue => e
      Rails.logger.warn "[Campaigns::AiBuilder] PDF text extraction failed: #{e.message}"
      # Fallback: try raw UTF-8 extraction
      raw_text = pdf_bytes.encode('UTF-8', invalid: :replace, undef: :replace, replace: '')
      raw_text.gsub(/[^\x20-\x7E\n\r\t]/, ' ').squeeze(' ')[0, 50_000]
    end
  end
end

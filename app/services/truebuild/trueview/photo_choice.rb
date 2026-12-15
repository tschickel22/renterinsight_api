# frozen_string_literal: true

module Truebuild
  module Trueview
    # Which of a model's photos TrueView draws on, per room. Photos come from
    # the factory's feeds, labelled kitchen, bath and so on from their file
    # names (ModelMedia), and the first with a label was not always the best:
    # a close-up of a sink, or the back of the house.
    #
    #   1. a platform admin's choice in Review a model (up to MAX per room)
    #   2. Claude's pick, made once per model from that room's photos
    #   3. the first photo with that room's label
    module PhotoChoice
      module_function

      ROOMS = %w[kitchen bath exterior].freeze
      MAX = 3
      CANDIDATES = 6 # photos per room shown to Claude

      # Rooms a model with no photo of its own may borrow from a sister home.
      # Tom (2026-12-15): a real kitchen or bath of another home from the same
      # factory, with the same finishes, shows buyers the real textures even
      # though its layout differs, and beats a generic room. Not the exterior:
      # the outside is what buyers judge a home's shape by.
      SAMPLE_ROOMS = %w[kitchen bath].freeze
      SINGLE_WIDE_MAX = 18 # feet; wider is a multi-section home
      SISTERS_TTL = 10.minutes

      # [[room, url], ...] in room order: the model's own photos, then a sister
      # home's for a kitchen or bath it has none of (samples). Drawings are
      # found by photo, so a sister's photo brings its drawings with it.
      def photos(variant)
        own = own_photos(variant)
        own + samples(variant, own.map(&:first)).map { |room, s| [room, s[:url]] }
      end

      def own_photos(variant)
        media = variant.media || {}
        ROOMS.flat_map { |room| chosen(media, room).map { |url| [room, url] } }
      end

      # { room => { url:, variant_id:, name:, number: } } for each kitchen or
      # bath this model has no photo of, from a sister home of the same
      # factory: same series first, then same width class (single-wide or
      # multi-section), then the nearest size. A room with no sister to
      # borrow from is left out.
      def samples(variant, have = own_photos(variant).map(&:first))
        missing = SAMPLE_ROOMS - have
        return {} if missing.empty?

        factory_id = variant.catalog_plan&.factory_id
        return {} unless factory_id

        sisters = sisters(factory_id).reject { |s| s[:id] == variant.id }
        missing.each_with_object({}) do |room, out|
          best = sisters.select { |s| s[:rooms][room] }.min_by { |s| sister_rank(variant, s) }
          out[room] = { url: best[:rooms][room], variant_id: best[:id], name: best[:name], number: best[:number] } if best
        end
      end

      def sister_rank(variant, sister)
        same_series = variant.series.present? && variant.series == sister[:series] ? 0 : 1
        same_class = single_wide?(variant.width_ft) == single_wide?(sister[:width]) ? 0 : 1
        size = ((variant.width_ft.to_f - sister[:width].to_f).abs * 10) + (variant.length_ft.to_f - sister[:length].to_f).abs
        [same_series, same_class, size, sister[:id]]
      end

      def single_wide?(width) = width.to_f.positive? && width.to_f <= SINGLE_WIDE_MAX

      # The factory's buyable models with their own kitchen and bath photos,
      # cached briefly: lists ask for every model's photos at once.
      def sisters(factory_id)
        Rails.cache.fetch("truebuild:photo_sisters:v1:#{factory_id}", expires_in: SISTERS_TTL) do
          CatalogPlanVariant.active.designable.joins(:catalog_plan).where(catalog_plans: { factory_id: factory_id })
                            .includes(:catalog_plan).map do |v|
            media = v.media || {}
            rooms = SAMPLE_ROOMS.to_h { |room| [room, chosen(media, room).first] }.compact
            { id: v.id, series: v.series, width: v.width_ft, length: v.length_ft, name: v.catalog_plan.name,
              number: v.model_number, rooms: rooms }
          end.select { |s| s[:rooms].any? }
        end
      end

      def chosen(media, room)
        picked = Array(media.dig('trueview_photos', room)).select { |u| candidate_urls(media, room, all: true).include?(u) }
        return picked.first(MAX) if picked.any?

        auto = media.dig('trueview_auto', room)
        return [auto] if auto.present? && candidate_urls(media, room).include?(auto)

        candidate_urls(media, room).first(1)
      end

      def source(media, room)
        if Array(media.dig('trueview_photos', room)).any? then 'chosen'
        elsif media.dig('trueview_auto', room).present? then 'picked'
        else 'first'
        end
      end

      # The room's labelled photos; all: every photo, for an admin who knows
      # an unlabelled one is the kitchen. Hidden photos are never drawn on.
      def candidate_urls(media, room, all: false)
        hidden = Array(media['hidden_photos'])
        list = Array(media['photos']).select { |p| p['url'].present? && hidden.exclude?(p['url']) }
        list = list.select { |p| p['room'] == room } unless all
        list.map { |p| p['url'] }.uniq
      end

      # Rooms where Claude should pick: several candidates, no admin choice,
      # no pick yet.
      def needs_pick?(variant)
        media = variant.media || {}
        ROOMS.any? do |room|
          Array(media.dig('trueview_photos', room)).empty? && media.dig('trueview_auto', room).blank? &&
            candidate_urls(media, room).size > 1
        end
      end

      PICK_TOOL = {
        name: 'pick_photo',
        description: 'Pick the photo that best shows the room for a buyer choosing finishes.',
        input_schema: { type: 'object', properties: { photo: { type: 'integer', description: 'The photo number.' },
                                                      reason: { type: 'string' } }, required: ['photo'] }
      }.freeze

      SHOWS = {
        'kitchen' => 'cabinets, countertops, backsplash and appliances',
        'bath' => 'the vanity cabinet, countertop, walls and floor',
        'exterior' => 'the front of the house: siding, roof, trim and windows'
      }.freeze

      # Claude picks each room's photo, once. Stored on the model's media.
      def pick!(variant)
        media = variant.media || {}
        auto = (media['trueview_auto'] || {}).dup
        ROOMS.each do |room|
          next if Array(media.dig('trueview_photos', room)).any? || auto[room].present?

          urls = candidate_urls(media, room).first(CANDIDATES)
          next if urls.empty?

          auto[room] = urls.size == 1 ? urls.first : picked_elsewhere(variant, room, urls) || ask(room, urls)
        end
        variant.update_columns(media: media.merge('trueview_auto' => auto.merge('picked_at' => Time.current.iso8601)))
      end

      # Two factories often carry the same model with the same photos: use the
      # pick already made for those photos rather than asking (and paying) again.
      def picked_elsewhere(variant, room, urls)
        CatalogPlanVariant.where.not(id: variant.id).where("media->'trueview_auto'->>? IN (?)", room, urls)
                          .first&.media&.dig('trueview_auto', room)
      end

      def ask(room, urls)
        content = urls.each_with_index.flat_map do |url, i|
          img = Vips::Image.new_from_buffer(Trueview.fetch_source(url)[:bytes], '').thumbnail_image(600)
          [{ type: 'text', text: "Photo #{i + 1}:" },
           { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: Base64.strict_encode64(img.jpegsave_buffer(Q: 75)) } }]
        end
        content << { type: 'text', text: "These are #{room} photos of one manufactured home. Pick the one that shows the most of " \
                                         "#{SHOWS[room]}, from a natural viewpoint, well lit and not a close-up of one detail." }
        result = Catalog::PriceBooks::ClaudeClient.call(system: 'You choose photos for a home configurator.', tool: PICK_TOOL,
                                                        max_tokens: 200, temperature: 0, content: content)
        index = result[:input]['photo'].to_i - 1
        urls[index.between?(0, urls.size - 1) ? index : 0]
      rescue Catalog::PriceBooks::ClaudeClient::Error, Vips::Error, Trueview::Error
        urls.first
      end
    end
  end
end

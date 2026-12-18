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

      # A model with no exterior photo of its own shows a sample house we own
      # (Tom, 2026-12-15): Skyline Leola's Greenwood, Huron and four more had
      # only a floor plan, so siding and roof picks changed nothing on screen.
      # Generated once with Gemini 3 Pro Image: plain light gray lap siding,
      # black shutters, white trim, and a raised three-quarter view so the
      # shingle roof is a good share of the picture and roof colors show.
      # The multi-section house has a board and batten gable for gable colors.
      # Setting trueview_sample_exteriors ({ "single" => url, "multi" => url })
      # replaces them. Offered only to factories listed in
      # trueview_sample_exterior_factories (ids), so turning them on for a
      # factory is a decision with a drawing estimate, not a surprise in the
      # next run of every factory.
      SAMPLE_EXTERIORS_SETTING = 'trueview_sample_exteriors'
      SAMPLE_EXTERIOR_FACTORIES_SETTING = 'trueview_sample_exterior_factories'
      SAMPLE_EXTERIORS = {
        'single' => 'https://renterinsight-website-assets-staging.s3.us-west-2.amazonaws.com/truebuild/sample_rooms/exterior-single-v1.jpg',
        'multi' => 'https://renterinsight-website-assets-staging.s3.us-west-2.amazonaws.com/truebuild/sample_rooms/exterior-multi-v1.jpg'
      }.freeze

      # Factories whose models borrow a kitchen or bath only from their own
      # series, and show the sample house, never a sister's, for an exterior
      # they have none of (ids). Cavco Phoenix (Tom, 2026-12-18): 68 of its 85
      # models have only a floor plan, and its series run from Sierra Value to
      # Desert Ridge, so a Desert Ridge kitchen would oversell a Sierra Value
      # home. A series nobody photographed (20' Wide, Sierra Value) shows no
      # kitchen or bath at all.
      SAME_SERIES_FACTORIES_SETTING = 'trueview_same_series_sample_factories'

      # [[room, url], ...] in room order: the model's own photos, then a sister
      # home's for a kitchen or bath it has none of, and the sample house for
      # an exterior (samples). Drawings are found by photo, so a sister's
      # photo brings its drawings with it.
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
      #
      # An exterior it has none of is a sister's of the same series (Tom,
      # 2026-12-16: Independence offers only siding and shutter colors, and
      # its Carroll and Penn exteriors show them better than any stand-in),
      # same width class first. Never another series: Gem's ranch is not
      # an Independence home. Else the sample house for its width class,
      # as { url:, generic: true }. Its address carries the factory, so each
      # factory's colors are drawn and outlined on their own copy: Clayton's
      # "Clay" siding is not Skyline's "Clay".
      def samples(variant, have = own_photos(variant).map(&:first))
        factory_id = variant.catalog_plan&.factory_id
        return {} unless factory_id

        missing = SAMPLE_ROOMS - have
        need_exterior = have.exclude?('exterior')
        sisters = missing.any? || need_exterior ? sisters(factory_id).reject { |s| s[:id] == variant.id } : []
        same_series = same_series_only?(factory_id)
        sisters = sisters.select { |s| variant.series.present? && s[:series] == variant.series } if same_series
        out = missing.each_with_object({}) do |room, h|
          best = sisters.select { |s| s[:rooms][room] }.min_by { |s| sister_rank(variant, s) }
          h[room] = { url: best[:rooms][room], variant_id: best[:id], name: best[:name], number: best[:number] } if best
        end
        return out unless need_exterior

        kin = !same_series && variant.series.present? && sisters.select { |s| s[:series] == variant.series && s[:rooms]['exterior'] }.min_by { |s| sister_rank(variant, s) }
        if kin
          out['exterior'] = { url: kin[:rooms]['exterior'], variant_id: kin[:id], name: kin[:name], number: kin[:number] }
        elsif (url = sample_exterior(variant, factory_id))
          out['exterior'] = { url: url, generic: true }
        end
        out
      end

      def sample_exterior(variant, factory_id)
        on = Array(Setting.get('platform', nil, SAMPLE_EXTERIOR_FACTORIES_SETTING, [])).map(&:to_i)
        return nil unless on.include?(factory_id)

        urls = SAMPLE_EXTERIORS.merge(Setting.get('platform', nil, SAMPLE_EXTERIORS_SETTING, {}).to_h)
        url = urls[single_wide?(variant.width_ft) ? 'single' : 'multi'].presence
        url && "#{url}?factory=#{factory_id}"
      end

      def same_series_only?(factory_id)
        Array(Setting.get('platform', nil, SAME_SERIES_FACTORIES_SETTING, [])).map(&:to_i).include?(factory_id)
      end

      def sister_rank(variant, sister)
        same_series = variant.series.present? && variant.series == sister[:series] ? 0 : 1
        same_class = single_wide?(variant.width_ft) == single_wide?(sister[:width]) ? 0 : 1
        size = ((variant.width_ft.to_f - sister[:width].to_f).abs * 10) + (variant.length_ft.to_f - sister[:length].to_f).abs
        [same_series, same_class, size, sister[:id]]
      end

      def single_wide?(width) = width.to_f.positive? && width.to_f <= SINGLE_WIDE_MAX

      # The factory's buyable models with their own kitchen, bath and exterior photos,
      # cached briefly: lists ask for every model's photos at once.
      def sisters(factory_id)
        Rails.cache.fetch("truebuild:photo_sisters:v2:#{factory_id}", expires_in: SISTERS_TTL) do
          CatalogPlanVariant.active.designable.joins(:catalog_plan).where(catalog_plans: { factory_id: factory_id })
                            .includes(:catalog_plan).map do |v|
            media = v.media || {}
            rooms = (SAMPLE_ROOMS + ['exterior']).to_h { |room| [room, chosen(media, room).first] }.compact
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

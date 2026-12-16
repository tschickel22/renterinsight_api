# frozen_string_literal: true

module Truebuild
  # Model photos from a catalog source whose homes carry the price book's own
  # model number as their key (or as model_id, for a source keyed on slugs): Clayton's SKUs ("47TRT14602DH") are both the
  # feed key and the number in the book. The source names the TrueBuild
  # plants it feeds (config factory_ids); the feed is read directly, so no
  # dealer has to carry the homes in inventory.
  #
  # Clayton files photos under ext/ and int/ only, with no room. TrueView draws
  # on kitchen, bath and exterior photos, so Claude labels each interior photo
  # once, from small thumbnails; a label is kept by URL and never paid twice.
  module FeedModelMedia
    module_function

    ROOMS = %w[kitchen bath living dining bedroom laundry exterior other].freeze
    BATCH = 16
    TAG_TOOL = {
      name: 'label_rooms',
      description: 'Say which room each numbered photo of a manufactured home shows.',
      input_schema: {
        type: 'object', required: ['photos'],
        properties: { photos: { type: 'array', items: { type: 'object', required: %w[photo room],
                                                         properties: { photo: { type: 'integer' }, room: { type: 'string', enum: ROOMS } } } } }
      }
    }.freeze

    def sources
      CatalogSource.active.select { |s| Array(s.config.to_h['factory_ids']).any? && s.adapter_type != 'cavco_plant' }
    end

    # @return [Hash] { linked:, unmatched: [model numbers], labelled: }
    def refresh!(source, tagger: method(:label_rooms))
      factory_ids = Array(source.config.to_h['factory_ids']).map(&:to_i)
      variants = CatalogPlanVariant.joins(:catalog_plan).where(catalog_plans: { factory_id: factory_ids }).to_a
      by_number = variants.group_by { |v| v.model_number.to_s.upcase }
      adapter = Catalog::AdapterRegistry.for(source)
      result = { linked: 0, unmatched: [], labelled: 0 }
      seen = Set.new

      adapter.discover.each do |key|
        home = adapter.parse(adapter.fetch(key))
        next unless home

        # The key is the book's number for Clayton. Jessup keys on the page
        # slug and prints the book's number on the page (model_id).
        number, matches = [home.source_key, home.model_id].filter_map do |id|
          n = Catalog::ModelNumber.normalize(id.to_s)
          [n, by_number[n]] if by_number[n].present?
        end.first
        matches = Array(matches)
        next if matches.empty?

        seen << number
        matches.each do |v|
          media = media_for(home, v.media || {}, tagger, result)
          v.update_columns(media: v.media_from_feed(media), external_ids: v.external_ids.merge('feed_key' => home.source_key), updated_at: Time.current)
          result[:linked] += 1
        end
      end
      result[:unmatched] = by_number.keys - seen.to_a
      result
    end

    def media_for(home, previous, tagger, result)
      known = Array(previous['photos']).to_h { |p| [p['url'], p['room']] }
      shots, plans = Array(home.images).partition { |i| !i['is_floorplan'] }
      photos = shots.filter_map { |i| i['source_url'].presence }.uniq.map do |url|
        { 'url' => url, 'room' => known[url] || room_from_name(url) }
      end
      unlabelled = photos.select { |p| p['room'].nil? }.map { |p| p['url'] }
      if unlabelled.any?
        labels = tagger.call(unlabelled)
        result[:labelled] += labels.size
        photos.each { |p| p['room'] ||= labels[p['url']] }
      end
      {
        'source' => 'feed', 'name' => home.model_name, 'feed_key' => home.source_key,
        'photos' => photos.map(&:compact),
        'floor_plans' => plans.filter_map { |i| i['source_url'].presence }.uniq,
        'matterport_url' => home.virtual_tour_url, 'video_url' => home.video_url,
        'fetched_at' => Time.current.iso8601
      }.compact
    end

    # A room in the file name or folder ("/ext/", "kitchen_002"); nil when it
    # says nothing. A drawing filed under ext/ is a floor plan, not the
    # outside: Clayton files one there for a model with no rendering yet.
    def room_from_name(url)
      return(drawing_url?(url) ? FLOOR_PLAN : 'exterior') if url.to_s.match?(%r{/ext/}i)

      CavcoModelMedia.room_for(url)
    end

    FLOOR_PLAN = 'floor plan' # never drawn on (PhotoChoice draws kitchen, bath, exterior)

    # A black-on-white line drawing: no color, mostly white paper. Clayton
    # Lewistown (2026-12-16): the "exteriors" of Carroll, Penn, Spinel,
    # Onyx 60 and Peridot 66 were floor plans (chroma 0.0, 73 to 88% white);
    # their real exteriors measured chroma 6.7 to 18.8 and at most 5% white.
    # Onyx 60's and Spinel's exterior drawings failed on them for days.
    DRAWING_CHROMA = 2.0
    DRAWING_WHITE = 0.5

    def drawing?(bytes)
      img = Vips::Image.new_from_buffer(bytes, '').thumbnail_image(400)
      img = img.extract_band(0, n: 3) if img.bands > 3
      img = img.colourspace(:srgb) if img.bands < 3
      chroma = img.colourspace(:lch)[1].avg
      white = (img.colourspace(:b_w) > 235).avg / 255.0
      chroma < DRAWING_CHROMA && white > DRAWING_WHITE
    end

    def drawing_url?(url)
      drawing?(Trueview.fetch_source(url)[:bytes])
    rescue Vips::Error, Trueview::Error, StandardError => e
      Rails.logger.warn("[FeedModelMedia] #{url}: #{e.message}")
      false
    end

    # Photos already labelled exterior from the ext/ folder that are floor
    # plans, relabelled. Labels are kept by URL on refresh, so ones made
    # before the drawing check stay wrong until this runs. => [[variant_id, url]]
    def relabel_drawings!(variants)
      variants.each_with_object([]) do |v, fixed|
        photos = Array(v.media.to_h['photos'])
        changed = photos.map do |p|
          next p unless p['room'] == 'exterior' && p['url'].to_s.match?(%r{/ext/}i) && drawing_url?(p['url'])

          fixed << [v.id, p['url']]
          p.merge('room' => FLOOR_PLAN)
        end
        v.update_columns(media: v.media.merge('photos' => changed), updated_at: Time.current) if changed != photos
      end
    end

    # { url => room } for photos Claude could read; the rest stay unlabelled.
    def label_rooms(urls)
      urls.each_slice(BATCH).each_with_object({}) do |batch, out|
        content = []
        kept = []
        batch.each do |url|
          img = Vips::Image.new_from_buffer(Trueview.fetch_source(url)[:bytes], '').thumbnail_image(400)
          kept << url
          content << { type: 'text', text: "Photo #{kept.size}:" }
          content << { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: Base64.strict_encode64(img.jpegsave_buffer(Q: 70)) } }
        rescue Vips::Error, Trueview::Error => e
          Rails.logger.warn("[FeedModelMedia] #{url}: #{e.message}")
        end
        next if kept.empty?

        content << { type: 'text', text: 'Label the room each photo shows. A kitchen photo shows cabinets and counters; ' \
                                         'a bath photo shows a vanity, tub or shower. Use other for hallways, closets and details.' }
        r = Catalog::PriceBooks::ClaudeClient.call(system: 'You sort photos of manufactured homes by room.', tool: TAG_TOOL,
                                                   max_tokens: 1500, temperature: 0, content: content)
        Array(r[:input]['photos']).each do |p|
          url = kept[p['photo'].to_i - 1]
          # 'other' is kept too, so a hallway is not sent to be read again.
          out[url] = p['room'] if url && ROOMS.include?(p['room'])
        end
      rescue Catalog::PriceBooks::ClaudeClient::Error => e
        Rails.logger.warn("[FeedModelMedia] labelling failed: #{e.message}")
      end
    end
  end
end

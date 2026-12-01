# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # Outlines from Gemini's text model, which traces the surface as polygons
    # and returns them as data, instead of an image model repainting the whole
    # photo magenta. Tried first by Surfaces.find!; an outline is kept only if
    # Claude's usual outline check passes it, and the image model outlines as
    # before when it does not.
    #
    # Side by side on 18 production photos whose outlines had been accepted
    # (2026-12-01): 3.5 Flash passed the check first time on 13, about $0.009
    # an outline before the check, against $0.163 for the image model's. Strong
    # on floors, siding, counters and cabinets; weaker on backsplash and accent
    # walls, which fall back more often. 3.8 Flash scored about the same with
    # timeouts, 3 Flash worse and five times dearer.
    # Off until the platform setting trueview_segment is on.
    module Segment
      module_function

      SETTING = 'trueview_segment'
      MODEL = 'gemini-3.5-flash'
      PRICE_PER_MILLION = { in: 0.50, out: 3.00 }.freeze # 3 Flash's published price, until 3.5's is known
      ATTEMPTS = 2       # before the image model is asked
      SEND_WIDTH = 1536  # the photo is sent no wider than this; polygons are relative, so the mask is full size
      TIMEOUT = 120
      ESTIMATE = 0.06    # an outline with its checks and fallbacks, until 50 are measured (FactoryRun.outline_rate)

      def enabled? = ActiveModel::Type::Boolean.new.cast(Setting.get('platform', nil, SETTING, false))

      # => { mask: Vips uchar image at width x height (empty when nothing
      # was traced), cost_usd:, model:, regions: }
      def outline(source_bytes, width, height, key, description, note: nil)
        image = Surfaces.rgb(Vips::Image.new_from_buffer(source_bytes, ''))
        image = image.resize(SEND_WIDTH.to_f / image.width) if image.width > SEND_WIDTH
        model = Providers::Gemini.resolve(MODEL)
        body = { contents: [{ role: 'user', parts: [
                   { inline_data: { mime_type: 'image/jpeg', data: Base64.strict_encode64(image.jpegsave_buffer(Q: 88)) } },
                   { text: prompt(key, description, note) }
                 ] }],
                 generationConfig: { temperature: 0.2, responseMimeType: 'application/json' } }
        res = HTTParty.post("#{Providers::Gemini::BASE}/models/#{model}:generateContent",
                            headers: Providers::Gemini.headers, body: body.to_json, timeout: TIMEOUT)
        Credits.check!(res)
        raise Trueview::Error, "Gemini #{res.code}: #{res.parsed_response.dig('error', 'message') || res.body.to_s.first(300)}" unless res.code == 200

        meta = res.parsed_response['usageMetadata'] || {}
        cost = (meta['promptTokenCount'].to_i * PRICE_PER_MILLION[:in] +
                (meta['candidatesTokenCount'].to_i + meta['thoughtsTokenCount'].to_i) * PRICE_PER_MILLION[:out]) / 1e6
        text = Array(res.parsed_response.dig('candidates', 0, 'content', 'parts')).filter_map { |p| p['text'] }.join
        regions = polygons(text)
        { mask: rasterize(regions, width, height), cost_usd: cost.round(5), model: model, regions: regions.size }
      end

      def prompt(key, description, note)
        text = "Outline #{key} in this photo of a manufactured home. It is #{description}. " \
               'Output a JSON list with one entry per separate visible region of it. Each entry has "label" (a short ' \
               'name) and "polygon": the region outline as a list of [y, x] points, each 0 to 1000 (normalized to the ' \
               'image height and width), tracing its edge closely with as many points as the shape needs. Leave out ' \
               'anything in front of it (people, furniture, stools, appliances) where it hides the surface. Return [] ' \
               'if there is none.'
        note.present? ? "#{text}\n\nA check of an earlier outline found: #{note} Fix that." : text
      end

      # [[ [x, y] in 0..1 ... ] ...] from the model's JSON, whatever wrapping
      # it adds; flat [y, x, y, x] lists are read too.
      def polygons(text)
        json = text.to_s[/\[.*\]/m] or return []
        Array(JSON.parse(json)).filter_map do |entry|
          points = entry.is_a?(Hash) ? (entry['polygon'] || entry['points']) : entry
          next unless points.is_a?(Array)

          pts = points.flatten.each_slice(2).filter_map { |y, x| [x.to_f / 1000, y.to_f / 1000] if x && y }
          pts if pts.size >= 3
        end
      rescue JSON::ParserError
        []
      end

      # The polygons filled (even-odd, by scanline) into a width x height mask.
      def rasterize(regions, width, height)
        buf = "\0".b * (width * height)
        regions.each do |pts|
          pts = pts.map { |x, y| [x * width, y * height] }
          ys = pts.map(&:last)
          (ys.min.floor.clamp(0, height - 1)..ys.max.ceil.clamp(0, height - 1)).each do |row|
            yc = row + 0.5
            xs = []
            pts.each_with_index do |(x1, y1), i|
              x2, y2 = pts[(i + 1) % pts.size]
              next if (y1 <= yc) == (y2 <= yc)

              xs << (x1 + (yc - y1) * (x2 - x1) / (y2 - y1))
            end
            xs.sort.each_slice(2) do |a, b|
              next unless b

              a = a.round.clamp(0, width)
              b = b.round.clamp(0, width)
              buf[row * width + a, b - a] = "\xFF".b * (b - a) if b > a
            end
          end
        end
        Vips::Image.new_from_memory(buf, width, height, 1, :uchar)
      end
    end
  end
end

# frozen_string_literal: true

require 'vips'

module Truebuild
  # TrueView: a model's real photo, redrawn by an image model in the finishes
  # the buyer picked. The room itself (walls, windows, cabinet runs, camera)
  # must stay as built, so the prompt asks for surface changes only and every
  # result is labelled a rendering wherever it is shown.
  #
  # Several image models are wired so they can be compared side by side on
  # our own photos (the TrueView lab). Prices are per million tokens, checked
  # 2026-09-30 from published rate cards; the cost shown is an estimate from
  # the token counts each provider reports, and the provider's billing page
  # is the truth.
  module Trueview
    module_function

    MODELS = {
      'nb2-lite' => { provider: 'gemini', model: 'gemini-3.1-flash-lite-image', label: 'Nano Banana 2 Lite',
                      rates: { input: 0.25, output: 30.0 }, size: nil },
      'nb2' => { provider: 'gemini', model: 'gemini-3.1-flash-image', label: 'Nano Banana 2',
                 rates: { input: 0.5, output: 60.0 }, size: '2K' },
      'nb-pro' => { provider: 'gemini', model: 'gemini-3-pro-image', label: 'Nano Banana Pro',
                    rates: { input: 2.0, output: 120.0 }, size: '2K' },
      'gpt-image-2-medium' => { provider: 'openai', model: 'gpt-image-2', label: 'GPT Image 2 (medium)', quality: 'medium',
                                rates: { text: 5.0, image: 8.0, output: 32.0 } },
      'gpt-image-2-high' => { provider: 'openai', model: 'gpt-image-2', label: 'GPT Image 2 (high)', quality: 'high',
                              rates: { text: 5.0, image: 8.0, output: 32.0 } }
    }.freeze

    class Error < StandardError; end

    def configured?(model_key)
      spec = MODELS[model_key] or return false
      ENV[spec[:provider] == 'gemini' ? 'GEMINI_API_KEY' : 'OPENAI_API_KEY'].present?
    end

    # What each surface covers. Left to itself a model reads "Cabinets" as
    # the wall cabinets but not the island, and "Accent wall" as a different
    # wall each time (or every wall), which breaks layers that must line up.
    # Cabinets: the tub's front panel changes with them, and a two tone
    # kitchen's island keeps its own finish (Tom, 2026-12-04: the Callaway
    # bath, and the South Fork's wood island).
    # Lewistown run 46 (2026-12-13): six cabinet colors on one kitchen drew
    # doors over the open shelf above the refrigerator, and Oakley drew doors
    # and drawers on a flat island back; the open shelf and flat panel lines.
    # Then nine drawings on three kitchens left an island in the cabinets' own
    # dark wood untouched (its ends, or its whole flat back): read as the two
    # tone island. A matching island now changes with the cabinets by name.
    #
    # Best Buy's Cavco Phoenix homes (run 79, 2026-12-18): an outside gable
    # accent was told it is ONE wall only, the rule for an accent wall in a
    # room. Greener Pastures painted the end wall, turned the porch bump out
    # white and left the lower band blue; fifteen more came back unchanged or
    # in part. An outside accent is every section in the second cladding.
    # And a paint named for a material was drawn as it: Reclaimed Wood as
    # weathered planks on five photos, Log Cabin as round logs, Stone Cottage
    # as stone, Foil as sheet metal, each from a flat color chip (PLAIN_PAINT).
    PLAIN_PAINT = 'Where the sample is one flat color with no pattern, it is plain paint: keep the same boards, laps and ' \
                  'grooves the wall has in the photo, the same width and direction, and change only their color. The ' \
                  "finish's name is only the name of a color, never a material: do not draw wood grain, planks, logs, " \
                  'stone or metal because of it.'
    # Run 79 again: flat drawer fronts and false fronts gained pulls on three
    # baths (Westin Porch 24482A drew its two drawers as one door with a knob),
    # and small doors above a refrigerator became an open shelf. No pull in the
    # photo means none in the drawing, and every door and drawer stays itself.
    KEEP_PULLS = 'Keep every knob, pull, handle and hinge exactly as it is, the same number in the same places: never add ' \
                 'hardware (a bath door drawn with a pull on each side). A drawer front, a panel under a sink or a filler ' \
                 'panel with no pull in the photo stays plain, with none. Keep every door and drawer, the same number, size ' \
                 'and edges: never merge two into one, turn a drawer into a door, or open a closed door into a shelf.'
    SURFACE_SCOPE = [
      [/gable/i, "Gable accent means every section of the main house's outside walls that now has the second cladding or color: gables, porch bump outs, bays, end walls and the band along the bottom of the walls. All of them take the new finish, and every wall in the main siding keeps its current color. Trim, shutters, doors, windows, skirting and roof stay exactly as they are. #{PLAIN_PAINT}"],
      [/accent/i, 'An accent wall is ONE wall only: the single largest wall section facing the camera. Every other wall keeps its current color.'],
      [/cabinet|vanit|hw /i, "Cabinets means every cabinet door, drawer front and cabinet box in the photo, including the island base, upper and lower cabinets, and the crown molding fitted on top of the cabinets, which matches them (not the crown molding where the walls meet the ceiling elsewhere); in a bath, the panel along the front of the tub where it matches the vanity. An island base in the same finish as the other cabinets (the same dark wood, say) changes with them: its front, its ends and its flat back all take the new finish. Only in a two tone kitchen, where the island base is clearly a different color from the other cabinets, keep the island exactly as it is. An open shelf with no doors (often above the refrigerator) stays open, and a flat panel (the back of an island or peninsula) stays flat: give them the new finish but never add doors, drawers or a cabinet box. Countertops, walls and appliances stay exactly as they are. #{KEEP_PULLS}"],
      # These homes use a matching 4 inch laminate lip along the wall; left
      # alone it kept the old counter's pattern under a new counter.
      [/appliance/i, 'Appliances means the refrigerator, range, range hood or microwave and dishwasher: give them the finish and style the package names (stainless, black stainless, black, French door refrigerator), keeping their positions and sizes. Cabinets and countertops stay exactly as they are.'],
      [/counter/i, 'Countertops means every countertop surface, including the island top and the short matching backsplash lip of the same material along the wall. Cabinets, tile backsplash and walls stay exactly as they are.'],
      [/backsplash/i, 'Backsplash means only the wall surface between the countertop and the upper cabinets.'],
      [/floor|carpet/i, 'Flooring means only the visible floor, never the floor of a shower (its pan or base) or a tub. Draw nothing new on it: no toilet, fixture or object that is not in the photo.'],
      [/siding/i, 'Siding means only the exterior wall cladding. Trim, shutters, doors, windows, skirting and roof stay exactly as they are. ' + PLAIN_PAINT],
      [/shutter/i, 'Shutters means only the shutters beside the windows.'],
      [/metal roof/i, 'Metal roof means the whole sloped roof of the main house: replace every shingle with metal panels in the sample\'s color, following each roof plane\'s slope. The roof keeps its shape, edges and vents. Walls, gables, trim, fascia and gutters stay exactly as they are.'],
      [/wall style/i, 'Wall style means the pattern of the exterior walls only, on every wall section of the main house. Every wall section keeps the exact color it has now: a section in an accent color stays in that color, and no section is repainted. On a two tone wall the line where the two colors meet stays at the same height, even where the new pattern changes at another height: the color below it and the color above it do not move. Trim, shutters, doors, windows, skirting, porch and roof stay exactly as they are.'],
      [/shingle|roof/i, 'Shingles means only the roof surface.']
    ].freeze

    # The factory's own sample for each finish, where a decor sheet has one:
    # an array matching the normalized selection, nil where there is none.
    def swatches_for(variant, selection)
      return [] unless variant

      factory_id = variant.catalog_plan&.factory_id
      TruebuildRender.normalize(selection).map do |f|
        CatalogSwatch.for_finish(manufacturer_id: variant.manufacturer_id, factory_id: factory_id,
                                 surface: f['surface'], value: f['value'])
      end
    end

    # swatches: from swatches_for. A finish with a sample is drawn from the
    # sample image, sent after the room photo; the rest from name and color.
    def prompt(room:, selection:, swatches: [])
      shown = 0
      changes = TruebuildRender.normalize(selection).each_with_index.map do |f, i|
        swatch = swatches[i]
        if swatch
          shown += 1
          "- #{f['surface']}: #{f['value']}, exactly as in sample image #{shown + 1} (color #{swatch.hex})#{", as #{OptionLook::METAL}" if Surfaces.metal_roof?(f['surface'])}"
        else
          hex = ColorSwatches.hex(f['value'])
          look = OptionLook.describe(f['surface'], f['value'])
          next "- #{f['surface']}: #{f['value']}, which is #{look}" if look

          "- #{f['surface']}: #{f['value']}#{" (color #{hex})" if hex}"
        end
      end
      scopes = TruebuildRender.normalize(selection).filter_map { |f| SURFACE_SCOPE.find { |re, _| f['surface'].match?(re) }&.last }.uniq
      scopes = scopes.map { |s| s.sub(KEEP_PULLS, SWAP_PULLS) } if pulls_of(selection)
      place = room.present? ? "the #{room} of a manufactured home" : 'a room in a manufactured home'
      samples = if shown.positive?
                  "Image 1 is the room. The other images are flat samples of the actual finishes, cut from the factory's " \
                    'decor sheet: reproduce each sample\'s color, grain and pattern on its surface at a realistic scale, ' \
                    'with the room\'s own lighting and shadows.'
                end
      <<~TEXT.strip
        This is a real photograph of #{place}. Edit it so the finishes are:
        #{changes.join("\n")}
        #{scopes.join("\n")}
        #{samples}

        Match each listed color exactly where one is given. Change only those surfaces. Keep everything else exactly as it is: the room layout, walls, ceiling, windows, doors, cabinet and appliance positions and sizes, fixtures, lighting, camera position, lens and framing. Do not add, remove or move any object. The result must look like an unedited real estate photograph of the same room.
      TEXT
    end

    # A cabinet color drawn with new pulls (Combos): the pulls are replaced,
    # not kept (KEEP_PULLS). Drawn apart, the pulls never lined up with another color's.
    SWAP_PULLS = 'Replace every knob, pull and handle on every cabinet door and drawer with the listed cabinet pulls, the ' \
                 'same number in the same places, fully drawn: never add or remove hardware.'

    # The pulls of a cabinet color drawn with its pulls (a two finish
    # selection, one of them hardware), else nil. Such a row keeps the
    # cabinets first, so what reads the first finish (its outline, its room,
    # recuts) treats it as the cabinet layer it is.
    def pulls_of(selection)
      finishes = Array(selection)
      return nil unless finishes.size == 2

      pulls = finishes.select { |f| Surfaces.hardware?(f['surface']) }
      pulls.size == 1 ? pulls.first['value'] : nil
    end

    FRAMING_TOLERANCE = 0.04 # a drawing whose shape differs more than this was reframed
    DRAW_ATTEMPTS = 2        # per drawing, for framing
    LAYER_ATTEMPTS = 2       # drawings per layer, for its check (LayerCheck)

    def perform!(render)
      render.update!(status: 'running', error: nil)
      return WallStyles.lay!(render) if render.usage['style_from'] # a paint color on a wall style: arithmetic only
      return MetalRoofs.lay!(render) if render.usage['roof_from']  # a color on the photo's metal roof: the same

      ctx = prepare(render) or return
      spec, source, mask, samples, check_with, prompt = ctx.values_at(:spec, :source, :mask, :samples, :check_with, :prompt)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # A layer cut by an older Layer::VERSION is cut again from its saved
      # drawing: no call to the image model, no charge.
      return recut!(render, source, mask, check_with) if render.usage['recut_from'] && render.image_url.present?
      # A lab trial can have the surface outlined by another image model, kept apart (Surfaces.trial_mask).
      if render.usage['outline_with'] && ctx[:mask]
        trial = Surfaces.trial_mask(render.source_url, source[:bytes], render.selection.first['surface'], render.usage['outline_with'])
        ctx = ctx.merge(mask: trial)
        return render.update!(status: 'skipped', error: 'Not in this photo (trial outline)') unless trial&.present?
      end
      # A plain color is laid on the photo, not drawn; drawn only if that fails its check.
      return if (hex = Tint.color_for(render)) && Tint.apply!(render, ctx, hex)
      # A grained finish of the same kind as the photo's is recolored from it, not drawn.
      return if (swatch = Recolor.swatch_for(render)) && Recolor.apply!(render, ctx, swatch)
      # A lab trial of the tint alone: a tint that fails is not drawn instead.
      return render.update!(status: 'failed', error: "Tint only: #{render.usage['tint_note'] || 'not a plain color with a sample'}") if render.usage['tint_only']

      aspect = source_aspect(source)
      # Checked by a Claude Code session, not the API: drawn once, then the
      # session's verdict shows it, draws it again or holds it (SessionChecks).
      return SessionChecks.draw_once!(render, ctx, aspect) if render.purpose == 'layer' && SessionChecks.session?(render)

      spent = render.cost_usd.to_f # a tint that failed its check was paid for
      result = layer = verdict = nil
      tries = draw_order(render, spec)
      notes = []
      escalated = false
      tries.each_with_index do |try_spec, attempt|
        asked = if try_spec.equal?(spec) || notes.empty?
                  verdict ? "#{prompt}\n\nA check of the last drawing found: #{verdict['note']} Fix that." : prompt
                else
                  "#{prompt}\n\nChecks of the earlier drawings found: #{notes.join(' ')} Fix all of that."
                end
        escalated ||= !try_spec.equal?(spec)
        result, drawn_cost = draw(try_spec, source, asked, samples, aspect)
        spent += drawn_cost
        unless result
          return render.update!(status: 'failed', cost_usd: spent.round(4),
                                error: "The model changed the photo's framing #{DRAW_ATTEMPTS} times")
        end
        break unless render.purpose == 'layer'

        layer = cut(source[:bytes], result[:bytes], mask)
        verdict = LayerCheck.judge(source[:bytes], layer[:bytes], surface: render.selection.first&.dig('surface'),
                                                                   value: render.selection.first&.dig('value'),
                                                                   pulls: pulls_of(render.selection), **check_with)
        spent += verdict['cost_usd'].to_f
        result, layer, verdict, touched = Touchup.settle(source[:bytes], result, layer, verdict, mask, check_with,
                                                         surface: render.selection.first&.dig('surface'),
                                                         value: render.selection.first&.dig('value'),
                                                         pulls: pulls_of(render.selection),
                                                         key: render.selection_key, photo: render.source_url)
        spent += touched
        notes << verdict['note'] if verdict['note'].present?
        break if verdict['ok'] || attempt == tries.size - 1 || HeldSummary.shown_anyway?(render, verdict)
      end
      latency = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      url = store(render, result[:bytes], result[:mime])
      attrs = { status: 'done', image_url: url, latency_ms: latency, usage: render.usage.merge(result[:usage]),
                model: result[:model] || render.model, cost_usd: spent.round(4) }
      if render.purpose == 'layer'
        attrs.merge!(layer_url: store(render, layer[:bytes], layer[:mime], suffix: 'layer'), mask_coverage: layer[:coverage])
        attrs[:usage] = attrs[:usage].merge('mask_version' => Layer::VERSION, 'check' => verdict.except('cost_usd'), 'outlined' => mask.present?)
        attrs[:usage]['escalated'] = true if escalated
        # Failed every try: kept for review, never shown to buyers.
        attrs.merge!(status: 'rejected', error: "Hidden: #{verdict['note'] || 'failed its check'}") unless verdict['ok']
      end
      render.update!(attrs)
    rescue StandardError => e
      render.update!(status: 'failed', error: e.message.to_s.first(1000))
    end

    # Everything a drawing needs before the image model is asked, shared by
    # immediate drawings and a factory run's batches (Batch). Settles the row
    # itself (and returns nil) when there is nothing to draw: the photo does
    # not show the surface, or it has no outline yet.
    def prepare(render)
      # A factory run's repair draws on a larger model; the row stays keyed
      # to the buyer's model so buyers find the layer.
      spec = MODELS.fetch(render.usage['draw_with'].presence || render.model_key)
      # A finish the model cannot draw, or a photo whose surface keeps failing (Screening): not paid for.
      if (why = Screening.skip_reason(render))
        render.update!(status: 'skipped', error: why, cost_usd: 0, usage: render.usage.merge('mask_version' => Layer::VERSION))
        return nil
      end
      source = fetch_source(render.source_url)
      mask = nil
      if render.purpose == 'layer'
        # In a run a Claude Code session is watching, a new outline waits for
        # its check there, and this drawing with it (OutlineChecks).
        begin
          mask = OutlineChecks.for_render(render) { Surfaces.mask_for(render.source_url, source[:bytes], render.selection.first&.dig('surface')) }
        rescue OutlineChecks::Waiting => e
          return OutlineChecks.hold!(render, e)
        end
        # An outline Claude turned down waits for a person (OutlineReview).
        # The surface is there, so its drawings wait too, as failed: a later
        # run or the review draws them. Marked "Not in this photo" they were
        # settled for good: Leola's sample house (2026-12-15) lost all seven
        # shutter colors that way, its outline scored 3 for one missed pair.
        if mask && Surfaces.rejected?(mask) && mask.usage.dig('review', 'action') != 'none'
          render.update!(status: 'failed', error: "Not drawn: outline waiting for review (#{mask.error.to_s.first(200)})", cost_usd: 0)
          return nil
        end
        # The photo does not show this surface (no shutters on this home):
        # nothing to paint, and no drawing paid for.
        if mask && mask.status == 'done' && !mask.present?
          render.update!(status: 'skipped', error: 'Not in this photo', cost_usd: 0, usage: render.usage.merge('mask_version' => Layer::VERSION))
          return nil
        end
        # Outlining this photo just failed on its shape: drawing would fail
        # the same way, and be paid for.
        if mask&.status == 'failed' && mask.error.to_s.include?('framing')
          render.update!(status: 'failed', error: "Not drawn: #{mask.error}", cost_usd: 0)
          return nil
        end
        # No outline yet: cut by what each drawing changed, every accent
        # color landed on a different wall. Drawn once the outline is found
        # (Surfaces retries it), never without one.
        if mask && mask.status != 'done'
          render.update!(status: 'failed', error: "Not drawn: no outline yet (#{mask.error.to_s.first(200)})", cost_usd: 0)
          return nil
        end
      end
      # The samples named when the row was made, in prompt order.
      ids = Array(render.usage['swatch_ids'])
      swatches = CatalogSwatch.where(id: ids).index_by(&:id).values_at(*ids).compact
      samples = swatches.map { |sw| fetch_source(sw.image_url) }
      # Checked against the cabinet color's sample, not the pulls' (Combos).
      checked = swatches.index { |sw| sw.id == render.usage['check_swatch_id'] } || 0
      prompt = render.prompt
      # A reviewer's note on what was wrong with the last drawing. Added at
      # draw time, not stored in the prompt, so buyers still find the layer.
      prompt = "#{prompt}\n\nA reviewer rejected an earlier drawing: #{render.usage['reviewer_note']} Fix that." if render.usage['reviewer_note'].present?
      # A layer changes one finish; its check compares against that sample.
      { spec: spec, source: source, mask: mask, samples: samples, prompt: prompt,
        check_with: { sample: samples[checked]&.dig(:bytes), hex: swatches[checked]&.hex, photo_url: render.source_url } }
    end

    # Lite, twice, then once on the larger model with every note so far: a
    # Bay Port bath held back five of six countertops after two Lite tries.
    # A row already sent to the larger model is drawn on it once.
    ESCALATE_TO = 'nb2'

    def draw_order(render, spec)
      return [spec] unless render.purpose == 'layer'
      return [spec] if render.usage['draw_with'] == ESCALATE_TO

      [spec] * LAYER_ATTEMPTS + (spec.equal?(MODELS[ESCALATE_TO]) ? [] : [MODELS.fetch(ESCALATE_TO)])
    end

    # One drawing, redrawn if the model reframes the photo. [result, cost],
    # or [nil, cost] when it reframed every time.
    def draw(spec, source, prompt, samples, aspect)
      spent = 0.0
      DRAW_ATTEMPTS.times do
        result = if spec[:provider] == 'gemini'
                   Providers::Gemini.edit(spec, source, prompt, samples: samples, aspect: aspect)
                 else
                   Providers::OpenAi.edit(spec, source, prompt, samples: samples)
                 end
        spent += cost(spec, result[:usage])
        return [result, spent] if reframed_by(result, aspect) <= FRAMING_TOLERANCE
      end
      [nil, spent]
    end

    # redraw: false (Recheck) leaves a reframed drawing as it is rather than
    # paying for a new one.
    def recut!(render, source, mask = nil, check_with = {}, redraw: true)
      drawn = fetch_source(render.image_url)
      if reframed_by({ bytes: drawn[:bytes] }, source_aspect(source)) > FRAMING_TOLERANCE
        return unless redraw

        # Drawn reframed before the check existed: draw it again instead.
        render.update!(status: 'queued', image_url: nil, usage: render.usage.except('recut_from'))
        return perform!(render)
      end
      surface = render.selection.first&.dig('surface')
      value = render.selection.first&.dig('value')
      layer = cut(source[:bytes], drawn[:bytes], mask)
      pulls = pulls_of(render.selection)
      # On a run whose checks a Claude Code session gives, a recut waits for
      # the session too. Clayton Epic's run 71 (2026-12-17) sent all 9 of its
      # recuts to the API while the session checked every other drawing.
      return SessionChecks.await!(render, kind: 'recut', layer: layer) if redraw && SessionChecks.recut?(render)

      verdict = LayerCheck.judge(source[:bytes], layer[:bytes], surface: surface, value: value, pulls: pulls, **check_with)
      spent = verdict['cost_usd'].to_f
      drawn, layer, verdict, touched = Touchup.settle(source[:bytes], drawn, layer, verdict, mask, check_with, surface: surface, value: value, pulls: pulls,
                                                                                                    key: render.selection_key, photo: render.source_url)
      spent += touched
      attrs = { status: verdict['ok'] ? 'done' : 'rejected', cost_usd: (render.cost_usd.to_f + spent).round(4), latency_ms: 0,
                mask_coverage: layer[:coverage], error: (verdict['ok'] ? nil : "Hidden: #{verdict['note'] || 'failed its check'}"),
                layer_url: store(render, layer[:bytes], layer[:mime], suffix: "layer-v#{Layer::VERSION}"),
                usage: render.usage.merge('mask_version' => Layer::VERSION, 'check' => verdict.except('cost_usd'), 'outlined' => mask.present?) }
      attrs[:image_url] = store(render, drawn[:bytes], drawn[:mime], suffix: 'touched') if verdict['touched']
      render.update!(attrs)
    end

    def source_aspect(source)
      img = Vips::Image.new_from_buffer(source[:bytes], '')
      img.width.to_f / img.height
    end

    # How far a drawing's shape is from the photo's, as a share.
    def reframed_by(result, aspect)
      img = Vips::Image.new_from_buffer(result[:bytes], '')
      ((img.width.to_f / img.height) / aspect - 1).abs
    end

    # A model's drawing cut to its surface: laid back on the photo first
    # (LineUp), then the counter it drew too low under new cabinets covered
    # (CounterLip). Colors laid on the photo itself (Tint, Recolor, WallStyles)
    # have nothing drawn low and go to Layer.
    def cut(source_bytes, drawn_bytes, mask)
      drawn_bytes = LineUp.fix(drawn_bytes, source_bytes)
      Layer.build(source_bytes, CounterLip.cover(drawn_bytes, source_bytes, mask), mask: mask_image(mask),
                                                                                  blocked: blocked_image(mask, source_bytes))
    end

    def mask_image(mask)
      return nil unless mask&.present?

      Vips::Image.new_from_buffer(fetch_source(mask.mask_url)[:bytes], '')
    end

    # What surfaces that outrank this one hold in the photo (Surfaces::PRECEDENCE),
    # kept out of the layer even where its own outline, made first, took it.
    def blocked_image(mask, source_bytes)
      return nil unless mask&.present?

      size = Vips::Image.new_from_buffer(source_bytes, '')
      Surfaces.claimed_above(mask.source_url, mask.key, size.width, size.height)
    end

    def store_bytes(bytes, mime, key)
      s3 = S3UploadService.new
      s3.s3_client.put_object(bucket: s3.bucket_name, key: key, body: bytes, content_type: mime)
      "https://#{s3.bucket_name}.s3.#{s3.region}.amazonaws.com/#{key}"
    end

    def cost(spec, usage)
      r = spec[:rates]
      u = usage.to_h.stringify_keys
      if spec[:provider] == 'gemini'
        (u['prompt_tokens'].to_i * r[:input] + u['output_tokens'].to_i * r[:output]) / 1_000_000.0
      else
        (u['text_tokens'].to_i * r[:text] + u['image_tokens'].to_i * r[:image] + u['output_tokens'].to_i * r[:output]) / 1_000_000.0
      end.round(4)
    end

    # Only photos already on the model are rendered, fetched at a size the
    # models work well with. Champion serves them from scene7.
    # Spaces escaped: Champion names some photos in words ("Aspire 3272H32186
    # Master Bath"), which the HTTP client refused, failing every Winston
    # drawing before it was drawn. The url stays as stored everywhere else.
    def fetch_source(url)
      res = HTTParty.get(sized(url).gsub(' ', '%20'), timeout: 30)
      raise Error, "Source photo returned #{res.code}" unless res.code == 200

      { bytes: res.body, mime: res.headers['content-type'].presence || 'image/jpeg' }
    end

    # The exact image layers are cut against; a page stacking layers must
    # show this one underneath or they will not line up.
    def sized(url)
      url.include?('scene7.com') && !url.include?('?') ? "#{url}?wid=1600&fmt=jpeg&qlt=90" : url
    end

    def store(render, bytes, mime, suffix: nil)
      ext = { 'png' => 'png', 'webp' => 'webp' }.find { |k, _| mime.to_s.include?(k) }&.last || 'jpg'
      s3 = S3UploadService.new
      key = "truebuild/trueview/#{render.selection_key}-#{render.model_key}-#{render.id}#{"-#{suffix}" if suffix}.#{ext}"
      s3.s3_client.put_object(bucket: s3.bucket_name, key: key, body: bytes, content_type: mime)
      "https://#{s3.bucket_name}.s3.#{s3.region}.amazonaws.com/#{key}"
    end
  end
end

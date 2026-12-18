# frozen_string_literal: true

module Truebuild
  module Trueview
    # A last look at each finished layer, on the photo, before buyers see it.
    # The outline check catches a wrong outline; this catches what a right
    # outline still lets through: Bay Port's new siding stopped short of the
    # shaded porch wall, leaving the old color beside the new.
    #
    # Claude sees the photo and the photo with the layer on it and scores it
    # 1 to 5. Under MIN_SCORE the layer is drawn once more with the note,
    # then hidden from buyers and listed for review.
    #
    # A 4 gets a second, differently worded look that hunts for defects
    # region by region, and passes only if that agrees. Asking the same
    # question twice gave the same answer 100 times in 100; the second look
    # caught 5 to 7 bad drawings in 100 the first had passed (paint on every
    # wall, a stainless fridge drawn white) at about a cent a 4.
    module LayerCheck
      module_function

      MIN_SCORE = 4

      TOOL = {
        name: 'judge_layer',
        description: 'Judge a home photo rendered with one surface changed.',
        input_schema: {
          type: 'object',
          properties: {
            score: { type: 'integer', minimum: 1, maximum: 5,
                     description: '5 the named surface is fully and evenly in the new finish and nothing else changed; 4 small ' \
                                  'flaws a buyer would not notice; 3 a visible flaw (a patch of the old finish, paint on a ' \
                                  'neighboring surface, a smear); 2 clearly wrong in places; 1 wrong surface or broken image' },
            note: { type: 'string', description: 'One short sentence: the most visible flaw, if any.' }
          },
          required: %w[score]
        }
      }.freeze

      # => { 'score' =>, 'note' =>, 'ok' =>, 'cost_usd' => }
      # sample: the factory's own sample of the finish (bytes), when a decor
      # sheet has one. Without it the check could only ask whether the surface
      # changed, and Destin White cabinets drawn in the wrong white passed.
      def judge(original_bytes, layer_bytes, surface:, value:, pulls: nil, sample: nil, hex: nil, first: nil, laid: false, photo_url: nil)
        photo, composite = composed(original_bytes, layer_bytes)
        laid &&= laid_color(layer_bytes) || true
        # first: the verdict a batch already gave (ClaudeCheckBatch); the
        # follow-up looks below still run here.
        verdict = first ? first.slice('score', 'note', 'ok', 'cost_usd', 'by') : first_verdict(Catalog::PriceBooks::ClaudeClient.call(
          **request(image(photo, cache: true), image(composite), sample && image(Surfaces.rgb(Vips::Image.new_from_buffer(sample, ''))),
                    surface: surface, value: value, pulls: pulls, hex: hex, laid: laid, photo_url: photo_url)
        ))
        if verdict['score'] == MIN_SCORE
          second = second_look(photo, composite, surface: surface, value: value, pulls: pulls, sample: sample, hex: hex, laid: laid,
                                                 photo_url: photo_url)
          verdict = verdict.merge('second' => second.except('cost_usd'), 'cost_usd' => (verdict['cost_usd'] + second['cost_usd']).round(4),
                                  'ok' => second['acceptable'] != false,
                                  'note' => second['acceptable'] == false ? second['defect'] : verdict['note'])
        end
        verdict = reconsider(verdict, photo, composite, surface: surface, value: value, pulls: pulls, sample: sample, hex: hex, laid: laid,
                                                        photo_url: photo_url)
        fixture_gate(verdict, photo, composite, surface)
      rescue Catalog::PriceBooks::ClaudeClient::OutOfCredits => e
        # Out of credits is not a blip: every check would pass unchecked.
        # Raised, so the drawing waits for credits (Credits).
        Credits.claude_out!(e)
      rescue Catalog::PriceBooks::ClaudeClient::Error => e
        # The check could not run: show the layer rather than hide good work,
        # and say so in review.
        { 'score' => nil, 'note' => "Not checked: #{e.message.first(120)}", 'ok' => true, 'cost_usd' => 0 }
      end

      # A floor drawing that draws a fixture onto the floor. On Lewistown run 46
      # (2026-12-14) three bath floors (19660, 20553, 22042) drew a second
      # toilet in front of the first, inside the floor outline, and every look
      # passed them ("nothing spilled or added"). Asked to count fixtures in
      # the whole room, before and after side by side, it read one toilet in
      # each on all three; asked about the drawing alone it still said one.
      # Cut to the redrawn part and counted one picture at a time, it found
      # the second bowl on all three and on a fourth (22043, a toilet base
      # chopped by the outline), and one bowl on the two good drawings. So
      # the photo and the drawing are each cut to the part that changed and
      # counted alone; more of anything, or a doubled fixture the photo does
      # not have, holds the floor. A light floor and a white toilet are too
      # close in color to tell apart by measuring (LX392 floors measured as
      # high as the toilets). Two small looks, about a cent a floor.
      FIXTURE_SURFACES = ['flooring'].freeze
      FIXTURES = %w[toilets bowls sinks tubs].freeze
      # What holds a floor. Swept over 587 shown bath floors on other
      # factories (2026-12-14), 23 were flagged and none was wrong: 15 for a
      # sink or tub counted differently in the two crops, 8 for a toilet half
      # hidden behind a vanity or wall. Every real case was a toilet, so sinks
      # and tubs are counted for the record only.
      HOLDS = %w[toilets bowls].freeze
      COUNT = {
        name: 'count_fixtures',
        description: 'Count the plumbing fixtures in a close-up of a room.',
        input_schema: {
          type: 'object',
          properties: FIXTURES.to_h { |f| [f, { type: 'integer' }] }
                              .merge('doubled' => { type: 'boolean', description: 'Something looks doubled or chopped: two toilets one in front of the other, a toilet with two bowls, a fixture cut off or pasted over.' },
                                     'odd' => { type: 'string', description: 'What looks doubled, chopped or odd, or "none".' }),
          required: FIXTURES + %w[doubled odd]
        }
      }.freeze
      COUNT_ASK = 'Count the toilets, the toilet bowls, the sinks and the bathtubs or shower pans in this close-up. ' \
                  'A badly edited photo can show two toilets, one standing in front of the other, a toilet with two ' \
                  'bowls, or a fixture chopped or pasted over. Count a reflection in a mirror or glass as nothing.'
      CHANGED = 6   # dE above which a pixel was redrawn, as the cut measures (Layer)
      CROP_PAD = 0.15

      def fixture_gate(verdict, photo, composite, surface)
        return verdict unless verdict['ok'] && FIXTURE_SURFACES.include?(Surfaces.category(surface))

        counted = count_fixtures(photo, composite) or return verdict
        verdict = verdict.merge('fixtures' => counted.except('cost_usd'), 'cost_usd' => (verdict['cost_usd'].to_f + counted['cost_usd']).round(4))
        added = counted['added']
        return verdict if added.empty?

        what = added == ['doubled'] ? "A fixture looks doubled or chopped (#{counted.dig('drawing', 'odd')})" :
                 "#{added.reject { |f| f == 'doubled' }.map { |f| f.delete_suffix('s') }.join(' and ').capitalize} added"
        verdict.merge('ok' => false, 'score' => [verdict['score'] || MIN_SCORE, 2].min, 'held_note' => verdict['note'],
                      'note' => "#{what}: the drawing has more on the floor than the photo.".first(300))
      end

      # => { 'added' => [...], 'photo' =>, 'drawing' =>, 'cost_usd' => } or nil when it could not run.
      def count_fixtures(photo, composite)
        box = changed_box(photo, composite) or return { 'added' => [], 'cost_usd' => 0.0, 'unchanged' => true }
        cost = 0.0
        before, after = [photo, composite].map do |img|
          result = Catalog::PriceBooks::ClaudeClient.call(
            system: 'You inspect photographs closely and count objects exactly.', tool: COUNT, max_tokens: 250, temperature: 0,
            content: [image(img.extract_area(*box)), { type: 'text', text: COUNT_ASK }]
          )
          cost += Catalog::PriceBooks::ClaudeClient.cost_of(result)
          result[:input].slice(*COUNT[:input_schema][:required])
        end
        added = HOLDS.select { |f| after[f].to_i > before[f].to_i }
        added << 'doubled' if after['doubled'] == true && before['doubled'] != true
        { 'added' => added, 'photo' => before, 'drawing' => after, 'box' => box, 'cost_usd' => cost.round(4) }
      rescue Catalog::PriceBooks::ClaudeClient::OutOfCredits => e
        Credits.claude_out!(e)
      rescue Catalog::PriceBooks::ClaudeClient::Error
        nil
      end

      # [left, top, width, height] around what the drawing changed, padded
      # (more above, where a toilet stands over its floor); nil when nothing did.
      def changed_box(photo, composite)
        changed = photo.colourspace(:lab).dE76(composite.colourspace(:lab)) > CHANGED
        return nil if changed.max.zero?

        left, top, width, height = changed.ifthenelse(255, 0).cast(:uchar).find_trim(threshold: 0, background: [0])
        return nil if width.zero? || height.zero?

        pad = (CROP_PAD * [width, height].max).round
        x = [left - pad, 0].max
        y = [top - (2 * pad), 0].max
        [x, y, [width + (2 * pad), photo.width - x].min, [height + (3 * pad), photo.height - y].min]
      end

      # [photo, photo with the layer laid over it], both Vips images.
      def composed(original_bytes, layer_bytes)
        photo = Surfaces.rgb(Vips::Image.new_from_buffer(original_bytes, ''))
        layer = Vips::Image.new_from_buffer(layer_bytes, '')
        layer = Layer.fit(layer, photo.width, photo.height) if layer.width != photo.width || layer.height != photo.height
        [photo, photo.composite2(layer, :over).extract_band(0, n: 3).cast(:uchar).copy(interpretation: :srgb)]
      end

      # The first check's request, given its image blocks (base64 here, links
      # in a batch). The photo comes first after the fixed instructions and is
      # marked for caching: every finish drawn on one photo shares that much,
      # about 1,250 tokens, read back at a tenth of the price.
      def request(photo_block, composite_block, sample_block, surface:, value:, pulls: nil, hex: nil, laid: false, photo_url: nil)
        sample_part = sample_block ? [{ type: 'text', text: "The factory's own sample of #{value}#{" (measured average color #{hex})" if hex}:" }, sample_block] : []
        { system: SYSTEM, tool: TOOL, max_tokens: 300, temperature: 0,
          content: [{ type: 'text', text: 'The photo as built:' }, photo_block, *sample_part,
                    { type: 'text', text: "The same photo with the #{surface} changed to #{value}. Is all of the visible " \
                                          "#{surface} in the new finish, evenly, with nothing else changed or added?" \
                                          "#{scope(surface, value, pulls, photo_url: photo_url)}#{match_rule(sample_block, hex, laid: laid)}" },
                    composite_block] }
      end

      SYSTEM = 'You check renderings for a home configurator before buyers see them. Judge only what a buyer would ' \
               'notice looking at the last image.'

      # => { 'score' =>, 'note' =>, 'ok' =>, 'cost_usd' => } from a call's result.
      # discount: 0.5 for a batch's answer.
      def first_verdict(result, discount: 1.0)
        score = result[:input]['score'].to_i
        { 'score' => score, 'note' => result[:input]['note'].to_s.strip.presence, 'ok' => score >= MIN_SCORE,
          'cost_usd' => (Catalog::PriceBooks::ClaudeClient.cost_of(result) * discount).round(4) }
      end

      # What counts as the surface, so other surfaces keeping their finish are
      # not marked down: a factory run's checks held back a brick backsplash
      # for not changing with the accent wall, and black appliance packages on
      # a kitchen whose appliances were already black.
      # pulls: drawn with new pulls too (Combos). Judged as only a cabinet
      # color, every one of the Delilah's was held back for added hardware
      # (2026-12-04): the pulls were replaced, as asked.
      # photo_url: the photo drawn on, so a line's own words for the surface
      # are the ones judged by (Surfaces.description).
      def scope(surface, value = nil, pulls = nil, photo_url: nil)
        described = Surfaces.describe(surface, photo_url)
        text = described ? " The #{surface} here means #{described}; anything else keeping its finish is correct." : ''
        if (look = OptionLook.wall_style(surface, value) || (OptionLook::METAL if Surfaces.metal_roof?(surface)))
          text += " It must now be #{look}. The old pattern left on any part of it is clearly wrong: score 2."
        elsif (look = OptionLook.checked(surface, value))
          text += " The option is #{value}: it must show #{look}. A different finish is clearly wrong: score 2."
        end
        text += fridge_layout(OptionLook.style(value.to_s)) if OptionLook.fridge?(surface, value) && surface.to_s.match?(OptionLook::APPLIANCES)
        text += BLACK_STAINLESS if value.to_s.match?(/black\s*(stainless|ss\b)/i)
        text += TWO_TONE if Surfaces.category(surface) == 'cabinets'
        text = "#{text} If the photo already showed this finish, little or no change is correct (score 4 or 5). An appliance " \
               'package may leave the range hood as it was.'
        return "#{text} #{PULLS_TOO % { pulls: pulls }}" if pulls

        "#{text} Anything added or doubled (a second pull or knob on a door, new hardware, a new object) is clearly wrong: score 2."
      end

      PULLS_TOO = 'The cabinet pulls are changed too, to %<pulls>s: every pull, knob and handle on the cabinets must now be ' \
                  '%<pulls>s, so pulls that look different from the photo\'s are correct. They stay one per place the photo ' \
                  'has one: a pull where the photo has none, a doubled, missing or half drawn pull, or a pull still in the ' \
                  'old finish is clearly wrong: score 2. Anything else added (a new object) is clearly wrong: score 2.'

      # The South Fork's kitchen (2026-12-04): painted cabinets round a wood
      # island, which keeps its wood. The check held every color back for it.
      # Lewistown run 46 (2026-12-14): the drawing now changes an island that
      # was in the cabinets' own finish (Trueview SURFACE_SCOPE), and the check
      # held a right one back saying the island should keep its original.
      TWO_TONE = ' In a two tone kitchen, an island base in a different finish from the other cabinets (wood under ' \
                 'painted cabinets) correctly keeps its own finish: that is not a flaw. An island base that was in the ' \
                 'same finish as the other cabinets in the photo changes with them: that is correct, and one left in the ' \
                 'old finish is a flaw.'

      # French door and side-by-side are the same full-width box and Tom is
      # fine showing one for the other: the image model seldom redraws the
      # doors of the photo's own refrigerator. A top-freezer is a narrower,
      # cheaper refrigerator, so it is never shown for a full-width one or
      # the other way round.
      # Black stainless photographs close to stainless, and Tom showed every
      # drawing held back only for that (2026-10-18): not worth a redraw.
      BLACK_STAINLESS = ' Black stainless steel photographs close to stainless steel: an appliance in a dark, smoky or ' \
                        'brushed stainless look is correct (score 4), and so is one that reads a little lighter than ' \
                        'the others; only a plainly bright silver appliance is wrong.'

      def fridge_layout(style)
        case style
        when 'top-freezer'
          ' It must be a top-freezer refrigerator (a freezer door on top of a larger fresh food door); a full-width ' \
            'side-by-side or French door refrigerator is clearly wrong: score 2.'
        when 'French door', 'side-by-side'
          ' A French door and a side-by-side refrigerator are both correct here, whichever the photo has; a narrow ' \
            'top-freezer refrigerator is clearly wrong: score 2.'
        else ''
        end
      end

      # Held back for a reason that is not a defect: Summit Park's Bay Port
      # bath held back every cabinet color but one for the cabinet reflected
      # in the mirror, and its siding for the shakes in the gable, which
      # Champion sells as a separate option. Saying so in the main question
      # moved other verdicts both ways on the hand-labelled set (29 of 36 right
      # fell to 26), so the main check stays as it is and only a drawing held
      # back for one of these reasons is asked again, with the reason set aside.
      FALSE_ALARM = /reflect|mirror|gable/i
      SET_ASIDE = 'That reason is not a defect here: a reflection in a mirror, window or glass is not the surface, and ' \
                  'shakes, board and batten or other cladding in a gable that differs from the main walls is a separate ' \
                  'surface, correctly left as it was.'

      RECONSIDER = {
        name: 'reconsider',
        description: 'Judge a rendering again with a mistaken objection set aside.',
        input_schema: {
          type: 'object',
          properties: {
            other_defect: { type: 'string', description: 'Any other visible defect (old finish left on the surface itself, the new finish on a neighboring surface, a color unlike the sample, anything added), or "none".' },
            acceptable: { type: 'boolean', description: 'With that objection set aside, a buyer would accept this as the named finish.' }
          },
          required: %w[other_defect acceptable]
        }
      }.freeze

      def reconsider(verdict, photo, composite, surface:, value:, sample:, hex:, pulls: nil, laid: false, photo_url: nil)
        return verdict if verdict['ok'] || !verdict['note'].to_s.match?(FALSE_ALARM)

        result = Catalog::PriceBooks::ClaudeClient.call(
          system: 'You check renderings for a home configurator before buyers see them. Be specific and skeptical.',
          tool: RECONSIDER, max_tokens: 400, temperature: 0,
          content: [{ type: 'text', text: 'The photo as built:' }, image(photo, cache: true), *sample_content(sample, value, hex),
                    { type: 'text', text: "The same photo with the #{surface} changed to #{value}. A first reviewer held it back: " \
                                          "\"#{verdict['note']}\" #{SET_ASIDE} Setting that reason aside, look again region by region." \
                                          "#{scope(surface, value, pulls, photo_url: photo_url)}#{match_rule(sample, hex, laid: laid)}" },
                    image(composite)]
        )
        input = result[:input]
        cost = Catalog::PriceBooks::ClaudeClient.cost_of(result)
        other = input['other_defect'].to_s.strip
        passed = input['acceptable'] == true
        verdict.merge('ok' => passed, 'reconsidered' => { 'acceptable' => passed, 'other_defect' => other.first(300) },
                      'note' => passed ? verdict['note'] : (other.match?(/\Anone\b/i) ? verdict['note'] : other.first(300)),
                      'cost_usd' => (verdict['cost_usd'].to_f + cost).round(4))
      rescue Catalog::PriceBooks::ClaudeClient::OutOfCredits => e
        Credits.claude_out!(e)
      rescue Catalog::PriceBooks::ClaudeClient::Error
        verdict
      end

      SECOND = {
        name: 'find_defects',
        description: 'Look for defects in a home photo rendered with one surface changed.',
        input_schema: {
          type: 'object',
          properties: {
            old_finish_left: { type: 'string', description: 'Any visible part of the named surface still in the original finish, or "none".' },
            spilled_onto: { type: 'string', description: 'Any neighboring surface painted in the new finish, or "none".' },
            added_or_changed: { type: 'string', description: 'Anything added, removed or reshaped that the option does not call for (hardware, fixtures, objects), or "none".' },
            color_matches_sample: { type: 'boolean', description: 'The new finish matches the sample (or, with no sample, the named finish).' },
            acceptable: { type: 'boolean', description: 'A buyer would accept this as the named finish: no defect above that they would notice.' },
            defect: { type: 'string', description: 'If not acceptable, the most visible defect in one short sentence.' }
          },
          required: %w[old_finish_left spilled_onto added_or_changed color_matches_sample acceptable]
        }
      }.freeze

      # The second look at a 4: skeptical, region by region. => { 'acceptable' =>,
      # 'defect' =>, ..., 'cost_usd' => }; acceptable nil when it could not run,
      # which leaves the first verdict standing.
      # The second look on a cut layer, region by region (Touchup.shade_set).
      def look_again(original_bytes, layer_bytes, surface:, value:, pulls: nil, sample: nil, hex: nil, photo_url: nil)
        photo, composite = composed(original_bytes, layer_bytes)
        second_look(photo, composite, surface: surface, value: value, pulls: pulls, sample: sample, hex: hex, photo_url: photo_url)
      end

      def second_look(photo, composite, surface:, value:, sample:, hex:, pulls: nil, laid: false, photo_url: nil)
        result = Catalog::PriceBooks::ClaudeClient.call(
          system: 'You inspect renderings for a home configurator. Be specific and skeptical: buyers will compare this ' \
                  'against the real home.',
          tool: SECOND, max_tokens: 500, temperature: 0,
          content: [{ type: 'text', text: 'The photo as built:' }, image(photo, cache: true), *sample_content(sample, value, hex),
                    { type: 'text', text: "The same photo after the #{surface} was changed to #{value}. Inspect it closely, " \
                                          "region by region, for defects before judging.#{scope(surface, value, pulls, photo_url: photo_url)}" \
                                          "#{match_rule(sample, hex, laid: laid) if laid}" },
                    image(composite)]
        )
        input = result[:input]
        defect = input['defect'].to_s.strip.presence ||
                 [input['old_finish_left'], input['spilled_onto'], input['added_or_changed']].map(&:to_s)
                                                                                                .find { |t| t.present? && !t.match?(/\Anone\b/i) }
        input.slice('old_finish_left', 'spilled_onto', 'added_or_changed', 'color_matches_sample', 'acceptable')
             .merge('defect' => defect&.first(300),
                    'cost_usd' => Catalog::PriceBooks::ClaudeClient.cost_of(result).round(4))
      rescue Catalog::PriceBooks::ClaudeClient::OutOfCredits => e
        Credits.claude_out!(e)
      rescue Catalog::PriceBooks::ClaudeClient::Error => e
        { 'acceptable' => nil, 'defect' => "Second look not run: #{e.message.first(120)}", 'cost_usd' => 0 }
      end

      def sample_content(sample, value, hex)
        return [] unless sample

        [{ type: 'text', text: "The factory's own sample of #{value}#{" (measured average color #{hex})" if hex}:" },
         image(Surfaces.rgb(Vips::Image.new_from_buffer(sample, '')))]
      end

      # The color a buyer is promised is the sample's, not whatever the name
      # suggests to the drawing model.
      #
      # laid: a tint, whose color is the sample's by arithmetic (only its
      # brightness follows the photo's light), so its hue is not judged. On
      # Lewistown run 46 (2026-12-13) Grey shutters (#515056) tinted on a
      # sage green single-wide measured neutral grey, 61 60 65 to 75 74 80,
      # and every check, the session's too, called them brown or mauve: grey
      # beside green looks warm. Turned down, they were drawn by the image
      # model, which then really did draw them brown, three times.
      #
      # laid may be the color as measured on the layer (laid_color), which is
      # then told too. Cavco Phoenix run 79 (2026-12-18): the rule alone did not
      # hold, for the API or for the session. 16 tints were turned down for
      # their hue: Reclaimed Wood on a white house under desert light was called
      # sage green and measured #adaaa0 against the sample's #bab6ab, Stockhorse
      # beside gray trim was called bright orange and measured #7c6450 against
      # #816854. Drawn by the image model instead, at a price, some came back as
      # planks and logs.
      def match_rule(sample, hex, laid: false)
        return '' unless sample
        return "#{LAID_RULE}#{measured_rule(laid, hex)}" if laid

        " The new finish must match the sample's color#{" (#{hex})" if hex} and pattern under the room's lighting. " \
          'A clearly different color or shade (cream or gray where the sample is bright white, dark wood where it is ' \
          "light, a different hue) is clearly wrong: score 2.#{PATTERN_RULE if hex}"
      end

      # The measured color is the sample's average, not a flat finish.
      # Mariner's Charwood accent wall (Clayton Epic, 2026-12-17) was held
      # for "a vertical shiplap texture rather than the smooth,
      # near-black (#313131) flat-panel look of the Charwood sample", and
      # the sample is grooved boards with wood grain.
      PATTERN_RULE = ' The measured color is the average of the sample, not a flat color: take the pattern (boards, ' \
                     'grooves, wood grain, stone, veining) from the sample picture, and do not mark the drawing down for ' \
                     'a pattern the sample has.'

      LAID_RULE = ' The new color was laid from the sample by arithmetic: its hue is the sample\'s, and only its brightness ' \
                  'follows the light in the photo. Do not judge its hue: beside a strong color (green siding) a neutral grey ' \
                  'can look brown or mauve. Judge coverage, edges and anything added; a clearly wrong lightness (white where the ' \
                  'sample is dark) is still wrong.'

      # cache: marks the block as the end of the part every check of this
      # photo shares (prompt caching; ignored below the 1,024 token minimum).
      def measured_rule(laid, hex)
        return unless laid.is_a?(String) && hex

        " Measured on this picture, the new color averages #{laid} and the sample is #{hex}. If it looks green, orange, blue or " \
          'pink to you, that is the colors around it, never a reason to score it down.'
      end

      # The average color of a layer where it covers fully, as hex; nil when
      # nothing is covered or it cannot be read.
      def laid_color(layer_bytes)
        layer = Vips::Image.new_from_buffer(layer_bytes, '')
        return nil unless layer.bands == 4

        solid = layer.extract_band(3) > 250
        share = solid.avg / 255.0
        return nil unless share.positive?

        format('#%02x%02x%02x', *(0..2).map { |b| (solid.ifthenelse(layer.extract_band(b), 0).avg / share).round.clamp(0, 255) })
      rescue Vips::Error
        nil
      end

      def image(img, cache: false)
        block = { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: Base64.strict_encode64(jpeg(img)) } }
        cache ? block.merge(cache_control: { type: 'ephemeral' }) : block
      end

      # What every check is shown: 1,000 pixels wide, JPEG quality 80.
      def jpeg(img)
        img.thumbnail_image(1000).jpegsave_buffer(Q: 80)
      end
    end
  end
end

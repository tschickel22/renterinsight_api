# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # Finds each surface in the original photo, once, and a layer is then
    # the drawing inside that outline only.
    #
    # Cutting by what the drawing changed kept everything the model touched
    # along the way: bar stools it removed, lawn and floor it redrew, so
    # layers bled and stacked layers seamed. The outline is the same for
    # every color of a surface, and a surface the photo does not show gets
    # no layer at all.
    #
    # The outline is found by having the image model paint the surface pure
    # magenta and keeping the magenta pixels: recoloring a named surface is
    # what it does best. Gemini's text segmentation was tried first; the
    # model Google now offers for it answered with garbled text and empty
    # outlines, which hid real surfaces.
    module Surfaces
      module_function

      VERSION = 14      # 1 text segmentation, 2 unchecked, 3 to 5 earlier checks, 6 overlapping, 7 roof took the gable, 8 two tries,
                        # 9 presence judged beside the overlay, 10 presence asked too strictly, 11 carried outlines,
                        # 12 edges by precedence and a check for spill onto neighbors (an outline whose description
                        # did not change is carried over, free), 13 cabinets up to the ceiling, spill sized,
                        # thin surfaces kept, 14 the crown molding on top of cabinets is the cabinets'
      MIN_FIT = 4       # Claude's 1 to 5: 4 allows a little overspill, never the wrong thing
      # Who paints an outline, try by try: the larger model twice, then Lite.
      # On 16 trial tints on staging (2026-10-15) the larger model's outlines
      # passed 9 against Lite's 7, covering shutters with no spill onto the
      # siding, at about $0.135 a try against $0.075; Lite is kept last because
      # on Bay Port's front the larger model was turned down three times where
      # Lite's outline had been accepted.
      PAINT_ORDER = %w[nb2 nb2 nb2-lite].freeze
      SEGMENT = 'segment' # an outline traced by Segment, ahead of the painters when it is on
      # Floors are Lite's: on production (2026-10-20) Lite painted 38 of the 39
      # floor outlines that passed, while the larger model left most of the
      # floor unpainted, spending both its tries on every one of the 48 that
      # failed. Retried on Cahaba's kitchen, it scored 2 twice again.
      PAINT_ORDER_BY_SURFACE = { 'flooring' => %w[nb2-lite nb2-lite nb2-lite] }.freeze
      MAGENTA = [255, 0, 255]
      MAGENTA_DE = 45   # CIE dE76 from pure magenta that still counts as painted
      RETRY_FAILED_AFTER = 30.minutes
      MIN_PRESENT = 0.003 # share of the photo; less is not really in it
      # Thin surfaces are thin: Brighton's corner posts scored 5 on 0.09% of
      # the photo and were thrown out as not there.
      # A floor is large: an outline of under 2% of the photo is a patch, not
      # the floor (a bath's 0.7% strip by the door).
      MIN_PRESENT_BY_SURFACE = { 'corner posts' => 0.0003, 'shutters' => 0.001, 'flooring' => 0.02 }.freeze

      def min_present(key)
        MIN_PRESENT_BY_SURFACE.fetch(key.to_s, MIN_PRESENT)
      end

      # [key, matches a finish's surface name, what to outline]
      # Wording changed without a version bump (the tub panel, and the South
      # Fork's two tone island, which keeps its wood, 2026-12-04):
      # a bump outlines every photo's cabinets again, paid; outlines made
      # since take the new wording, and so do the checks.
      CATEGORIES = [
        # Not a countertop: Clayton's "Bath Vanity Countertop" matched "vanit"
        # and was outlined, drawn and checked as the vanity cabinets (Epic,
        # 2026-12-17: every countertop came back unchanged and one painted
        # the cabinets instead). 111 drawings on production carried it.
        # Two tone pieces (Clayton Epic, 2026-12-17): outlines kept sweeping in
        # whatever stood near the cabinets in another finish. Voyage and DeSoto
        # took their green island and green back lowers with the wood uppers,
        # DeSoto the wood post beside its pantry, and baths the wood mirror
        # frames and a white tub front. Each was named in a turned down
        # outline's note or a drawing that painted it, so each is named here.
        # Clayton Buckeye (2026-12-17): 7 of its kitchens' outlines stopped
        # short of the crown, a side panel or the refrigerator surround, so a
        # clean white drawing was cut with the old oak or green showing there.
        ['cabinets', /\A(?!.*counter).*(?:cabinet|vanit|lav|hw )/i,
         'the cabinet doors, drawer fronts and cabinet boxes: every upper and lower cabinet, including the one above the ' \
         'range hood or microwave and any that rise to the ceiling, the crown molding and trim fitted on top of the ' \
         'cabinets (finished to match them), the side panels of every cabinet out to their edges, the panels and cabinets ' \
         'around and above a refrigerator, the toe kick, an island base (unless it is a different finish from the other cabinets, ' \
         'a two tone kitchen, where it keeps its own finish) and any vanity, down to the underside of the countertop, and ' \
         'in a bath the panel along the front of the tub where it is finished like the vanity. In a two tone kitchen ' \
         'take only the cabinets in the main finish: lower cabinets or an island painted another color (green, navy, ' \
         'black) keep their own finish and stay out. Not open shelves, mirror frames, wood posts, beams or door and ' \
         'window trim, even in the same wood, and not a tub front that is white or fiberglass. Not ' \
         'the crown molding where the walls meet the ceiling away from the cabinets. Not the countertop or its front edge (the band of countertop material facing the camera above ' \
         'the doors), appliances, sinks, stools, chairs or the floor'],
        # A refrigerator option on a photo with no refrigerator is skipped
        # rather than drawn and rejected (a side-by-side on a kitchen photo
        # that shows only the range).
        ['refrigerator', /refrigerator|\brefer\b|fridge/i, 'the refrigerator only. Not other appliances, cabinets or countertops'],
        ['appliances', /appliance/i,
         'the kitchen appliances: refrigerator, range or cooktop, range hood or over the range microwave, and dishwasher. Not cabinets or countertops'],
        ['countertop', /counter/i,
        # Clayton's Epic DeSoto bath (2026-12-17): with no lip on the vanity top,
        # the outliner ran about 100 px up the dark wall paneling behind the left
        # faucet and left a jagged front edge, so Calacatta was drawn twice as a
        # marble backsplash with a chipped edge. Outlined by hand (mask 5383).
         'the countertops: the top surface and its front edge facing the camera (the band of the same material above the ' \
         'cabinet doors), an island top, and any short backsplash lip of the same material, right up to ' \
         'the rim of each sink on all sides. Where the top meets the wall with no lip, stop at that line: wall ' \
         'paneling, paint or tile behind the faucets is not countertop, however dark. Not the sink or the cabinets'],
        ['backsplash', /backsplash/i,
         'the backsplash: the tile, brick or panel on the wall above the countertops, everywhere it runs (beside a window, ' \
         'behind the range up to the hood). Not the range, microwave, hood, outlets, window, cabinets or anything on the counter'],
        # Painted as "the floor", the painter covered a strip and stopped: 48 of
        # production's 92 floor outlines were turned down for what they left
        # out (the far end of the kitchen, the floor in front of the vanity).
        # Lewistown's 65f79712 bath (2026-12-14): the white shower pan behind
        # the glass was taken in, and the LX392 drawing laid plank in the shower.
        # Sapphire XL's bath (8f4bf386, same day): the outline covered the
        # toilet's base and tank and the tub's front, leaving out only the
        # lid, and two drawings in a row put a second toilet in that space.
        ['flooring', /floor|carpet/i,
         'the whole floor, every part of it that can be seen: from the bottom edge of the photo to where the floor meets ' \
         'the far walls, on both sides of the room, in front of and around an island or vanity, between cabinet runs, ' \
         'around a toilet or tub, under a table, and between chairs or bar stools, including a piece cut off from the rest ' \
         'by an island, a table or chairs. Not doors, door frames, walls, rugs, furniture legs, cabinets, ' \
         'appliances, a toilet (its bowl, base and tank), the front of a tub and its step, a tub or shower, or ' \
         'baseboards. The floor of a shower (its pan or base, often white, behind ' \
         'glass or a curb) is part of the shower, not the floor'],
        # A "Gable accent" (Timber Creek's shakes) is the outside gable, not a
        # wall inside: matched as an accent wall, shakes were drawn on baths.
        ['accent wall', /(?<!gable )accent|wall ?board/i,
         'one painted wall (plain drywall or wall panel) facing the camera, the largest one, from floor or countertop to ' \
         'ceiling. Exactly one wall. Never any part of a tub or shower surround (fiberglass, acrylic or tile) or its edge, ' \
         'trim or door frame, never tile, brick, stone or a backsplash, and not the ceiling, cabinets, windows, doors, ' \
         'mirrors, light fixtures or any other wall'],
        # Two-tone houses: KIT's Grand Manor 6013 has grey lap siding with navy
        # board and batten panels around its windows and gables. Outlined as
        # "the siding", the panels came in patchily and every siding color left
        # them blotched (2026-12-04). The second cladding is the accent's.
        # Leave out only the accent itself, not the wall section it sits on:
        # on Lewistown's 01f0cf3c (2026-12-14) the center bump-out has board
        # and batten above tan lap siding, the outline left the whole center
        # out, and all six siding colors kept a tan strip by the door.
        ['siding', /siding|shake/i,
         "the main house's main exterior wall siding: the cladding that covers most of its walls, on every wall in view. " \
         'Where the walls also have a second cladding in another color or pattern (board and batten or vertical panels, ' \
         'shakes or scallops), leave that out: it is an accent. Leave out only the accent itself: lap siding in the ' \
         'main color below, above or beside it, on the same wall section, is main siding and goes in. Not trim, ' \
         'windows, doors, roof, skirting, porch or neighboring houses'],
        # Not outlined itself: the siding's and the accent's outlines joined (WallStyles).
        ['wall style', /wall style/i,
         "the main house's exterior walls, every section of them: the main siding and any accent band, bay or gable in another " \
         'color. Only the pattern of the walls changes (grooved panels, lap boards, battens); each section keeps its own color. ' \
         'Not trim, windows, doors, roof, skirting or porch'],
        ['shutters', /shutter/i, 'the window shutters on the main house'],
        ['shingles', /shingle|roof/i,
         "only the sloped roof planes of the main house that are covered in asphalt shingles, above the gutters and eaves. " \
         'The triangular gable wall under the roof peak (often covered in shakes or siding) is a wall, not roof: leave it ' \
         'as it is, along with the trim, fascia and gutters'],
        ['corner posts', /corner post/i,
         "the narrow vertical trim boards at the outside corners of the main house's walls. Not porch posts, columns or downspouts"],
        # Outlined so a siding color leaves it as it was (cut out of the
        # siding, PRECEDENCE), and drawn for a gable option ("Gable accent").
        # Clayton Buckeye's fronts are one vertical siding in two colors, and
        # "vertical siding, wherever it is" took every wall: on Bryce and
        # Sequence (2026-12-17) the accent covered 0.116 and 0.057 of the photo
        # where the accent bays are 0.050 and 0.016, passed its check at 4, and
        # cut out of the siding left it nearly nothing. Joshua's did the same.
        # On six more of its photos the outline stopped where the eave's shadow
        # starts, and the top of the accent kept its old color.
        # Cavco Phoenix's sample house (2026-12-18): the gable was cut off level
        # 8 to 17 of 768 pixels above its trim board and passed at 5, so all 19
        # colors left a white strip. Outlined by hand (mask 5384).
        ['gable cladding', /gable/i,
         'wall cladding of the main house that differs from its main siding in pattern or color: shakes, scallops, board ' \
         'and batten or vertical siding, wherever it is: in the triangular gable under the roof peak, above the porch, or ' \
         'as panels around and above windows. Whole panels of it, not just the trim boards around them. Where every wall ' \
         'has the same pattern, it is only the sections in the contrasting color (a bay, an entry section), each from ' \
         'the roof down to the skirting, with the part in the shade of the roof overhang up to the soffit; a gable runs all the way ' \
         'down to the trim board or porch roof it sits on, out into both lower corners; the color on most of the walls is the main siding and stays out. Never every ' \
         'wall of the front. Not the main siding, trim, roof, windows, doors or vents']
      ].freeze

      def category(surface)
        CATEGORIES.find { |_, re, _| surface.to_s.match?(re) }&.first
      end

      # Pulls and knobs are drawn inside the cabinets' outline, but checked
      # as hardware: described as the cabinets, the check asked whether the
      # doors were "in Black Bar".
      HARDWARE = /\bpulls?\b|\bknobs?\b|hardware/i
      HARDWARE_TEXT = 'the cabinet pulls and knobs: the handles on every cabinet door and drawer. The doors, drawer ' \
                      'fronts and cabinet boxes keep their own finish'

      def hardware?(surface)
        surface.to_s.match?(HARDWARE)
      end

      # A metal roof is drawn inside the shingles' outline (the same roof),
      # but asked for and checked as metal: the shingles' words say asphalt.
      METAL_ROOF = /metal roof/i
      METAL_ROOF_TEXT = 'the sloped roof planes of the main house, above the gutters and eaves, now in standing seam metal ' \
                        'panels: no shingle courses may be left. The gable wall under the roof peak, trim, fascia and gutters ' \
                        'are not roof'

      def metal_roof?(surface) = surface.to_s.match?(METAL_ROOF)

      # What a finish's surface covers in a photo, in words. photo_url: the
      # photo it is drawn on, so a line's own words for the surface are used.
      def describe(surface, photo_url = nil)
        return HARDWARE_TEXT if surface.to_s.match?(HARDWARE)
        return METAL_ROOF_TEXT if metal_roof?(surface)

        key = category(surface) or return nil
        description(key, photo_url)
      end

      # A surface's words for outlining and checking: the line's own, when the
      # line that photo belongs to describes it (surface_notes), else ours.
      # Clayton's Epic Journey and Epic Experience (2026-12-17): their
      # "Kitchen Accent Wall" (Cottage Stone, Charwood) is the stone-look or
      # wood-look panel behind the range. Ours says one painted wall, never
      # stone or a backsplash, so all five Epic kitchens run that night were
      # outlined on the plain walls (masks 4925, 4931, 4940, 4952, 4958).
      def description(key, photo_url = nil)
        line_note(key, photo_url) || CATEGORIES.find { |k, _, _| k == key }&.last
      end

      # surface_notes on the published book of the plant whose models show
      # this photo (Catalog::UnpricedLine loads it from the line's spec).
      def line_note(key, photo_url)
        return nil if key.blank? || photo_url.blank?

        factory_ids = CatalogPlanVariant.joins(:catalog_plan)
                                        .where("catalog_plan_variants.media -> 'photos' @> ?", [{ url: photo_url }].to_json)
                                        .distinct.pluck('catalog_plans.factory_id').compact
        return nil if factory_ids.empty?

        CatalogPriceBook.where(factory_id: factory_ids, status: 'published').order(:id)
                        .filter_map { |b| b.metadata.to_h.dig('surface_notes', key).presence }.first
      end

      # The mask record for a photo and surface, finding it on first use.
      # nil for a surface no category covers (the layer falls back to the
      # change-based cut).
      def mask_for(source_url, source_bytes, surface)
        key = category(surface) or return nil
        return WallStyles.mask_for(source_url, source_bytes) if key == WallStyles::KEY

        found = TruebuildSurfaceMask.find_by(source_url: source_url, surface: key, version: VERSION)
        return found if found && !retry_due?(found)
        return found if found && found.status == 'failed' && !claim(found)

        if found && rejected?(found)
          # Claude found the surface but turned the outline down: outline it
          # again, told why, a few times before taking it as not drawable.
          # One job claims it; the others drawing this surface now skip, and
          # are drawn again once the new outline passes.
          return found unless claim(found)

          found.destroy!
          # The old outline is gone and its count with it, so this one cannot
          # stop halfway and wait for a session (OutlineChecks): the API checks it.
          fresh = OutlineChecks.straight_through do
            find!(source_url, source_bytes, key, correction: found.error, tries: found.usage['tries'].to_i + 1)
          end
          redraw_skipped(source_url, key) if fresh.present?
          return fresh
        end
        found&.destroy!
        carried_over(source_url, key) || find!(source_url, source_bytes, key)
      rescue ActiveRecord::RecordNotUnique
        TruebuildSurfaceMask.find_by(source_url: source_url, surface: key, version: VERSION)
      end

      # Lite's painting and Claude's judging both vary run to run: Bay Port's
      # backsplash scored 4 once and 2 twice. A third try costs about 5 cents.
      OUTLINE_ATTEMPTS = 3
      # One try, then a person looks (OutlineReview). The check turned good
      # outlines down and its own retries made them worse: the South Fork
      # kitchen's took the dining chairs and the two tone island (2026-12-04,
      # Tom: try once, then review; cleaner and cheaper).
      AUTO_ATTEMPTS = 1

      # Paints, measures and checks the outline; a rejected outline of a
      # surface that is there is painted once more with Claude's note on what
      # was wrong ("it included the microwave").
      # What an outline was made from: a version bump for one surface keeps
      # the others' accepted outlines rather than drawing them again.
      def digest(key, description = CATEGORIES.find { |k, _, _| k == key }.last)
        Digest::SHA256.hexdigest(description + paint_prompt('x'))[0, 16]
      end

      def carried_over(source_url, key)
        old = TruebuildSurfaceMask.where(source_url: source_url, surface: key, status: 'done').where('version < ?', VERSION)
                                  .order(version: :desc).find { |m| m.present? && m.usage['digest'] == digest(key, description(key, source_url)) }
        return nil unless old

        # Carried outlines get the presence question too: it is new since some were made.
        seen = presence(rgb(Vips::Image.new_from_buffer(Trueview.fetch_source(source_url)[:bytes], '')), key,
                        description(key, source_url))
        TruebuildSurfaceMask.create!(old.attributes.except('id', 'created_at', 'updated_at')
                                        .merge('version' => VERSION, 'coverage' => seen['present'] ? old.coverage : 0,
                                               'error' => seen['present'] ? old.error : seen['note'],
                                               'usage' => old.usage.merge('carried_from' => old.id, 'presence' => seen)))
      end

      # A reviewer flagged this outline: outline it again with their note,
      # then cut every drawing of that surface in the photo again (free).
      def redo!(mask, note)
        source = Trueview.fetch_source(mask.source_url)
        once = mask.usage.slice('pattern_redo', 'coverage_redo')
        # The new outline is saved where this one is: kept to put back.
        kept = mask.attributes.except('id', 'created_at', 'updated_at')
        old_png = mask.present? ? Trueview.fetch_source(mask.mask_url)[:bytes] : nil
        mask.destroy!
        begin
          fresh = find!(mask.source_url, source[:bytes], mask.surface, correction: note)
        rescue StandardError
          # A dropped connection or no credits: the old outline goes back
          # before the error is passed on. Bryce's siding (Clayton Buckeye,
          # 2026-12-17) lost its outline to one ECONNRESET.
          TruebuildSurfaceMask.create!(kept) unless TruebuildSurfaceMask.exists?(source_url: mask.source_url, surface: mask.surface, version: VERSION)
          raise
        end
        # A working outline is replaced only by one that passes its check.
        # Run 38 (2026-12-06) redid seven kitchens' cabinet outlines, all
        # seven new ones were turned down, and every cabinet drawing there
        # was cut again to nothing: the old outline stays, and its drawings.
        if old_png && !(fresh.persisted? && fresh.present?)
          # Put the old file back only where the new one was written over it.
          Trueview.store_bytes(old_png, 'image/png', mask_key(mask.source_url, mask.surface)) if fresh.mask_url == kept['mask_url']
          fresh.destroy! if fresh.persisted?
          return TruebuildSurfaceMask.create!(kept.merge('usage' => kept['usage'].except('redo_pending')
                                                                      .merge(once).merge('redo_turned_down' => Time.current.iso8601)))
        end
        # Redone for a pattern (Patterns) or a missed part (Touchup): never
        # again for the same reason, or it could loop.
        fresh.update_columns(usage: fresh.usage.merge(once)) if once.any? && fresh.persisted?
        # Held-back drawings too: a wrong outline is often why they were held.
        # A finish the model no longer offers is left as it is: on Lewistown
        # (2026-12-14) the retired "Board and Batten Siding" set was cut again
        # with the siding, work no buyer can see.
        offered = Hash.new { |h, id| h[id] = offered_keys(id) }
        TruebuildRender.where(source_url: mask.source_url, purpose: 'layer', status: %w[done rejected]).where.not(image_url: nil)
                       .select { |r| category(r.selection.first&.dig('surface')) == mask.surface }
                       .select { |r| offered[r.catalog_plan_variant_id].nil? || offered[r.catalog_plan_variant_id].include?(r.selection_key) }
                       .each do |old|
          old.update!(status: 'superseded')
          # Cut on its own job, not sent with a batch: a cut needs no image
          # model, and a batch run that had ended never sent the ones it
          # claimed (Jessup run 15 left 15). inherited_usd: the drawing's own
          # cost, carried in cost_usd but already counted on the old row.
          TruebuildRender.create!(old.attributes.except('id', 'created_at', 'updated_at', 'layer_url', 'mask_coverage', 'lab_run')
                                     .merge(laid_on_photo?(old) ? lay_again(old) : cut_again(old)))
                         .tap { |r| TruebuildRenderJob.set(queue: :low).perform_later(r.id) }
        end
        fresh
      end

      # The finishes a model offers now, by selection key; nil when the model
      # is gone (its drawings are then left to whoever retired it).
      def offered_keys(variant_id)
        variant = CatalogPlanVariant.find_by(id: variant_id)
        variant && Buyer.new(nil, variant).plan.to_set { |p| p[:key] }
      end

      # A color laid on the photo (Tint) or a grain moved from it (Recolor)
      # covers only the outline it was laid on. Cut again from that image on
      # a new outline, whatever the old outline missed stays in its old finish:
      # the right wall of KIT's Grand Manor 6013 stayed blue in two siding
      # colors after its outline was fixed (2026-12-04). Laid again instead,
      # for the price of its check; a drawing by the image model covers the
      # whole photo and is still cut again for free.
      LAID_ON_PHOTO = %w[tinted recolored].freeze
      LAID_DROPS = %w[tinted tint_hex tint_note recolored recolor_swatch recolor_note
                      check outlined mask_version recut_from inherited_usd].freeze

      def laid_on_photo?(render)
        LAID_ON_PHOTO.any? { |k| render.usage[k] } || %w[tint recolor].include?(render.model)
      end

      def lay_again(old)
        { 'status' => 'queued', 'image_url' => nil, 'error' => nil,
          'usage' => old.usage.except(*LAID_DROPS, *RECUT_DROPS).merge('laid_again_from' => old.id) }
      end

      def cut_again(old)
        { 'status' => 'queued',
          'usage' => old.usage.except('mask_version', *RECUT_DROPS).merge('recut_from' => old.id, 'inherited_usd' => old.cost_usd.to_f) }
      end

      # A batch drawing's bookkeeping, not carried onto its re-cut.
      RECUT_DROPS = %w[batch batch_claim batch_name batch_box batch_model batch_drawn awaiting_check job_id inherited_usd].freeze

      OUTLINE_TRIES = 1 # outlined once; a turned down outline waits for review (OutlineReview), not another try

      # The surface is in the photo, but every attempt at its outline was
      # turned down: stored as no outline, so every color was skipped as "not
      # in this photo" and nothing tried again outside a factory run.
      def rejected?(mask)
        mask.status == 'done' && mask.coverage.to_f.zero? && Array(mask.usage['attempts']).last.to_h['present'] == true
      end

      # Worth another outline now: an error (not framing) or a rejection,
      # half an hour on, within OUTLINE_TRIES.
      def retry_due?(mask)
        return false if mask.updated_at > RETRY_FAILED_AFTER.ago
        return !mask.error.to_s.include?('framing') if mask.status == 'failed'

        rejected?(mask) && mask.usage['tries'].to_i + 1 < OUTLINE_TRIES
      end

      # Made or accepted by a person (hand_made, hand_accepted in usage):
      # left alone by the automatic redo (Patterns).
      def by_hand?(mask)
        mask.usage['hand_made'].present? || mask.usage['hand_accepted'].present?
      end

      # Due for another outline now, whenever it was turned down.
      def make_due!(mask)
        mask.update_columns(updated_at: (RETRY_FAILED_AFTER + 1.minute).ago)
      end

      # Only one job outlines a surface again: the one whose update moves it.
      def claim(mask)
        TruebuildSurfaceMask.where(id: mask.id, updated_at: mask.updated_at).update_all(updated_at: Time.current) == 1
      end

      # Drawings of this surface skipped as "not in this photo" while it had
      # no outline: set aside, so the model's next queue draws them.
      def redraw_skipped(source_url, key)
        # Also those that waited for this outline (Trueview.prepare).
        waited = TruebuildRender.where(status: 'failed').where('error LIKE ?', 'Not drawn: outline waiting%')
        rows = TruebuildRender.where(source_url: source_url, purpose: 'layer', status: 'skipped').or(waited.where(source_url: source_url, purpose: 'layer')).to_a
                              .select { |r| category(r.selection.first&.dig('surface')) == key }
        TruebuildRender.where(id: rows.map(&:id)).update_all(status: 'superseded', updated_at: Time.current)
        variants = rows.filter_map(&:catalog_plan_variant_id).uniq
        CatalogPlanVariant.where(id: variants).find_each do |v|
          run = TruebuildFactoryRun.find_by(id: rows.find { |r| r.catalog_plan_variant_id == v.id }&.usage&.dig('factory_run_id'))
          Buyer.new(nil, v).queue_missing!(run: run&.status == 'running' ? run : nil)
        end
      end

      # A trial outline of a surface painted by another image model, kept
      # apart from the real one ("siding@nb2"), so a lab trial can compare the
      # two without changing what buyers' drawings are cut by.
      def trial_mask(source_url, source_bytes, surface, painter)
        key = category(surface) or return nil
        label = "#{key}@#{painter}"
        TruebuildSurfaceMask.find_by(source_url: source_url, surface: label, version: VERSION) ||
          find!(source_url, source_bytes, key, painter: painter, record_as: label)
      end

      def find!(source_url, source_bytes, key, correction: nil, tries: 0, painter: nil, record_as: nil)
        description = description(key, source_url)
        image = rgb(Vips::Image.new_from_buffer(source_bytes, ''))
        accent_mask = key == 'siding' && !painter ? mask_for(source_url, source_bytes, 'gable cladding') : nil
        accent = accent_image(accent_mask)
        accent_unshown = accent.nil? && !accent_mask.nil? && rejected?(accent_mask)
        spent = 0.0
        attempts = []
        mask = verdict = result = nil
        order = painter ? [painter] * OUTLINE_ATTEMPTS : PAINT_ORDER_BY_SURFACE.fetch(key, PAINT_ORDER).first(AUTO_ATTEMPTS)
        # Traced as data first (Segment), the image model only when that fails its check.
        segmented = painter.nil? && Segment.enabled?
        order = ([SEGMENT] * Segment::ATTEMPTS) + order if segmented
        segment_tries = step = 0
        keeping = record_as ? ->(_, &paint) { paint.call } : ->(n, &paint) { OutlineChecks.trace(source_url, key, n, &paint) }
        order.each do |painter_key|
          step += 1
          segment_tries += 1 if painter_key == SEGMENT
          note = attempts.last&.dig('note') || correction
          # Kept while a Claude Code session checks it, and read back then (OutlineChecks).
          tried = keeping.call(step) { trace_once(painter_key, source_url, source_bytes, image, key, description, note) }
          spent += tried[:cost_usd].to_f
          next attempts << tried[:attempt] if tried[:attempt]

          result = { model: tried[:model] }
          mask = tried[:mask]
          asked = [source_url, key, step] unless record_as
          verdict = (mask.avg / 255.0).positive? ? check(image, mask, key, description, accent: accent, accent_unshown: accent_unshown, asked: asked) : { 'present' => false, 'fit' => 0 }
          spent += verdict['cost_usd'].to_f
          if CUT_AND_LOOK_AGAIN.include?(key)
            mask, verdict, again_usd = settle_spill(mask, image, source_url, source_bytes, key, description, verdict, asked: asked)
            spent += again_usd
          end
          attempts << verdict.merge('by' => painter_key)
          break if !verdict['present'] || verdict['fit'].to_i >= MIN_FIT
        end
        # Every segmentation try failed to run and no painter was reached.
        raise Trueview::Error, 'Nothing outlined' if mask.nil?
        # A wrong outline would paint the wrong thing in every color: no
        # layer for that surface is better. An absent surface is no layer too.
        coverage = verdict['present'] && verdict['fit'].to_i >= MIN_FIT ? (mask.avg / 255.0).round(4) : 0
        # A file of its own each time: two jobs outlining one photo at once
        # shared a file, and the one whose record was refused as a duplicate
        # still wrote over the other's. Sequence's accent (2026-12-17) was
        # recorded and checked at 0.026 of the photo; its file held 0.057.
        url = Trueview.store_bytes(mask.pngsave_buffer(compression: 9), 'image/png',
                                   mask_key(source_url, record_as || key).sub(/\.png\z/, "-#{SecureRandom.hex(4)}.png"))
        TruebuildSurfaceMask.create!(source_url: source_url, surface: record_as || key, version: VERSION, mask_url: url, coverage: coverage,
                                     model: result[:model], error: verdict['note'].presence,
                                     usage: { 'cost_usd' => spent.round(4), 'attempts' => attempts.map { |a| a.except('cost_usd') },
                                              'digest' => (digest(key, description) unless correction), 'tries' => (tries if tries.positive?),
                                              'segment_tries' => (segment_tries if segmented),
                                              'outliner' => (attempts.last&.dig('by') if segmented) }.compact)
                            .tap { OutlineChecks.settled!(source_url, key) unless record_as }
      rescue Credits::Out
        raise # no outline stored: outlined once credits are back
      rescue Catalog::PriceBooks::ClaudeClient::OutOfCredits => e
        Credits.claude_out!(e)
      rescue Trueview::Error, Vips::Error, Catalog::PriceBooks::ClaudeClient::Error => e
        OutlineChecks.settled!(source_url, key) unless record_as
        TruebuildSurfaceMask.create!(source_url: source_url, surface: record_as || key, version: VERSION, status: 'failed', error: e.message.first(500))
      end

      # One try at an outline, painted and cleaned up, not checked yet:
      # { mask:, model:, cost_usd: }, or { attempt:, cost_usd: } when a
      # segmentation gave nothing to check (the next painter is asked).
      def trace_once(painter_key, source_url, source_bytes, image, key, description, note)
        aspect = image.width.to_f / image.height
        if painter_key == SEGMENT
          traced = begin
            Segment.outline(source_bytes, image.width, image.height, key, description, note: note)
          rescue Trueview::Error, Timeout::Error, Net::ReadTimeout, Net::OpenTimeout => e
            return { attempt: { 'present' => true, 'fit' => 0, 'note' => nil, 'by' => SEGMENT, 'error' => e.message.first(200) }, cost_usd: 0.0 }
          end
          cost = traced[:cost_usd]
          # Nothing traced is not proof the surface is absent: the image model is asked next.
          unless traced[:mask].avg.positive?
            return { attempt: { 'present' => true, 'fit' => 0, 'note' => nil, 'by' => SEGMENT, 'empty' => true }, cost_usd: cost }
          end

          model = traced[:model]
          mask = without_others(traced[:mask], source_url, key)
        else
          spec = MODELS.fetch(painter_key)
          result = Providers::Gemini.edit(spec, { bytes: source_bytes, mime: 'image/jpeg' }, paint_prompt(description, note), aspect: aspect)
          cost = Trueview.cost(spec, result[:usage])
          raise Trueview::Error, 'The model changed the framing while outlining' if Trueview.reframed_by(result, aspect) > Trueview::FRAMING_TOLERANCE

          model = result[:model]
          # Painted by the same models as the drawings, so as far off the photo (LineUp): production's
          # outlines on 26 photos (2026-12-18) lay 2 to 7 rows high, Lite's 5 to 7 low in the bottom half.
          painted = LineUp.fix(result[:bytes], source_bytes)
          mask = without_others(magenta(Vips::Image.new_from_buffer(painted, ''), image.width, image.height), source_url, key)
        end
        mask = onto_edges(mask, image) if ONTO_EDGES.include?(key)
        mask = main_parts(mask, image) if MAIN_PARTS_ONLY.include?(key)
        mask = without_lap(mask, image) if key == 'gable cladding'
        mask = without_others(grow_same_color(mask, image), source_url, key) if GROW_SAME.include?(key)
        # Filled, then cut again: a hole that is a higher surface (the gable band) stays theirs.
        mask = without_others(fill_same_holes(mask, image), source_url, key) if FILL_SAME_HOLES.include?(key)
        { mask: mask, model: model, cost_usd: cost }
      end

      # Surfaces that share pixels: an appliance package changes the
      # refrigerator too.
      # A wall style is the walls, body and accent both (WallStyles).
      SHARED = { 'refrigerator' => ['appliances'], 'appliances' => ['refrigerator'],
                 'wall style' => ['siding', 'gable cladding'] }.freeze

      # Where two surfaces meet, the edge belongs to the one earlier here,
      # whichever was outlined first. First come had Aspire 082's cabinets
      # take the countertop's front edge (white doors under a white and grey
      # counter), so every countertop left the edge in the old finish and
      # every cabinet color painted over it. Light colors side by side are
      # where the painter cannot see an edge, so the order decides, not it.
      #
      # The gable cladding (a second cladding: board and batten, shakes) comes
      # before the siding. KIT's Grand Manor 6013 (2026-12-04): the siding
      # outline took in the navy board and batten, the check passed it, and
      # only tints held the accent back; drawn colors painted over it. Cut out
      # of the siding, that outline matched the hand fix at 0.865 overlap
      # (0.715 as drawn). An accent outline that is only trim lines claims
      # nothing (Tint.lines_only?): it would leave stripes of old siding.
      PRECEDENCE = ['countertop', 'backsplash', 'refrigerator', 'appliances', 'cabinets', 'flooring', 'accent wall',
                    'shutters', 'corner posts', 'shingles', 'gable cladding', 'siding'].freeze

      # Staging and production write to the same bucket and outline the same
      # catalog photos. One path for both let either side overwrite the
      # other's outline for a shared photo, so each side gets its own folder.
      def mask_key(source_url, surface)
        "truebuild/trueview/masks/#{deploy_env}/#{Digest::SHA256.hexdigest(source_url)[0, 16]}-#{surface.parameterize}-v#{VERSION}.png"
      end

      def deploy_env
        return 'staging' if Rails.env.staging? || ENV['RENDER_SERVICE_NAME'].to_s.include?('staging')

        Rails.env.to_s
      end

      def outranks?(key, other)
        (PRECEDENCE.index(key) || PRECEDENCE.size) < (PRECEDENCE.index(other) || PRECEDENCE.size)
      end

      # Surfaces never overlap: whatever an accepted outline of a surface that
      # outranks this one covers is not this one. Bay Port's backsplash took
      # in the cabinets' edges and the accent wall ran onto the cabinets.
      def without_others(mask, source_url, key)
        blocked = claimed_above(source_url, key, mask.width, mask.height)
        blocked ? (blocked > 127).ifthenelse(0, mask).cast(:uchar) : mask
      end

      # The pixels surfaces that outrank key hold in this photo, as one 0/255
      # image of the given size, or nil. Used again when a layer is cut, so an
      # outline made before an outranking one never paints over its edge.
      def claimed_above(source_url, key, width, height)
        others = TruebuildSurfaceMask.where(source_url: source_url, version: VERSION, status: 'done')
                                     .where.not(surface: [key, *SHARED[key]]).select { |o| o.present? && outranks?(o.surface, key) }
        return nil if others.empty?

        held = others.filter_map do |other|
          o = Vips::Image.new_from_buffer(Trueview.fetch_source(other.mask_url)[:bytes], '')
          o = o.extract_band(0) if o.bands > 1
          next if other.surface == 'gable cladding' && Tint.lines_only?(o)

          Layer.fit(o, width, height)
        end
        return nil if held.empty?

        held.reduce { |a, b| (a > 127) | (b > 127) }.ifthenelse(255, 0).cast(:uchar)
      end

      # What an outline may spill onto, for the check to name. Spill onto a
      # surface that outranks this one is harmless (the cut leaves it to
      # that surface); spill onto anything else turns the outline down.
      SPILL_TARGETS = ['none', 'countertop', 'backsplash', 'refrigerator', 'appliances', 'cabinets', 'flooring', 'accent wall',
                       'tub or shower surround', 'toilet', 'another wall', 'ceiling', 'trim, door or window frame',
                       'sink or faucet', 'furniture or decor', 'siding', 'shutters', 'shingles', 'other'].freeze

      CHECK_TOOL = {
        name: 'judge_outline',
        description: 'Judge whether the magenta area is exactly the named surface.',
        input_schema: {
          type: 'object',
          properties: {
            present: { type: 'boolean', description: 'Looking ONLY at the first image (the untouched photo): it really shows this surface.' },
            fit: { type: 'integer', minimum: 1, maximum: 5,
                   description: '5 exact; 4 the surface with only small overspill onto neighbors (a few pixels of a stool, a sliver ' \
                                'of trim); 3 mostly the surface but a clearly visible extra area; 2 a large part is something else; ' \
                                '1 the wrong thing' },
            spills_onto: { type: 'string', enum: SPILL_TARGETS,
                           description: 'If the magenta covers part of a neighboring surface, which one (the largest); "none" ' \
                                        'if it does not.' },
            spill_size: { type: 'string', enum: %w[none slight clear],
                          description: 'slight: a thin sliver or a few small spots a buyer would not notice; clear: an area a buyer ' \
                                       'would see painted wrong.' },
            misses: { type: 'string',
                      description: 'A clearly visible part of the surface left out of the magenta, in a few words ("the ' \
                                   'cabinet above the microwave", "the floor left of the vanity"), or "none".' },
            miss_size: { type: 'string', enum: %w[none slight clear],
                         description: 'slight: a small or distant part a buyer would hardly notice left in the old finish ' \
                                      '(a sliver of floor in the far background); clear: a part a buyer would see.' },
            walls: { type: 'integer', description: 'For an accent wall only: how many separate walls the magenta covers.' },
            note: { type: 'string', description: 'One short sentence: what is wrong, if anything.' }
          },
          required: %w[present fit]
        }
      }.freeze

      # Claude looks at the photo and the outline over it and says whether
      # the outline is the surface, and whether the photo shows it at all.
      # Asked for shutters on a house with none, Lite painted shutter-shaped
      # strips beside the windows, and filled in magenta they looked like
      # shutters; presence is judged on the untouched photo alone. A yes or
      # no on the outline was either too lenient or, asked to be strict,
      # rejected cabinets over a few pixels of stool, so it is a 1 to 5 fit.
      PRESENCE_TOOL = {
        name: 'judge_presence',
        description: 'Say whether the photo shows the named surface.',
        input_schema: {
          type: 'object',
          properties: { present: { type: 'boolean' }, note: { type: 'string', description: 'One short sentence.' } },
          required: ['present']
        }
      }.freeze

      def look(img)
        Base64.strict_encode64(img.thumbnail_image(1000).jpegsave_buffer(Q: 80))
      end

      # Asked of the untouched photo alone. With a painted outline beside it,
      # Claude twice took shutter-shaped paint on Bay Port (which has no
      # shutters) for shutters.
      def presence(image, key, description)
        result = Catalog::PriceBooks::ClaudeClient.call(
          system: 'You look at photos of manufactured homes for a home configurator. Answer only from what is visible.',
          tool: PRESENCE_TOOL, max_tokens: 200, temperature: 0,
          content: [{ type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: look(image) } },
                    { type: 'text', text: presence_question(key, description) }]
        )
        result[:input].slice('present', 'note')
                      .merge('cost_usd' => Catalog::PriceBooks::ClaudeClient.cost_usd(result[:input_tokens], result[:output_tokens]).round(4))
      end

      # A house with a second cladding (KIT's Grand Manor 6013, 2026-12-04:
      # grey lap siding with navy board and batten). Shown only the magenta,
      # the check took the navy panels for lap siding left out and scored even
      # the hand-fixed outline 2 ("the upper siding is missing"); its retry
      # note then had the painter take in the panels. So the accent is
      # outlined first (it is cut out of the siding, PRECEDENCE) and shown to
      # the check in cyan: then both the hand fix and the cut trial outline
      # scored 4, and the check named the trial's real gap (the right wall).
      def accent_outline(source_url, source_bytes)
        accent_image(mask_for(source_url, source_bytes, 'gable cladding'))
      end

      def accent_image(accent)
        return nil unless accent&.status == 'done' && accent.present?

        img = Trueview.mask_image(accent)
        img = img.extract_band(0) if img.bands > 1
        Tint.lines_only?(img) ? nil : img
      rescue Trueview::Error, Vips::Error
        nil
      end

      def two_tone?(source_url, source_bytes) = !accent_outline(source_url, source_bytes).nil?

      # Lewistown's 01f0cf3c (2026-12-14): the outline left out the tan lap
      # below a board and batten section along with it, and the check passed
      # it at 5 ("correctly leaving out the accent"): name that case.
      ACCENT_SHOWN = ' The cyan area is a second cladding (an accent) outlined on its own: it is not siding, and ' \
                     'leaving it out of the magenta is right. Count as missed only main siding that is neither ' \
                     'magenta nor cyan, such as lap siding in the main color below or beside the accent that was ' \
                     'left out with it.'

      # An accent Claude found but whose outline it turned down has nothing to
      # show in cyan, and shown only the magenta the check took the accent for
      # missed siding: Clayton Buckeye's run 61 (2026-12-17) turned down five
      # right siding outlines that way, each beside a turned down accent
      # (Denali's tan bays, Grand's taupe gables, Melody's light center,
      # Reprise's tan bay, Rhythm Nation's board and batten), all accepted on
      # review. Say in words that an accent is there.
      ACCENT_UNSHOWN = ' This house also has a second cladding in another color or pattern (an accent: board and ' \
                       'batten, vertical panels, shakes, or a section in a contrasting color), not outlined here. ' \
                       'Leaving the accent out of the magenta is right. Count as missed only siding in the main color.'

      # asked: [photo, surface, try] when a run's session may answer instead
      # of the API (OutlineChecks), with stage 'again' for a second look.
      def check(image, mask, key, description, accent: nil, accent_unshown: false, asked: nil, stage: 'first')
        sheet = outline_sheet(image, mask, accent)
        question = outline_question(key, description, accent, accent_unshown)
        return check_by_api(image, sheet, key, description, question) unless asked

        OutlineChecks.check(*asked, stage, question: session_question(key, description, question), sheet: sheet,
                                           judged: ->(answer) { judged(key, answer) }) do
          check_by_api(image, sheet, key, description, question)
        end
      end

      # What a check's answer comes to, whoever gave it.
      def judged(key, answer)
        return answer.slice('present', 'note').merge('fit' => 0) if answer['present'] == false

        verdict = answer.slice('fit', 'note', 'spills_onto', 'spill_size', 'misses', 'miss_size', 'walls')
        verdict['fit'] = strict_fit(key, verdict)
        verdict.merge('present' => true)
      end

      def outline_sheet(image, mask, accent)
        tinted = (mask > 127).ifthenelse((image * 0.4 + [153, 0, 153]).cast(:uchar), image).cast(:uchar)
        if accent
          held = (Layer.fit(accent, image.width, image.height) > 127) & (mask <= 127)
          tinted = held.ifthenelse((image * 0.4 + [0, 153, 153]).cast(:uchar), tinted).cast(:uchar)
        end
        tinted.copy(interpretation: :srgb)
      end

      def outline_question(key, description, accent, accent_unshown)
        "The same photo with an outline filled in magenta. It should be #{key}: #{description}. " \
          'The surface is in the photo; judge only the outline (answer present: true). Look ' \
          'closely where light colors meet (white doors under a white counter edge, a pale wall ' \
          'beside a white tub surround) and at the top of the cabinets (one above the microwave ' \
          'or hood, ones reaching the ceiling, crown molding fitted on top of them): that is ' \
          "where outlines go wrong.#{fine_overlap(key)}#{slight_miss(key)}#{bath_fixtures(key)}" \
          "#{ACCENT_SHOWN if accent}#{ACCENT_UNSHOWN if accent_unshown && accent.nil?}"
      end

      def presence_question(key, description)
        "A buyer is choosing a new finish for the #{key} (#{description}). Can you see at least " \
          "part of the #{key} in this photo, so it could be shown in a new finish? It does not " \
          'need to be complete or look special already: an accent wall is any large plain wall, ' \
          'appliances are any of them that are visible. Answer no only if none of it is visible.'
      end

      # Both of the API's questions and the fields it fills in, for a session.
      def session_question(key, description, question)
        fields = CHECK_TOOL[:input_schema][:properties].except(:present).map do |name, field|
          "#{name}#{" (#{field[:enum].join(', ')})" if field[:enum]}: #{field[:description]}"
        end
        "First, from the untouched photo alone (present): #{presence_question(key, description)} If yes, judge the outline. " \
          "#{question} Answer with #{fields.join(' ')}"
      end

      def check_by_api(image, sheet, key, description, question)
        seen = presence(image, key, description)
        return seen.merge('fit' => 0) unless seen['present']

        result = Catalog::PriceBooks::ClaudeClient.call(
          system: 'You check outlines of home surfaces for a home configurator. A finish will be painted inside the ' \
                  'outline, so what matters is whether it would paint the right thing.',
          tool: CHECK_TOOL, max_tokens: 400, temperature: 0,
          content: [{ type: 'text', text: 'Photo:' }, { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: look(image) } },
                    { type: 'text', text: question },
                    { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: look(sheet) } }]
        )
        cost = Catalog::PriceBooks::ClaudeClient.cost_usd(result[:input_tokens], result[:output_tokens])
        judged(key, result[:input].except('present')).merge('cost_usd' => (cost + seen['cost_usd'].to_f).round(4))
      end

      # What counts as a slight miss, for a surface allowed one (SLIGHT_MISS_OK).
      # Cahaba's kitchen floor, covered but for the strip behind its island,
      # was called a clear miss three times.
      def slight_miss(key)
        return '' unless SLIGHT_MISS_OK.include?(key)

        ' Floor left out only far in the background (a strip behind an island or table, a corner by the far wall) is ' \
        'a slight miss; a part in the foreground or middle of the room is a clear one.'
      end

      # Here Comes The Sun's bath (Best Buy home 3156, 2026-12-18): the floor
      # outline took the toilet's base and the white shower curb, 1.9% of the
      # photo where 0.14% was floor. The check scored it 4, spill "none", and
      # complained only of floor left out, which is not used for floors
      # (MISSES_UNTRUSTED). New floors were then laid over the toilet's base.
      # So name the two things to look for, and give the toilet its own answer.
      def bath_fixtures(key)
        return '' unless key == 'flooring'

        ' In a bathroom, look first at the toilet and at the tub or shower: is any of the toilet (its bowl, or the ' \
        'base down to the floor, often white or in shadow) or the front, curb or pan of the tub or shower under the ' \
        'magenta? That is a clear spill, whatever else is right. Magenta beside or behind them, on the floor, is not.'
      end

      # Surfaces this one may overlap without harm: each keeps its own pixels
      # when layers are cut, so Claude should not mark the outline down for it.
      def fine_overlap(key)
        above = PRECEDENCE.select { |o| o != key && outranks?(o, key) }
        above.empty? ? '' : " Overlap with the #{above.join(', ')} does not matter (each keeps its own pixels): do not mark it down."
      end

      # Surfaces that are one connected area: a patch painted apart from it is
      # something else. Lite painted Cahaba's back door along with the floor.
      MAIN_PARTS_ONLY = ['flooring'].freeze
      MAIN_PART_SHARE = 0.15 # of the largest part, below which a part is dropped
      # A smaller part is kept when it is the same floor cut off by an island,
      # a table or chairs: KIT's Grand Manor 6013 lost the strip beside its
      # sink this way (2026-12-04). Same floor: within SAME_FLOOR_DE of the
      # largest part's color (that strip was 4.6 away, in shade; the walnut
      # cabinets and pantry door beside it about 8) and not standing upright:
      # that strip, split by a chair, was 0.81 and 1.46 times as wide as tall,
      # where a door or wall painted with the floor (Cahaba's back door) is a
      # narrow upright shape.
      SAME_FLOOR_DE = 6.5
      SAME_FLOOR_ASPECT = 0.6  # width over height, below which a part stands upright
      SAME_FLOOR_MIN = 0.004   # of the largest part: specks are still dropped

      # The outline without patches much smaller than its largest part,
      # except pieces of the same floor (image: the photo, when known).
      def main_parts(mask, image = nil)
        on = (mask > 127).ifthenelse(255, 0).cast(:uchar)
        regions = on.labelregions
        return mask if regions.max > 65_000

        labels = (on > 0).ifthenelse(regions + 1, 0).cast(:ushort)
        counts = labels.hist_find.to_a.first.map(&:first)
        largest = counts.drop(1).max.to_i
        return mask if largest.zero?

        floor = image && Layer.fit(image, mask.width, mask.height).colourspace(:lab)
        main_color = floor && mean_color(floor, labels == counts.index(largest))
        keep = counts.each_with_index.map do |c, i|
          next 0 unless i.positive? && c.positive?
          next 255 if c >= largest * MAIN_PART_SHARE
          next 0 unless main_color && c >= largest * SAME_FLOOR_MIN

          same_floor?(floor, labels == i, main_color) ? 255 : 0
        end
        labels.maplut(Vips::Image.new_from_array([keep]).cast(:uchar))
      end

      # A clear spill onto a surface that outranks this one is harmless only if
      # that surface is really cut out. Clayton Buckeye's green kitchen (mask
      # 5020, photo de469b9d, 2026-12-17): the floor outline took in the whole
      # island, the check said so ("covers the island countertop and the
      # island itself instead of the floor"), and it passed at 4 because
      # countertops outrank floors. The countertop was outlined 18 seconds
      # later and the cabinets' outline was not there to cut the island's
      # front, so a floor color turned the island yellow green. Of production's
      # 358 floor outlines, 18 were passed over a clear spill onto cabinets or
      # countertops; six still lay on cabinet fronts or a counter after the
      # cuts made later (3026, 4382, 4680 and others).
      # So the named surface is outlined now, with the cabinets and countertop
      # (an island is both), cut out, and the check looks again. If the spill
      # is still there, or there was nothing to cut, the outline is turned down.
      CUT_AND_LOOK_AGAIN = ['flooring'].freeze
      ISLAND = %w[countertop cabinets].freeze

      # => [mask, verdict, what the second look cost]
      def settle_spill(mask, image, source_url, source_bytes, key, description, verdict, asked: nil)
        return [mask, verdict, 0.0] unless verdict['present'] && verdict['fit'].to_i >= MIN_FIT && spills_above?(key, verdict)

        (ISLAND | [verdict['spills_onto']]).each { |other| mask_for(source_url, source_bytes, other) }
        cut = without_others(mask, source_url, key)
        cut = main_parts(cut, image) if MAIN_PARTS_ONLY.include?(key)
        turned_down = { 'fit' => MIN_FIT - 1 }
        return [mask, verdict.merge(turned_down), 0.0] if cut.avg.zero? || (cut.avg - mask.avg).abs < 0.001

        again = check(image, cut, key, description, asked: asked, stage: 'again')
        again = again.merge(turned_down) if again['fit'].to_i >= MIN_FIT && spills_above?(key, again)
        [cut, again.merge('cut_from' => verdict['spills_onto']), again['cost_usd'].to_f]
      end

      def spills_above?(key, verdict)
        verdict['spill_size'] == 'clear' && outranks?(verdict['spills_onto'].to_s, key) && PRECEDENCE.include?(verdict['spills_onto'])
      end

      # A roof outline of the right shape in the wrong place is moved onto the
      # roof. Clayton Buckeye's 5062 (photo d316c810, 2026-12-17) sat 8 pixels
      # high on a 1400 pixel photo: it took in the trees above the ridge, left
      # a strip of old roof above the fascia, and passed at 4. Measured as the
      # photo's edge strength along the outline's own edge, at 1000 pixels
      # wide, where it is and at every offset up to 12 pixels: 5062 read 2.7
      # in place and 7.6 moved 6 down and 2 left. Of production's 58 roof
      # outlines one other was like it (737: 2.5, and 7.9 moved 3 up). The
      # rest read 5.4 or more in place and gained at most 1.52 times.
      ONTO_EDGES = ['shingles'].freeze
      EDGE_WIDTH = 1000
      EDGE_REACH = 12   # pixels at EDGE_WIDTH
      EDGE_CAP = 12     # one very strong edge (white fascia on dark trees) does not outvote the rest
      OFF_EDGE = 4.0    # in place, below which an outline is not on the photo's edges
      EDGE_GAIN = 2.0   # times stronger an offset has to read to be believed

      def onto_edges(mask, image)
        on = (mask > 127).ifthenelse(255, 0).cast(:uchar).copy_memory
        return mask if on.avg.zero?

        scale = EDGE_WIDTH.to_f / on.width
        small = Layer.fit(image, EDGE_WIDTH, (on.height * scale).round).copy_memory
        w = small.width
        h = small.height
        return mask if h <= EDGE_REACH * 4

        ring = on.resize(scale, vscale: h.to_f / on.height, kernel: :nearest)
        ring = (ring - ring.morph(Vips::Image.new_from_array([[255] * 3] * 3), :erode)).cast(:uchar)
        m = EDGE_REACH
        ring = ring.crop(m, m, w - (m * 2), h - (m * 2)).copy_memory
        return mask if ring.avg.zero?

        lab = small.colourspace(:lab).gaussblur(0.8)
        across = lab.conv(Vips::Image.new_from_array([[-1, 0, 1]]))
        down = lab.conv(Vips::Image.new_from_array([[-1], [0], [1]]))
        edges = ((across * across) + (down * down)).bandmean**0.5
        edges = (edges > EDGE_CAP).ifthenelse(EDGE_CAP, edges).copy_memory
        strength = ->(dx, dy) { ring.ifthenelse(edges.crop(m + dx, m + dy, ring.width, ring.height), 0).avg / (ring.avg / 255.0) }
        here = strength.call(0, 0)
        return mask if here >= OFF_EDGE

        offsets = (-m..m).to_a.product((-m..m).to_a)
        best, dx, dy = offsets.map { |x, y| [strength.call(x, y), x, y] }.max_by(&:first)
        return mask if best < here * EDGE_GAIN

        on.embed((dx / scale).round, (dy / scale).round, on.width, on.height).copy_memory
      end

      # Holes inside a wall outline that show the same wall are filled. The
      # outliner left window-shaped slots on a blank stretch of Lewistown's
      # rendered single-wide (/ext/31d07f82, run 46, 2026-12-13), the check
      # took them for windows and passed it at 4, and every siding color drew
      # grey bars there, four tries running. Measured as the hole's mean color
      # against a 6 pixel ring of the outline around it: those four slots
      # were 0.3 to 0.7 apart, and a flat strip under a window on another
      # Gem (/ext/eaa5f83c, the grey bar on Flint) 0.6. Real openings on four
      # Gem photos: windows with shutters 6.9 to 37.1, the nearest 5.4 (a
      # small dark fixture).
      FILL_SAME_HOLES = ['siding'].freeze
      SAME_WALL_DE = 3.0
      HOLE_MIN = 0.0003 # of the photo: smaller holes are left to the speck cleanup
      HOLE_RING = 6     # pixels

      def fill_same_holes(mask, image)
        on = (mask > 127).ifthenelse(255, 0).cast(:uchar)
        off = (on == 0).ifthenelse(255, 0).cast(:uchar)
        regions = off.labelregions
        count = regions.max.to_i
        return mask if count.zero? || count > 300 # a speckled outline: left as it is

        lab = Layer.fit(image, mask.width, mask.height).colourspace(:lab)
        filled = on
        (0..count).each do |i|
          hole = (regions == i).ifthenelse(off, 0).cast(:uchar)
          share = hole.avg / 255.0
          next if share < HOLE_MIN || touches_edge?(hole)

          ring = hole.morph(Layer.disc(HOLE_RING), :dilate) & on
          next if ring.avg.zero?

          de = Math.sqrt(mean_color(lab, hole).zip(mean_color(lab, ring)).sum { |a, b| (a - b)**2 })
          filled |= hole if de < SAME_WALL_DE
        end
        filled
      end

      # An accent wall outline grown into the same wall it left out. On the
      # Clayton Epic kitchens Boone (gR3hVV8G) and Expedition (QmFchTSP) the
      # outliner painted the dark panel behind the hood but left its top
      # corners beside the chimney, twice each with a note naming them
      # (2026-12-17), and a light finish would have drawn black corners. The
      # panels measured L 22 and 25. Grown at 1200 pixels wide into pixels
      # within 12 dE of the outline's own mean color, reached through such
      # pixels no further than 80 pixels, both corners filled and nothing
      # else was taken: not the dark island top, the dark lower cabinets
      # beside the window panel, or the range. At 8 dE a strip beside each
      # chimney was still left; kept inside the outline's own box, Boone's
      # top strip was (the outline stopped short of the panel's top).
      GROW_SAME = ['accent wall'].freeze
      GROW_WIDTH = 1200
      GROW_DE = 12.0
      GROW_REACH = 80 # pixels at GROW_WIDTH

      # Every step is computed into memory before the next. Left lazy, the
      # 80 steps each pulled the whole outline pipeline behind the mask (the
      # painted image, its color distance, the cleanup) again, and the jobs
      # worker restarted three times outlining Boone's accent wall
      # (2026-12-17). Each step is one 1200 pixel wide byte image.
      def grow_same_color(mask, image)
        on = (mask > 127).ifthenelse(255, 0).cast(:uchar).copy_memory
        return mask if on.avg.zero?

        scale = [GROW_WIDTH.to_f / on.width, 1.0].min
        small = scale < 1 ? on.resize(scale, kernel: :nearest) : on
        small = (small > 127).ifthenelse(255, 0).cast(:uchar).copy_memory
        lab = Layer.fit(image, small.width, small.height).colourspace(:lab).gaussblur(2).copy_memory
        mean = mean_color(lab, small)
        near = (lab.dE76(lab.new_from_image(mean).copy(interpretation: :lab).cast(:float)) < GROW_DE).ifthenelse(255, 0).cast(:uchar)
        allowed = (near | small).copy_memory
        step = Vips::Image.new_from_array([[255, 255, 255], [255, 255, 255], [255, 255, 255]])
        grown = small
        GROW_REACH.times { grown = (grown.morph(step, :dilate) & allowed).copy_memory }
        added = scale < 1 ? grown.resize(on.width.to_f / grown.width, vscale: on.height.to_f / grown.height, kernel: :nearest) : grown
        added = Layer.fit(added, on.width, on.height) if added.width != on.width || added.height != on.height
        (on | (added > 127).ifthenelse(255, 0).cast(:uchar)).copy_memory
      end

      # The gable band without the lap siding below it. On Lewistown run 46
      # (/ext/fb39a6ce, 2026-12-13) the band's outline took the whole middle
      # section, brown lap siding and all, and every band color turned the lap
      # into board and batten. Lap siding is horizontal lines and board and
      # batten vertical ones: measured as horizontal over vertical shading
      # (blurred gradients), the lap below the band was 7.3 and 9.0 on two Gem
      # photos and the side walls 5.0 and 11.8; the board and batten bands
      # 0.18 and 0.92.
      LAP_RATIO = 3.0
      LAP_BLUR = 8       # pixels: shading is judged over a few boards, not one edge
      LAP_ROW_SHARE = 0.5 # of a row's outline that reads as lap, for the row to be lap
      LAP_MIN_ROWS = 0.05 # of the outline's height: a thinner run at the bottom (a sill, trim) stays
      # The band sits above the lap, split by a level line, so the cut is a
      # line too: the run of lap rows at the bottom of the outline goes.
      # Taken pixel by pixel, a window's sashes read as lap and holes were
      # punched through the band.
      def without_lap(mask, image)
        gray = Layer.fit(image, mask.width, mask.height).colourspace(:b_w).extract_band(0).cast(:float)
        across = gray.conv(Vips::Image.new_from_array([[-1, 0, 1]])).abs.gaussblur(LAP_BLUR)
        down = gray.conv(Vips::Image.new_from_array([[-1], [0], [1]])).abs.gaussblur(LAP_BLUR)
        on = (mask > 127).ifthenelse(1, 0).cast(:uchar)
        lap = (down > across * LAP_RATIO).ifthenelse(on, 0).cast(:uchar)
        board = (across > down).ifthenelse(on, 0).cast(:uchar)
        _, on_rows = on.project
        _, lap_rows = lap.project
        _, board_rows = board.project
        filled_rows = on_rows.to_a.map { |r| r.first.first }
        laps = lap_rows.to_a.map { |r| r.first.first }
        # Judged among the boards only: a window or a door beside the lap is
        # neither, and counted in the row it kept the cut below the window
        # on fc4e6c0d (lap beside the window and door, under half of each row).
        totals = board_rows.to_a.map { |r| r.first.first }.zip(laps).map(&:sum)
        filled = filled_rows.each_index.select { |y| filled_rows[y].positive? }
        return mask if filled.empty?

        cut = nil
        filled.reverse_each do |y|
          break unless totals[y].positive? && laps[y] >= totals[y] * LAP_ROW_SHARE

          cut = y
        end
        return mask if cut.nil? || (filled.last - cut + 1) < (filled.last - filled.first + 1) * LAP_MIN_ROWS

        mask.draw_rect(0, 0, cut, mask.width, mask.height - cut, fill: true)
      end

      def touches_edge?(part)
        cols, rows = part.project
        across = cols.to_a.first.map(&:first)
        down = rows.to_a.map { |row| row.first.first }
        across.first.positive? || across.last.positive? || down.first.positive? || down.last.positive?
      end

      def same_floor?(lab, part, main_color)
        cols, rows = part.project
        across = cols.to_a.first.map(&:first)
        down = rows.to_a.map { |row| row.first.first }
        xs = across.each_index.select { |x| across[x].positive? }
        ys = down.each_index.select { |y| down[y].positive? }
        return false if xs.empty? || ys.empty? || (xs.max - xs.min + 1) < (ys.max - ys.min + 1) * SAME_FLOOR_ASPECT

        Math.sqrt(mean_color(lab, part).zip(main_color).sum { |a, b| (a - b)**2 }) < SAME_FLOOR_DE
      end

      def mean_color(lab, part)
        share = part.avg / 255.0
        lab.bandsplit.map { |band| part.ifthenelse(band, 0).avg / share }
      end

      # Surfaces whose outline may leave a little out (asked in the check).
      SLIGHT_MISS_OK = ['flooring'].freeze

      # Floors: Claude's word on what an outline misses is not used. Of the 67
      # floor outlines it had turned down on production (2026-11-12), 42 of the
      # 44 with no clear spill covered all the floor in view: it counted floor
      # hidden under cabinets and islands as missed, and called a galley
      # kitchen's complete floor "the vast majority of the floor is missing".
      # Asked to judge only visible floor, or shown solid magenta, it passed
      # 4 and 0 of them. Spill it judges well (a tub's front, a sofa), so a
      # clear spill still turns a floor down, furniture included.
      MISSES_UNTRUSTED = ['flooring'].freeze

      # A 4 allows a few stray pixels, not a neighbor: Aspire 082's bath accent
      # wall took three walls and the shower surround's edge and scored 4. But
      # kitchen cabinets that touched the range hood are fine: the appliances
      # outrank them, and the cut keeps the hood theirs.
      def strict_fit(key, verdict)
        fit = verdict['fit'].to_i
        onto = verdict['spills_onto'].to_s
        return spill_only_fit(key, fit, onto, verdict['spill_size']) if MISSES_UNTRUSTED.include?(key)

        # Furniture standing in front of a surface (stools at an island, a chair
        # by a wall) is inside any outline of it, and the drawing leaves it as
        # it is; the drawing's own check catches one that repaints it. Bay
        # Port's kitchen cabinets were turned down for the bar stools, so no
        # cabinet color was ever drawn there.
        harmless = onto.blank? || onto == 'none' || onto == 'furniture or decor' || outranks?(onto, key) ||
                   verdict['spill_size'] == 'slight'
        # A slight miss ("a small or distant part a buyer would hardly
        # notice") is let through on every surface, as it was for floors. Of
        # the 14 production outlines turned down for nothing but a slight
        # spill and a slight miss (2026-11-12), all 14 were right: Murphy's
        # counters short of the island's front lip, Wilson's cabinets with
        # one lower door patchy. The drawing's own check still catches an
        # old finish left showing.
        missed = verdict['misses'].present? && !verdict['misses'].to_s.strip.match?(/\Anone\.?\z/i) &&
                 verdict['miss_size'] != 'slight'
        # Marked down for nothing but a slight or harmless spill: Brighton's
        # roof and Woodward's counter scored 3 for "slightly" touching trim.
        # A slight miss likewise.
        fit = MIN_FIT if harmless && !missed && fit == MIN_FIT - 1 && (verdict['spill_size'].present? || verdict['miss_size'] == 'slight')
        fit = [fit, MIN_FIT - 1].min unless harmless
        # Woodward's kitchen cabinets left out the one above the microwave.
        fit = [fit, MIN_FIT - 1].min if missed
        fit = [fit, 2].min if key == 'accent wall' && verdict['walls'].to_i > 1
        fit
      end

      # MISSES_UNTRUSTED: passed unless it is the wrong thing (1) or clearly
      # spills onto something that does not outrank it.
      def spill_only_fit(key, fit, onto, spill_size)
        return fit if fit < 2

        spilled = onto.present? && onto != 'none' && !outranks?(onto, key) && spill_size != 'slight'
        spilled ? [fit, MIN_FIT - 1].min : [fit, MIN_FIT].max
      end

      def paint_prompt(description, correction = nil)
        fix = correction.present? ? "\nA previous attempt was wrong: #{correction} Do not repeat that." : ''
        <<~TEXT.strip
          This is a real photograph. Paint #{description} solid, flat, pure magenta (#FF00FF): no shading, texture or
          reflections on it. Change nothing else at all: every other pixel, the framing, the camera and the objects in
          front of it stay exactly as they are. If the photo does not show any, return the photo unchanged.#{fix}
        TEXT
      end

      # The painted pixels, cleaned of specks and pinholes, at the photo's size.
      def magenta(painted, width, height)
        painted = Layer.fit(rgb(painted), width, height)
        target = painted.new_from_image(MAGENTA).cast(:uchar).copy(interpretation: :srgb)
        delta = painted.colourspace(:lab).dE76(target.colourspace(:lab))
        mask = (delta < MAGENTA_DE).ifthenelse(255, 0).cast(:uchar)
        mask.median(5).morph(Layer.disc(2), :dilate).morph(Layer.disc(2), :erode)
      end

      def rgb(image)
        image = image.colourspace(:srgb) unless image.interpretation == :srgb
        image.bands > 3 ? image.extract_band(0, n: 3) : image
      end
    end
  end
end

# frozen_string_literal: true

module Truebuild
  module Trueview
    # Outlines the check turned down, reviewed in a Claude Code session and
    # signed off by a person instead of outlined again and again (Tom,
    # 2026-12-04). The check turned good outlines down, and its retries made
    # them worse: the South Fork kitchen's third took the dining chairs.
    #
    # pending lists them (the photo, the outline, why it was turned down).
    # The session lays each outline on its photo and gives a verdict:
    #   accept  the outline is right
    #   cut     right once these boxes are cut away ([x0, y0, x1, y1], each a
    #           share of the photo's width or height)
    #   retry   outline once more, told this note (paid)
    #   none    nothing worth drawing (a sliver of vanity through a door)
    #   draw    outlined by hand: 'parts' are polygons, each a list of
    #           [x, y] points as shares of the photo, and 'cuts' (boxes, as
    #           above) or polygons in 'holes' are taken back out of them
    # apply! records it; an accepted or cut outline then has its drawings cut
    # again (free) where there were any, and is left alone by the automatic
    # redo (Surfaces.by_hand?).
    module OutlineReview
      module_function

      ACTIONS = %w[accept cut retry none draw].freeze

      def waiting
        TruebuildSurfaceMask.where(version: Surfaces::VERSION, status: 'done', coverage: 0).order(:id).select do |m|
          Surfaces.rejected?(m) && !Surfaces.by_hand?(m) && m.usage['review'].blank?
        end
      end

      def pending(limit: 100)
        waiting.first(limit).map do |m|
          rows = TruebuildRender.where(source_url: m.source_url, purpose: 'layer').to_a
                                .select { |r| Surfaces.category(r.selection.first&.dig('surface')) == m.surface }
          variant = CatalogPlanVariant.find_by(id: rows.first&.catalog_plan_variant_id)
          { id: m.id, surface: m.surface, photo_url: m.source_url, mask_url: m.mask_url, room: rows.first&.room,
            model: variant&.catalog_plan&.name, variant_id: variant&.id, note: m.error,
            fits: Array(m.usage['attempts']).map { |a| a['fit'] }, drawings: rows.count { |r| r.status != 'superseded' } }
        end
      end

      # verdict: { 'action' =>, 'cuts' => [[x0, y0, x1, y1]], 'note' =>, 'by' => }. => what was done.
      def apply!(mask, verdict)
        action = verdict['action'].to_s
        raise ArgumentError, "action must be one of #{ACTIONS.join(', ')}" unless ACTIONS.include?(action)

        review = { 'action' => action, 'by' => verdict['by'].presence || 'session', 'at' => Time.current.iso8601,
                   'note' => verdict['note'].presence }.compact
        case action
        when 'none'
          mask.update!(usage: mask.usage.merge('review' => review))
          'left undrawn'
        when 'retry'
          mask.update!(usage: mask.usage.merge('review' => review))
          fresh = Surfaces.redo!(mask, verdict['note'].presence || mask.error.to_s)
          return 'outlined again: turned down' unless fresh.present?

          "outlined again: passed; #{release_skipped(fresh)} drawings waiting for a factory run"
        else
          made = %w[cut draw].include?(action)
          image = action == 'draw' ? drawn(mask, verdict) : outline(mask)
          image = cut(image, Array(verdict['cuts'])) if made
          raise ArgumentError, 'a hand outline must cover part of the photo' if action == 'draw' && image.avg.zero?

          coverage = (image.avg / 255.0).round(4)
          url = mask.mask_url
          if made
            url = Trueview.store_bytes(image.pngsave_buffer(compression: 9), 'image/png',
                                       Surfaces.mask_key(mask.source_url, mask.surface).sub(/\.png\z/, "-hand-#{mask.id}.png"))
          end
          tags = made ? { 'hand_made' => review['at'], 'hand_fixed' => review['at'] } : { 'hand_accepted' => review['at'] }
          mask.update!(mask_url: url, coverage: coverage, error: nil,
                       usage: mask.usage.merge('review' => review, 'auto_mask_url' => mask.mask_url).merge(tags))
          recut = cut_again(mask)
          done = { 'cut' => 'cut and accepted', 'draw' => 'outlined by hand' }.fetch(action, 'accepted')
          "#{done} (#{coverage}); #{recut} drawings cut again, " \
            "#{release_skipped(mask)} waiting for a factory run"
        end
      end

      # The drawings skipped as "Not in this photo" while the outline was
      # turned down, and never drawn: given back to the factory run. Left
      # skipped, Buyer#missing never offered them to a run again, so an
      # accepted outline drew nothing (Northern's Gem and Leola homes,
      # 2026-12-16: 713 such drawings behind 111 outlines). => how many.
      def release_skipped(mask)
        rows = TruebuildRender.where(source_url: mask.source_url, purpose: 'layer', status: 'skipped', image_url: nil).to_a
                              .select { |r| Surfaces.category(r.selection.first&.dig('surface')) == mask.surface }
        return 0 if rows.empty?

        Surfaces.redraw_skipped(mask.source_url, mask.surface)
        rows.size
      end

      # The stored outline as 0 or 255, the photo's size.
      def outline(mask)
        photo = Vips::Image.new_from_buffer(Trueview.fetch_source(mask.source_url)[:bytes], '')
        img = Vips::Image.new_from_buffer(Trueview.fetch_source(mask.mask_url)[:bytes], '')
        img = img.extract_band(0) if img.bands > 1
        img = img.resize(photo.width.to_f / img.width, vscale: photo.height.to_f / img.height, kernel: :nearest) if img.width != photo.width
        (img > 127).ifthenelse(255, 0).cast(:uchar)
      end

      # An outline drawn by hand, the photo's size: the outliner never found
      # the whole of these, and retries only moved its patches about (Clayton
      # Epic, 2026-12-17: Voyage's and DeSoto's kitchen cabinets, DeSoto's
      # vanity, Crockett's siding and Lewis's stone panel behind the hood,
      # each turned down three times). Accept and cut can only keep or take
      # away from what the outliner made; these were outlined from nothing.
      def drawn(mask, verdict)
        photo = Vips::Image.new_from_buffer(Trueview.fetch_source(mask.source_url)[:bytes], '')
        parts = Array(verdict['parts'])
        raise ArgumentError, 'draw needs parts: polygons of [x, y] shares' if parts.empty?

        image = fill_polygons(photo.width, photo.height, parts, 255)
        holes = Array(verdict['holes'])
        holes.empty? ? image : fill_polygons(photo.width, photo.height, holes, 0, image)
      end

      # Each polygon filled row by row (even-odd), its points shares of the
      # width and height.
      def fill_polygons(width, height, polygons, ink, base = nil)
        base ||= Vips::Image.black(width, height).cast(:uchar)
        base.mutate do |img|
          polygons.each do |poly|
            pts = poly.map { |x, y| [x.to_f * width, y.to_f * height] }
            next if pts.size < 3

            ys = pts.map(&:last)
            (ys.min.floor.clamp(0, height - 1)..ys.max.ceil.clamp(0, height - 1)).each do |row|
              yc = row + 0.5
              xs = []
              pts.each_with_index do |(x0, y0), i|
                x1, y1 = pts[(i + 1) % pts.size]
                next if (y0 <= yc) == (y1 <= yc)

                xs << x0 + ((yc - y0) * (x1 - x0) / (y1 - y0))
              end
              xs.sort.each_slice(2) do |a, b|
                next unless b

                left = a.round.clamp(0, width)
                right = b.round.clamp(0, width)
                img.draw_rect!(ink, left, row, right - left, 1, fill: true) if right > left
              end
            end
          end
        end
      end

      def cut(image, boxes)
        boxes.reduce(image) do |img, (x0, y0, x1, y1)|
          left = (x0.to_f * img.width).round
          top = (y0.to_f * img.height).round
          img.draw_rect(0, left, top, ((x1.to_f - x0.to_f) * img.width).round, ((y1.to_f - y0.to_f) * img.height).round, fill: true)
        end
      end

      # The drawings already made of this surface, skipped while it had no
      # outline, cut to the new one (free). One never drawn waits for a
      # factory run. => how many.
      def cut_again(mask)
        rows = TruebuildRender.where(source_url: mask.source_url, purpose: 'layer', status: %w[skipped rejected]).where.not(image_url: nil).to_a
                              .select { |r| Surfaces.category(r.selection.first&.dig('surface')) == mask.surface }
        rows.each do |r|
          r.update!(status: 'queued', error: nil, usage: r.usage.merge('recut_from' => r.usage['recut_from'] || r.id))
          TruebuildRenderJob.set(queue: :low, priority: 0).perform_later(r.id)
        end
        rows.size
      end
    end
  end
end

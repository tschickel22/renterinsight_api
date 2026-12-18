# frozen_string_literal: true

require 'vips'

module Truebuild
  module Trueview
    # A factory's wall styles (Cavco Phoenix: hardboard, full lap, hardboard
    # or board and batten over lap) with every paint color on each of them.
    #
    # A style is drawn once per photo, over the whole front: the body and the
    # accent sections together, each keeping its own color (mask_for). Most of
    # Cavco's fronts are two tone, and drawn inside the siding's outline alone
    # the lap along the bottom, which is the accent's, never changed.
    #
    # A paint color is cut from the photo, so laid over a style it would bring
    # the photo's old walls back with it. Each color is therefore laid again
    # on the styled picture (Tint's arithmetic, no image model), as a two
    # finish row [color, style] the buyer API sends as combos. 4 styles by 40
    # paints is 160 a photo, so the lightest and the darkest body color are
    # checked first, as any tint is; once both pass, the rest are laid from
    # the same walls by the same arithmetic without a look of their own. Where
    # one fails, a color nearer the middle is checked in its place (ends).
    module WallStyles
      module_function

      KEY = 'wall style' # Surfaces::CATEGORIES
      COLORS = ['siding', 'gable cladding'].freeze
      PROBES = 2
      HAVE = %w[queued running done rejected cancelled failed].freeze

      def style?(surface) = Surfaces.category(surface) == KEY

      # The style in a [color, style] row, else nil.
      def style_of(selection)
        finishes = Array(selection)
        finishes.size == 2 ? finishes.find { |f| style?(f['surface']) } : nil
      end

      # The walls' outline: the siding's and the accent's together, kept as a
      # record of its own so everything that looks one up finds it. Nothing is
      # painted for it; made again when either of the two changed. Where the
      # siding has no outline, the siding's record says why.
      def mask_for(source_url, source_bytes)
        siding = Surfaces.mask_for(source_url, source_bytes, 'Siding')
        return siding unless siding&.present?

        accent = Surfaces.mask_for(source_url, source_bytes, Tint::ACCENT)
        return accent if accent && accent.status != 'done'

        from = [siding, accent].compact.select(&:present?).map { |m| [m.id, m.updated_at.to_i] }
        found = TruebuildSurfaceMask.find_by(source_url: source_url, surface: KEY, version: Surfaces::VERSION)
        return found if found && found.usage['made_from'] == from

        size = Vips::Image.new_from_buffer(source_bytes, '')
        parts = [siding, accent].compact.select(&:present?).map { |m| flat(Trueview.mask_image(m), size) }
        parts.pop if parts.size == 2 && Tint.lines_only?(parts.last) # the trim, not a cladding
        image = parts.reduce { |a, b| ((a > 127) | (b > 127)).ifthenelse(255, 0).cast(:uchar) }
        url = Trueview.store_bytes(image.pngsave_buffer, 'image/png', Surfaces.mask_key(source_url, KEY))
        attrs = { status: 'done', mask_url: url, coverage: (image.avg / 255.0).round(4), model: 'joined', error: nil, usage: { 'made_from' => from } }
        found ? found.tap { |m| m.update!(attrs) } : TruebuildSurfaceMask.create!(attrs.merge(source_url: source_url, surface: KEY, version: Surfaces::VERSION))
      rescue ActiveRecord::RecordNotUnique
        TruebuildSurfaceMask.find_by(source_url: source_url, surface: KEY, version: Surfaces::VERSION)
      end

      def flat(img, size) = Layer.fit(img.bands > 1 ? img.extract_band(0) : img, size.width, size.height)

      # For the estimate: styles by paint colors on the same photo. => count
      def pairs_in(plan)
        plan.group_by { |p| p[:photo] }.sum do |_, items|
          keys = items.uniq { |p| p[:key] }.map { |p| Surfaces.category(p[:selection].first['surface']) }
          keys.count(KEY) * keys.count { |k| COLORS.include?(k) }
        end
      end

      def probes_in(plan)
        plan.select { |p| style?(p[:selection].first['surface']) }.uniq { |p| [p[:photo], p[:key]] }.size * PROBES
      end

      # What a run has left to lay: for each style that passed, the probes;
      # then, once they passed, the rest. One job lays all of one style's rows
      # (lay!). => how many were queued.
      def queue_for_run!(run)
        singles = TruebuildRender.done.where(purpose: 'layer', source_url: run.renders.distinct.select(:source_url))
                                 .where.not(layer_url: nil).where('jsonb_array_length(selection) = 1').order(:id).to_a
        singles = singles.select { |r| r.usage['mask_version'].to_i >= Layer::VERSION }
        singles.group_by(&:source_url).sum do |photo, rows|
          by_key = rows.index_by(&:selection_key).values.group_by { |r| Surfaces.category(r.selection.first['surface']) }
          colors = by_key.values_at(*COLORS).compact.flatten.select { |r| hex_of(r) }
          by_key.fetch(KEY, []).sum { |style| queue_style!(run, photo, style, colors) }
        end
      end

      def queue_style!(run, photo, style, colors)
        body = colors.select { |r| Surfaces.category(r.selection.first['surface']) == 'siding' }.sort_by { |r| lightness(hex_of(r)) }
        return 0 if body.empty?

        rows = TruebuildRender.where(purpose: 'layer', source_url: photo, status: HAVE)
                              .where("usage->>'style_from' = ?", style.id.to_s).to_a
        made = rows.index_by(&:selection_key)
        dark, light = ends(body, style, made)
        return 0 if dark > light

        probes = [body[dark], body[light]].uniq
        todo = probes.reject { |c| made.key?(pair_key(c, style)) }
        if todo.empty?
          return 0 unless probes.all? { |c| made[pair_key(c, style)].status == 'done' }

          span = [(dark.zero? ? -1 : shade(body[dark])), (light == body.size - 1 ? 256 : shade(body[light]))]
          todo = colors.select { |c| shade(c).between?(*span) && !made.key?(pair_key(c, style)) }
        end
        created = todo.map { |c| create_row(run, style, c, probe: probes.include?(c)) }
        TruebuildRenderJob.set(queue: :low).perform_later(created.first.id) if created.any? # lays its siblings too
        created.size
      end

      # Where the checked colors stand, darkest first: the two ends, each moved
      # in past the colors turned down there. What fails at an end is a ragged
      # rim of the old wall, worst against the color furthest from it. On
      # Phoenix (2026-12-18) Sealskin (#47423c) failed over a cream house on
      # five photos, or White Picket Fence (#f0efeb) over a dark one, and all
      # 18 colors between were left out with it on 16 wall styles.
      STEPS = 5 # a fifth of the colors at a time: the very next one is as ragged

      def ends(body, style, made)
        step = (body.size / STEPS.to_f).ceil
        turned_down = ->(i) { %w[rejected cancelled].include?(made[pair_key(body[i], style)]&.status) }
        dark = 0
        light = body.size - 1
        dark += step while dark < body.size && turned_down.(dark)
        light -= step while light >= 0 && turned_down.(light)
        [dark, light]
      end

      def shade(color) = lightness(hex_of(color))

      def pair(color, style) = [color.selection.first, style.selection.first]
      def pair_key(color, style) = TruebuildRender.key_for(pair(color, style))

      def create_row(run, style, color, probe:)
        TruebuildRender.create!(catalog_plan_variant_id: style.catalog_plan_variant_id, room: style.room, source_url: style.source_url,
                                selection: pair(color, style), selection_key: pair_key(color, style), model_key: style.model_key,
                                provider: style.provider, model: 'tint', purpose: 'layer', status: 'queued', cost_usd: 0,
                                prompt: "#{color.selection.first['value']} laid on #{style.selection.first['value']}",
                                usage: { 'factory_run_id' => run.id, 'style_from' => style.id, 'style_probe' => probe, 'combo' => true,
                                         'swatch_ids' => Array(color.usage['swatch_ids']).first(1) })
      end

      def hex_of(render)
        CatalogSwatch.find_by(id: Array(render.usage['swatch_ids']).first)&.hex.presence
      end

      def lightness(hex) = hex.delete('#').scan(/../).map { |c| c.to_i(16) }.then { |r, g, b| (0.2126 * r) + (0.7152 * g) + (0.0722 * b) }

      # Lays this row and every one queued beside it on the same styled
      # picture, opening the photo and its outlines once.
      def lay!(render)
        style = TruebuildRender.find_by(id: render.usage['style_from'])
        rows = TruebuildRender.where(source_url: render.source_url, status: 'queued').where("usage->>'style_from' = ?", render.usage['style_from'].to_s)
                              .where.not(id: render.id).order(:id).to_a.unshift(render)
        return fail_all!(rows, 'its wall style is no longer shown') unless style&.status == 'done' && style.layer_url.present?

        # Running, so the tick does not take the ones waiting their turn for lost.
        TruebuildRender.where(id: rows.map(&:id)).update_all(status: 'running', updated_at: Time.current)
        rows.each(&:reload)
        source = Trueview.fetch_source(render.source_url)
        photo = Surfaces.rgb(Vips::Image.new_from_buffer(source[:bytes], ''))
        layer = Vips::Image.new_from_buffer(Trueview.fetch_source(style.layer_url)[:bytes], '')
        layer = Layer.fit(layer, photo.width, photo.height)
        styled = photo.composite2(layer, :over).extract_band(0, n: 3).cast(:uchar).copy(interpretation: :srgb).pngsave_buffer
        base_url = Trueview.store(style, styled, 'image/png', suffix: 'styled')
        areas = Hash.new { |h, key| h[key] = area(key, render.source_url, source[:bytes]) }
        rows.each { |row| lay_one!(row, styled, base_url, areas) }
        render
      rescue StandardError => e
        fail_all!(Array(rows).map(&:reload).select { |r| %w[queued running].include?(r.status) && !r.usage['awaiting_check'] }, e.message)
        render
      end

      def lay_one!(row, styled, base_url, areas)
        color = row.selection.first
        mask, blocked = areas[Surfaces.category(color['surface'])]
        hex = hex_of(row)
        # The same refusals as a color on the photo: walls half in full sun wash out.
        painted = mask && hex && Tint.paint(styled, mask, hex, sun_check: true)
        return row.update!(status: 'failed', error: 'Not laid: no outline, or the walls are half in full sun') unless painted

        layer = Layer.build(styled, painted[:bytes], mask: mask, blocked: blocked)
        usage = row.usage.merge('tint_hex' => hex, 'check_photo' => base_url)
        unless row.usage['style_probe']
          return row.update!(status: 'done', layer_url: Trueview.store(row, layer[:bytes], layer[:mime], suffix: 'layer'), mask_coverage: layer[:coverage],
                             usage: usage.merge('tinted' => true, 'outlined' => true, 'mask_version' => Layer::VERSION,
                                                'check' => { 'ok' => true, 'by' => 'laid', 'note' => 'Laid as the lightest and darkest colors were, which passed' }))
        end
        row.usage = usage
        SessionChecks.await!(row, kind: 'style', layer: layer)
        SessionChecks.api_verdict!(row) unless SessionChecks.session?(row)
      end

      # [outline, what is kept out of it] for a paint: the body is never laid
      # on the accent sections (Tint.apply! says why).
      def area(key, source_url, bytes)
        surface = key == 'siding' ? 'Siding' : Tint::ACCENT
        record = Surfaces.mask_for(source_url, bytes, surface)
        return nil unless record&.present?

        mask = Trueview.mask_image(record)
        blocked = Trueview.blocked_image(record, bytes)
        if key == 'siding'
          accent = Tint.accent_area(source_url, bytes) or return nil
          mask, blocked = Tint.without(accent, mask, blocked, bytes) if accent.is_a?(Vips::Image)
        end
        [mask, blocked]
      end

      def fail_all!(rows, why)
        rows.each { |r| r.update!(status: 'failed', error: "Not laid: #{why}".first(1000)) }
        nil
      end
    end
  end
end

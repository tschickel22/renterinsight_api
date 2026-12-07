# frozen_string_literal: true

module Truebuild
  module Trueview
    # A photo whose surface keeps failing is not sent to be drawn again. On
    # Champion's December runs most turned-down drawings were the same photo
    # and surface failing finish after finish (an accent wall the outline only
    # half covers, a floor under furniture): each one paid for, none shown.
    # Twice turned down on the photo's current outline, and never passed,
    # and the next finish on it is skipped, unpaid. Drawings a person asked
    # for (a reviewer's note, a recut, a hand outline) are drawn anyway.
    module Screening
      module_function

      FAILS = 2

      # Finishes the drawing model cannot do on any photo: buyers see the
      # sample instead. Champion, December 2026: Elkata New Sheer failed 13
      # of 18 accent walls and Cool Cedar 10 of 17, the pattern or the wood
      # grain wrong on almost every photo. A platform Setting can add more.
      UNDRAWN = { 'accent wall' => ['Elkata New Sheer', 'Cool Cedar'] }.freeze

      def undrawn
        extra = Setting.get('platform', nil, 'trueview_undrawn_finishes', {}).to_h
        UNDRAWN.merge(extra) { |_, a, b| (Array(a) + Array(b)).uniq }
      end

      def undrawn_finish?(surface, value, list = undrawn)
        Array(list[Surfaces.category(surface).to_s]).any? { |v| v.casecmp?(value.to_s.strip) }
      end

      # [photo, surface] pairs among these photos that keep failing.
      def failing(photo_urls)
        urls = Array(photo_urls).compact.uniq
        return Set.new if urls.empty?

        outlined = TruebuildSurfaceMask.where(source_url: urls, version: Surfaces::VERSION)
                                       .pluck(:source_url, :surface, :updated_at).to_h { |u, s, at| [[u, s], at] }
        tally = Hash.new { |h, k| h[k] = { ok: 0, bad: 0 } }
        TruebuildRender.where(purpose: 'layer', source_url: urls, status: %w[done rejected])
                       .pluck(:source_url, Arel.sql("selection->0->>'surface'"), :status, :created_at)
                       .each do |url, surface, status, created_at|
          since = outlined[[url, Surfaces.category(surface)]]
          next if status == 'rejected' && since && created_at < since # before this outline
          tally[[url, surface]][status == 'done' ? :ok : :bad] += 1
        end
        tally.select { |_, t| t[:ok].zero? && t[:bad] >= FAILS }.keys.to_set
      end

      # Why this drawing is not sent, or nil.
      def skip_reason(render)
        return unless render.purpose == 'layer'
        return 'Not drawn: the drawing model cannot do this finish' if
          render.selection.any? { |f| undrawn_finish?(f['surface'], f['value']) }
        return 'Not drawn: this photo keeps failing for this surface' if skip?(render)
      end

      def skip?(render)
        return false unless render.purpose == 'layer'
        return false if (render.usage.keys & %w[reviewer_note recut_from screen_override hand_made]).any?

        failing([render.source_url]).include?([render.source_url, render.selection.first&.dig('surface')])
      end
    end
  end
end

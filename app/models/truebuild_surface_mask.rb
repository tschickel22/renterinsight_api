# frozen_string_literal: true

# Where one surface sits in one photo (Truebuild::Trueview::Surfaces).
class TruebuildSurfaceMask < ApplicationRecord
  validates :source_url, :surface, presence: true
  validates :status, inclusion: { in: %w[done failed] }

  # The photo shows this surface: enough of it to paint. An outline drawn by
  # hand counts however small it is: someone looked and that is the surface.
  # Here Comes The Sun's bath (Best Buy home 3156, 2026-12-18) shows 0.14% of
  # floor, and under the 2% a floor needs, the cut took no outline at all and
  # fell back to whatever had changed: 26% and 15% of the photo, the vanity
  # and toilet with it.
  def present?
    return false unless status == 'done' && mask_url.present?
    return coverage.to_f.positive? if usage.to_h['hand_made'].present?

    coverage.to_f >= Truebuild::Trueview::Surfaces.min_present(key)
  end

  # The surface without a trial outline's painter ("siding@nb2" is siding).
  def key = surface.to_s.split('@').first
end

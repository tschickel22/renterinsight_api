# frozen_string_literal: true

# A model the catalog feeds brought to, or took from, a TrueBuild dealer's
# lot, for a platform admin to decide (Truebuild::CatalogReviews).
class TruebuildCatalogReview < ApplicationRecord
  KINDS = %w[new removed].freeze
  # new: build (a factory run was started) or skip. removed: remove (taken
  # out of TrueBuild) or keep. resolved: the feed changed its mind first.
  STATUSES = %w[pending build skip remove keep resolved].freeze

  belongs_to :catalog_plan_variant, optional: true
  belongs_to :catalog_source, optional: true
  belongs_to :decided_by, class_name: 'User', optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :subject_key, :name, presence: true

  scope :pending, -> { where(status: 'pending') }

  def pending? = status == 'pending'
end

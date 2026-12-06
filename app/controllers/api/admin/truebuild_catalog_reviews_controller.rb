# frozen_string_literal: true

# Catalog Changes (Settings, Integrations): what the catalog feeds brought to
# or took from TrueBuild dealers' lots, waiting for a platform admin
# (Truebuild::CatalogReviews). Platform data, platform admins only.
class Api::Admin::TruebuildCatalogReviewsController < ApplicationController
  before_action :require_platform_admin!
  before_action :set_review, only: %i[decide restore]

  ANSWERED_SHOWN = 50

  # GET /api/admin/truebuild_catalog_reviews
  def index
    pending = TruebuildCatalogReview.pending.order(:kind, :name).to_a
    answered = TruebuildCatalogReview.where.not(status: 'pending').order(decided_at: :desc, id: :desc).limit(ANSWERED_SHOWN).to_a
    companies = Company.where(id: (pending + answered).flat_map(&:company_ids).uniq).pluck(:id, :name).to_h
    users = user_names(answered.filter_map(&:decided_by_id))
    estimates = estimates(pending.select { |r| r.kind == 'new' && r.details['priced'] && r.catalog_plan_variant })
    render json: {
      pending: pending.map { |r| json(r, companies, users, estimates) },
      answered: answered.map { |r| json(r, companies, users, estimates) }
    }
  end

  # POST /api/admin/truebuild_catalog_reviews/:id/decide { answer: build|skip|remove|keep }
  def decide
    Truebuild::CatalogReviews.decide!(@review, params.require(:answer).to_s, by: current_user)
    render json: json(@review.reload, names_for(@review), user_names([@review.decided_by_id]), {})
  rescue ArgumentError, ActiveRecord::RecordInvalid => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST /api/admin/truebuild_catalog_reviews/:id/restore — undo a removal
  def restore
    Truebuild::CatalogReviews.restore!(@review)
    render json: json(@review.reload, names_for(@review), user_names([@review.decided_by_id]), {})
  rescue ArgumentError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def set_review
    @review = TruebuildCatalogReview.find(params[:id])
  end

  def user_names(ids) = User.where(id: ids.compact).to_h { |u| [u.id, u.try(:full_name).presence || u.email] }

  def names_for(review) = Company.where(id: review.company_ids).pluck(:id, :name).to_h

  def estimates(reviews)
    reviews.to_h do |r|
      [r.id, Truebuild::Trueview::FactoryRun.estimate([r.catalog_plan_variant], batch: true)[:totals].slice(:drawings, :cost_usd)]
    rescue StandardError
      [r.id, nil]
    end
  end

  def json(review, companies, users, estimates)
    {
      id: review.id, kind: review.kind, status: review.status, name: review.name,
      variant_id: review.catalog_plan_variant_id, dealers: review.company_ids.map { |id| companies[id] || "Company #{id}" },
      homes: review.vehicle_ids.size, details: review.details, estimate: estimates[review.id],
      created_at: review.created_at, decided_at: review.decided_at, decided_by: users[review.decided_by_id],
      factory_run_id: review.factory_run_id
    }
  end
end

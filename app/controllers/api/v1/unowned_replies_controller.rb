# frozen_string_literal: true

# Who is told about email replies on records nobody owns (UnownedReplyRouting).
# Company Settings, Communications, Email.
#
#   GET /api/v1/company/unowned_replies
#   PUT /api/v1/company/unowned_replies   { user_id }   (blank: the admins)
class Api::V1::UnownedRepliesController < ApplicationController
  before_action :set_company_scope

  def show
    return unless authorize_action!('company_settings', 'read')

    render json: UnownedReplyRouting.new(@company).as_json
  end

  def update
    return unless authorize_action!('company_settings', 'update')

    routing = UnownedReplyRouting.new(@company).save!(user_id: params[:user_id])
    render json: routing.as_json
  rescue ArgumentError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end
end

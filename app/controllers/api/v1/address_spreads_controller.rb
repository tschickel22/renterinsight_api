# frozen_string_literal: true

# Copy an address saved on a contact or an account onto its open deals, its
# account and the account's other contacts. See AddressSpreadService.
#
# GET  /api/v1/address_spread/:source_type/:source_id
# POST /api/v1/address_spread/:source_type/:source_id
#      { selections: [{type, id}], billing: bool, delivery: bool, same_as_billing: bool }
class Api::V1::AddressSpreadsController < ApplicationController
  before_action :set_company_scope
  before_action :set_source

  def show
    return unless authorize_action!('crm', 'read')

    service = AddressSpreadService.new(@company, @source, deal_scope: visible_deals)
    render json: { source: service.source_addresses, targets: service.targets }
  end

  def create
    return unless authorize_action!('crm', 'update')

    selections = Array(params[:selections]).map { |s| s.permit(:type, :id).to_h }
    # A person who cannot edit deals still updates the contacts and accounts.
    selections.reject! { |s| s['type'] == 'deal' } unless can?('deals', 'update')

    service = AddressSpreadService.new(@company, @source, deal_scope: visible_deals)
    result = service.apply!(
      selections: selections,
      billing: ActiveModel::Type::Boolean.new.cast(params[:billing]),
      delivery: ActiveModel::Type::Boolean.new.cast(params[:delivery]),
      same_as_billing: ActiveModel::Type::Boolean.new.cast(params[:same_as_billing])
    )
    render json: {
      success: true,
      updated: result[:changed].map { |r| { type: r.class.name.downcase, id: r.id } },
      failed: result[:failed].map { |f| { type: f[:record].class.name.downcase, id: f[:record].id, error: f[:error] } }
    }
  rescue AddressSpreadService::Error => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def set_source
    @source = case params[:source_type]
              when 'contact' then @company.contacts.find_by(id: params[:source_id], is_deleted: false)
              when 'account' then @company.accounts.find_by(id: params[:source_id], is_deleted: false)
              end
    render json: { error: 'Not found' }, status: :not_found unless @source
  end

  # The deals this person can see: everyone's at their locations, as on the
  # deal list.
  def visible_deals
    deals = @company.deals
    return deals unless current_user.uses_rbac? && !current_user.effective_admin?

    location_ids = permission_service.accessible_location_ids
    location_ids.any? ? deals.where(location_id: location_ids) : deals.none
  end
end

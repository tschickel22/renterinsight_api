# frozen_string_literal: true

# The dealer's storewide sale (StorewideSale). One setting, shown on Edit
# Website, Inventory and in TrueBuild pricing.
#
#   GET /api/v1/storewide_sale
#   PUT /api/v1/storewide_sale  { storewide_sale: { active, discount_type, discount_value, starts_on, ends_on, label, makes: [] } }
class Api::V1::StorewideSalesController < ApplicationController
  before_action :set_company_scope

  def show
    return unless authorize_action!('inventory', 'read')

    render json: sale_json
  end

  # Changes prices across the lot, so it takes the permission the markup rules
  # and price list do.
  def update
    return unless authorize_action!('company_settings', 'update')

    # Two saves at once would each put their own sale on half the lot.
    changed = nil
    saved = @company.with_lock do
      @sale = StorewideSale.find_or_initialize_by(company_id: @company.id)
      @sale.assign_attributes(sale_params)
      @sale.updated_by_id = current_user.id
      @sale.save.tap { |ok| changed = apply(@sale) if ok }
    end
    return render json: { errors: @sale.errors.full_messages, error: @sale.errors.full_messages.to_sentence }, status: :unprocessable_entity unless saved

    render json: sale_json.merge(homes_changed: changed)
  end

  private

  def apply(sale)
    @company.association(:storewide_sale).target = sale
    sale.company = @company
    sale.apply!
  end

  # CRITICAL: company_id is never taken from params.
  def sale_params
    params.require(:storewide_sale).permit(:active, :discount_type, :discount_value, :starts_on, :ends_on, :label, makes: [])
  end

  def sale_json
    sale = @company.storewide_sale || StorewideSale.new(company: @company)
    homes = @company.vehicles.where(is_deleted: [false, nil], status: StorewideSale::FOR_SALE_STATUSES)
    on_sale = homes.where(special_discount_source: 'storewide', special_discount_enabled: true)
    unpriced = unpriced_ids(homes)
    {
      sale: { active: sale.active, running: sale.running?, discount_type: sale.discount_type, discount_value: sale.discount_value&.to_f,
              starts_on: sale.starts_on&.iso8601, ends_on: sale.ends_on&.iso8601, label: sale.label, makes: sale.makes },
      make_options: homes.distinct.pluck(:make).map { |m| m.to_s.squish }.reject(&:blank?).uniq(&:downcase).sort_by(&:downcase),
      counts: {
        total: homes.count,
        on_sale: on_sale.where.not(id: unpriced).count,
        own_sale: homes.where(special_discount_enabled: true).where('discount_value > 0').where("special_discount_source IS DISTINCT FROM 'storewide'").count,
        excluded: homes.where(special_discount_source: 'excluded').count,
        # Nothing to take a sale off until these have an asking price or a price book.
        no_price: unpriced.size
      },
      can_edit: !!can?('company_settings', 'update')
    }
  end

  def unpriced_ids(homes)
    bare = homes.where('COALESCE(msrp, 0) = 0 AND COALESCE(sale_price, 0) = 0')
    pricing = Truebuild::InventoryPricing.new(@company)
    linked = bare.where.not(catalog_plan_variant_id: nil).includes(:catalog_plan_variant, :location).to_a
    bare.where(catalog_plan_variant_id: nil).pluck(:id) + linked.select { |v| pricing.summary(v).nil? }.map(&:id)
  end
end

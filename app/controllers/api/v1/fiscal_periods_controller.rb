# frozen_string_literal: true

class Api::V1::FiscalPeriodsController < ApplicationController
  before_action :set_company_scope

  def index
    return unless authorize_action!('accounting', 'read')

    periods = @company.fiscal_periods.includes(:closed_by).ordered
    periods = periods.for_year(params[:fiscal_year].to_i) if params[:fiscal_year].present?

    render json: { items: periods.map { |p| period_json(p) } }
  end

  # POST /api/v1/fiscal_periods/generate
  def generate
    return unless authorize_action!('accounting', 'create')

    year = params[:fiscal_year]&.to_i || Date.current.year
    FiscalPeriod.generate_for_year(@company, year)

    render json: { message: "Generated fiscal periods for #{year}", items: @company.fiscal_periods.for_year(year).ordered }
  end

  # POST /api/v1/fiscal_periods/:id/close
  def close
    return unless authorize_action!('accounting', 'update')

    period = @company.fiscal_periods.find(params[:id])
    period.close!(current_user)

    render json: period_json(period)
  rescue => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST /api/v1/fiscal_periods/:id/reopen
  def reopen
    return unless authorize_action!('accounting', 'update')

    period = @company.fiscal_periods.find(params[:id])
    # A month of a year that has been closed holds numbers Year-End Close has
    # already moved into Retained Earnings, so only a company admin may
    # reopen one. Months of an open year reopen as before.
    if !current_user.effective_admin? &&
       (closing = Accounting::YearEndCloseService.new(@company).closing_entry(period.fiscal_year))
      return render json: { error: "#{period.fiscal_year} has been closed (#{closing.entry_number}). " \
                                   'Only a company admin can reopen a month of a closed year.' },
                    status: :forbidden
    end
    period.reopen!

    render json: period_json(period)
  end

  private

  # The period with who closed it, so the Closed By column can name them
  # (it only had closed_by_id and always showed a dash).
  def period_json(period)
    period.as_json.merge(
      'closed_by' => period.closed_by && {
        'id' => period.closed_by.id,
        'first_name' => period.closed_by.first_name,
        'last_name' => period.closed_by.last_name,
      }
    )
  end
end

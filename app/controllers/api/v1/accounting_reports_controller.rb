# frozen_string_literal: true

class Api::V1::AccountingReportsController < ApplicationController
  include AccountingLocationScoping

  before_action :set_company_scope

  # GET /api/v1/accounting/reports/trial_balance
  def trial_balance
    return unless authorize_action!('financial_reports', 'read')

    as_of = params[:as_of_date] ? Date.parse(params[:as_of_date]) : Date.current
    location_id = params[:location_id].presence || accounting_location_id
    department = params[:department]

    service = Reports::TrialBalanceReportService.new(@company)
    report = service.generate(as_of_date: as_of, location_id: location_id, department: department, basis: report_basis)

    render json: report
  end

  # GET /api/v1/accounting/reports/general_ledger
  def general_ledger
    return unless authorize_action!('financial_reports', 'read')

    start_date = params[:start_date] ? Date.parse(params[:start_date]) : Date.current.beginning_of_month
    end_date = params[:end_date] ? Date.parse(params[:end_date]) : Date.current
    account_id = params[:account_id]

    unless account_id.present?
      return render json: { error: 'account_id is required' }, status: :bad_request
    end

    service = Reports::GeneralLedgerReportService.new(@company)
    report = service.generate(
      account_id: account_id,
      start_date: start_date,
      end_date: end_date,
      # Follows the Accounting View like every other report, so a Trial
      # Balance row opens a ledger for the same location.
      location_id: params[:location_id].presence || accounting_location_id,
      show_voided: ActiveModel::Type::Boolean.new.cast(params[:show_voided]) || false,
      basis: report_basis
    )

    render json: report
  end

  # GET /api/v1/accounting/reports/profit_and_loss
  def profit_and_loss
    return unless authorize_action!('financial_reports', 'read')

    start_date = params[:start_date] ? Date.parse(params[:start_date]) : Date.current.beginning_of_month
    end_date = params[:end_date] ? Date.parse(params[:end_date]) : Date.current

    service = Reports::ProfitAndLossReportService.new(@company)
    report = service.generate(
      start_date: start_date,
      end_date: end_date,
      location_id: params[:location_id].presence || accounting_location_id,
      department: params[:department],
      compare_prior: params[:compare_prior] == 'true',
      basis: report_basis
    )

    render json: report
  end

  # GET /api/v1/accounting/reports/balance_sheet
  def balance_sheet
    return unless authorize_action!('financial_reports', 'read')

    as_of = params[:as_of_date] ? Date.parse(params[:as_of_date]) : Date.current

    service = Reports::BalanceSheetReportService.new(@company)
    report = service.generate(
      as_of_date: as_of,
      location_id: params[:location_id].presence || accounting_location_id,
      basis: report_basis
    )

    render json: report
  end

  # GET /api/v1/accounting/reports/ar_aging
  def ar_aging
    return unless authorize_action!('financial_reports', 'read')

    as_of = params[:as_of_date] ? Date.parse(params[:as_of_date]) : Date.current

    service = Reports::ArAgingReportService.new(@company)
    report = service.generate(as_of_date: as_of, location_id: params[:location_id].presence || accounting_location_id)

    render json: report
  end

  # GET /api/v1/accounting/reports/ap_aging
  def ap_aging
    return unless authorize_action!('financial_reports', 'read')

    as_of = params[:as_of_date] ? Date.parse(params[:as_of_date]) : Date.current

    service = Reports::ApAgingReportService.new(@company)
    report = service.generate(as_of_date: as_of, location_id: params[:location_id].presence || accounting_location_id)

    render json: report
  end

  # GET /api/v1/accounting/reports/departmental_pnl
  def departmental_pnl
    return unless authorize_action!('financial_reports', 'read')

    start_date = params[:start_date] ? Date.parse(params[:start_date]) : Date.current.beginning_of_month
    end_date = params[:end_date] ? Date.parse(params[:end_date]) : Date.current

    service = Reports::DepartmentalPnlReportService.new(@company)
    render json: service.generate(start_date: start_date, end_date: end_date, location_id: params[:location_id].presence || accounting_location_id)
  end

  # GET /api/v1/accounting/reports/sales_tax_summary
  def sales_tax_summary
    return unless authorize_action!('financial_reports', 'read')

    start_date = params[:start_date] ? Date.parse(params[:start_date]) : Date.current.beginning_of_month
    end_date = params[:end_date] ? Date.parse(params[:end_date]) : Date.current

    service = Reports::SalesTaxSummaryReportService.new(@company)
    # Sales tax is always accrual-based — tax is owed at time of sale, not payment
    render json: service.generate(
      start_date: start_date,
      end_date: end_date,
      location_id: params[:location_id].presence || accounting_location_id,
      basis: 'accrual'
    )
  end

  # GET /api/v1/accounting/reports/cash_flow_statement
  def cash_flow_statement
    return unless authorize_action!('financial_reports', 'read')

    start_date = params[:start_date] ? Date.parse(params[:start_date]) : Date.current.beginning_of_year
    end_date = params[:end_date] ? Date.parse(params[:end_date]) : Date.current

    service = Reports::CashFlowStatementReportService.new(@company)
    render json: service.generate(
      start_date: start_date,
      end_date: end_date,
      location_id: params[:location_id].presence || accounting_location_id,
      basis: report_basis
    )
  end

  # GET /api/v1/accounting/dashboard
  def dashboard
    return unless authorize_action!('accounting', 'read')

    service = Accounting::DashboardService.new(@company, location_id: accounting_location_id)
    render json: service.widgets
  end

  # GET /api/v1/accounting/reports/cash_flow_forecast
  def cash_flow_forecast
    return unless authorize_action!('financial_reports', 'read')

    horizon = (params[:horizon_days] || 90).to_i.clamp(7, 365)

    service = Reports::CashFlowForecastService.new(@company)
    report = service.generate(
      horizon_days: horizon,
      location_id: params[:location_id].presence || accounting_location_id
    )

    render json: report
  end

  # GET /api/v1/accounting/reports/floor_plan
  def floor_plan
    return unless authorize_action!('inventory_reports', 'read')

    service = Accounting::FloorPlanService.new(@company)
    render json: service.report(location_id: params[:location_id].presence || accounting_location_id)
  end

  # GET /api/v1/accounting/reports/deal_profitability
  # Sales management report, not an accounting one: which deals closed, at what
  # price, by whom. Cost and margin are a separate question from whether the
  # report opens, so they keep their own gate — the same one stock_list and
  # salesperson_gp_pipeline already use. Without it, moving this report off the
  # accounting key would hand landed cost and margin to every sales rep.
  def deal_profitability
    return unless authorize_action!('sales_reports', 'read')

    start_date = params[:start_date] ? Date.parse(params[:start_date]) : Date.current.beginning_of_year
    end_date = params[:end_date] ? Date.parse(params[:end_date]) : Date.current

    service = Reports::DealProfitabilityReportService.new(@company)
    report = service.generate(
      start_date: start_date,
      end_date: end_date,
      location_id: params[:location_id].presence || accounting_location_id,
      salesperson_id: params[:salesperson_id]
    )

    can_view_costs = current_user&.has_permission?('deals', 'read', scope: 'view_cost_details') || false
    render json: Reports::CostVisibility.apply(report, can_view_costs: can_view_costs)
  end

  # GET /api/v1/accounting/reports/project_profitability
  # GET /api/v1/accounting/reports/project_budget
  # Job cost is what the project's Costs & Budget tab already shows, so the
  # reports open on projects:read. The deal's gross and anything derived from
  # it stays behind deals:read:view_cost_details, as on Deal Profitability.
  PROJECT_GROSS_KEYS = %i[front_gross after_job_cost margin].freeze
  PROJECT_GROSS_SUMMARY_KEYS = %i[gross_project_count total_front_gross total_after_job_cost margin].freeze

  def project_profitability
    return unless authorize_action!('projects', 'read')

    report = Reports::ProjectJobCostReportService.new(@company).profitability(**project_report_filters)
    can_view_costs = current_user&.has_permission?('deals', 'read', scope: 'view_cost_details') || false
    unless can_view_costs
      report[:projects] = report[:projects].map { |row| row.except(*PROJECT_GROSS_KEYS) }
      report[:summary] = report[:summary].except(*PROJECT_GROSS_SUMMARY_KEYS)
    end
    render json: report.merge(can_view_costs: can_view_costs)
  end

  def project_budget
    return unless authorize_action!('projects', 'read')

    render json: Reports::ProjectJobCostReportService.new(@company).budget(**project_report_filters)
  end

  # GET /api/v1/accounting/reports/deal_funding
  # What each approved deal sold for, has received and still owes, by draw.
  # Opens on sales_reports:read like Deal Profitability. The books check is
  # accounting's view of the ledger (financial_reports:read) and job cost is a
  # cost figure (deals:read:view_cost_details).
  DEAL_FUNDING_BOOKS_KEYS = %i[books_owed books_difference books_check unposted_payments].freeze

  def deal_funding
    return unless authorize_action!('sales_reports', 'read')

    report = Reports::DealFundingReportService.new(@company).generate(
      location_id: params[:location_id].presence || accounting_location_id,
      status: params[:status].presence&.split(','),
      start_date: optional_date(params[:start_date]),
      end_date: optional_date(params[:end_date]),
      payment_type: params[:payment_type].presence,
      lender: params[:lender].presence
    )
    can_view_costs = current_user&.has_permission?('deals', 'read', scope: 'view_cost_details') || false
    can_view_books = current_user&.has_permission?('financial_reports', 'read') || false
    hidden = []
    hidden << :job_cost unless can_view_costs
    hidden.concat(DEAL_FUNDING_BOOKS_KEYS) unless can_view_books
    if hidden.any?
      report[:deals] = report[:deals].map { |row| row.except(*hidden) }
      report[:summary] = report[:summary].except(:books_issue_count) unless can_view_books
    end
    render json: report.merge(can_view_costs: can_view_costs, can_view_books: can_view_books)
  end

  # GET /api/v1/accounting/locations
  # Returns the list of locations available to the accounting location bar,
  # with the Corporate location surfaced first.
  def accounting_locations
    return unless authorize_action!('accounting', 'read')

    locations = @company.locations
                        .where(active: true, is_deleted: false)
                        .order(is_corporate: :desc, name: :asc)

    render json: locations.map { |loc|
      {
        id: loc.id,
        name: loc.name,
        code: loc.code,
        is_corporate: loc.is_corporate
      }
    }
  end

  # GET /api/v1/accounting/reports/source_entries
  def source_entries
    return unless authorize_action!('journal_entries', 'read')

    entity_type = params[:entity_type]
    entity_id = params[:entity_id]

    entries = @company.journal_entries
      .where(source_entity_type: entity_type, source_entity_id: entity_id)
      .includes(:journal_entry_lines)
      .order(entry_date: :desc)

    render json: {
      items: entries.as_json(
        include: {
          journal_entry_lines: {
            include: { chart_of_account: { only: [:id, :account_number, :name] } }
          }
        }
      ),
      total: entries.count
    }
  end

  private

  # Resolve the reporting basis: explicit param wins, otherwise fall back to the
  # company's configured accounting_method, otherwise 'accrual'.
  def report_basis
    raw = params[:basis].to_s.downcase.strip
    return raw if %w[cash accrual].include?(raw)

    AccountingSettings.for_company(@company).accounting_method.presence || 'accrual'
  end

  def project_report_filters
    {
      status: params[:status].presence&.split(','),
      location_id: params[:location_id].presence || accounting_location_id,
      start_date: optional_date(params[:start_date]),
      end_date: optional_date(params[:end_date]),
      project_id: params[:project_id].presence
    }
  end

  # A malformed date is ignored, never a reason to drop the other filters.
  def optional_date(value)
    value.present? ? Date.parse(value.to_s) : nil
  rescue Date::Error
    nil
  end
end

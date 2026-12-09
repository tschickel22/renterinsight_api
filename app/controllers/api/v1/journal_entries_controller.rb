# frozen_string_literal: true

class Api::V1::JournalEntriesController < ApplicationController
  include AccountingLocationScoping

  before_action :set_company_scope
  before_action :set_journal_entry, only: [:show, :update, :void, :destroy]

  IMPORTED_REFUSAL = 'Imported from QuickBooks: it cannot be changed here. The books tie to QuickBooks through it; ' \
                     'to change it, roll back the switch under Accounting, Import Data.'

  def index
    return unless authorize_action!('journal_entries', 'read')

    entries = @company.journal_entries.includes(:journal_entry_lines, :posted_by)

    # Filter by accounting location bar (separate from the global location selector)
    je_ids = je_ids_for_accounting_location
    entries = entries.where(id: je_ids) if je_ids

    # Stats are computed BEFORE the user's source_type / is_void / date filters,
    # so the cards always show the unfiltered baseline within the current
    # accounting location. (Matches CLAUDE.md: "Count stats BEFORE search filter".)
    # The cards count what the list shows: no voided entry and no reversal of
    # one, and Manual is what the Manual filter lists (Tom, 2026-12-08).
    manual_sources    = %w[manual quick_entry]
    recurring_sources = %w[recurring]
    posted_scope = entries.without_voids

    stats = {
      total:  posted_scope.count,
      posted: posted_scope.count,
      voided: entries.voided.count,
      manual: posted_scope.where(source_type: 'manual').count,
      auto:   posted_scope.where(
                'source_type IS NULL OR source_type NOT IN (?)',
                manual_sources + recurring_sources
              ).count,
    }

    # Translate the "auto" pseudo-source into the same NOT IN clause so the
    # Auto-Posted card click filters to the broad bucket (not just literal 'auto').
    case params[:source_type]
    when 'auto'
      entries = entries.where(
        'source_type IS NULL OR source_type NOT IN (?)',
        manual_sources + recurring_sources
      )
    when nil, ''
      # no-op
    else
      entries = entries.where(source_type: params[:source_type])
    end
    entries = entries.where(is_void: params[:is_void]) if params[:is_void].present?
    entries = entries.without_voids if ActiveModel::Type::Boolean.new.cast(params[:hide_voided])
    if params[:start_date].present? && params[:end_date].present?
      entries = entries.for_date_range(params[:start_date], params[:end_date])
    end

    if params[:search].present?
      search_term = "%#{params[:search]}%"
      entries = entries.where(
        "entry_number ILIKE ? OR memo ILIKE ?",
        search_term, search_term
      )
    end

    sort_by = params[:sort_by] || 'entry_date'
    sort_order = params[:sort_order]&.downcase == 'asc' ? :asc : :desc
    entries = entries.order(sort_by => sort_order)

    filtered_count = entries.count
    # Expenses & Income summed only the page it had loaded, so its Total
    # Expenses, Total Income and Net cards changed with the page.
    quick_totals = quick_entry_totals(entries) if params[:source_type] == 'quick_entry'

    page = (params[:page] || 1).to_i
    per_page = [(params[:per_page] || 50).to_i, 200].min
    entries = entries.offset((page - 1) * per_page).limit(per_page).to_a
    # deletable: whether the server would take a Delete, so the screens show
    # it only where it works (closed months are known only here).
    closed_periods = @company.fiscal_periods.where(status: %w[closed locked]).to_a
    items = entries.map do |je|
      je.as_json(
        methods: [:imported_from_quickbooks],
        include: {
          journal_entry_lines: {
            include: { chart_of_account: { only: [:id, :account_number, :name, :account_type] } }
          },
          posted_by: { only: [:id, :email, :first_name, :last_name] }
        }
      ).merge('deletable' => je.deletable?(closed_periods: closed_periods))
    end

    render json: {
      items: items,
      meta: {
        total: filtered_count,
        page: page,
        per_page: per_page,
        total_pages: (filtered_count.to_f / per_page).ceil,
        stats: stats,
        quick_totals: quick_totals
      }.compact
    }
  end

  def show
    return unless authorize_action!('journal_entries', 'read')

    render json: @journal_entry.as_json(
      methods: [:imported_from_quickbooks],
      include: {
        journal_entry_lines: {
          include: {
            chart_of_account: { only: [:id, :account_number, :name, :account_type] },
            location: { only: [:id, :name] },
            contact: { only: [:id, :first_name, :last_name, :company_name] },
            deal: { only: [:id, :title] },
            vehicle: { only: [:id, :year, :make, :model, :stock_number] }
          }
        },
        posted_by: { only: [:id, :email, :first_name, :last_name] },
        voided_by: { only: [:id, :email, :first_name, :last_name] },
        reversed_by: { only: [:id, :entry_number] }
      }
    ).merge('deletable' => @journal_entry.deletable?)
  end

  def create
    return unless authorize_action!('journal_entries', 'create')

    entry = @company.journal_entries.build(journal_entry_params)
    entry.posted_by = current_user
    entry.source_type = 'manual'
    entry.hand_entered = true

    if entry.save
      render json: entry.as_json(
        include: { journal_entry_lines: { include: { chart_of_account: { only: [:id, :account_number, :name] } } } }
      ), status: :created
    else
      render json: { errors: entry.errors }, status: :unprocessable_entity
    end
  end

  def update
    return unless authorize_action!('journal_entries', 'update')

    if @journal_entry.imported_from_quickbooks?
      return render json: { error: IMPORTED_REFUSAL }, status: :unprocessable_entity
    end

    if @journal_entry.locked?
      return render json: { error: 'Cannot edit a locked journal entry' }, status: :unprocessable_entity
    end

    if @journal_entry.is_void?
      return render json: { error: 'Cannot edit a voided journal entry' }, status: :unprocessable_entity
    end

    @journal_entry.hand_entered = true
    if @journal_entry.update(journal_entry_params)
      render json: @journal_entry.as_json(
        include: { journal_entry_lines: { include: { chart_of_account: { only: [:id, :account_number, :name] } } } }
      )
    else
      render json: { errors: @journal_entry.errors }, status: :unprocessable_entity
    end
  end

  # POST /api/v1/journal_entries/:id/void
  def void
    return unless authorize_action!('journal_entries', 'update')

    if @journal_entry.imported_from_quickbooks?
      return render json: { error: IMPORTED_REFUSAL }, status: :unprocessable_entity
    end

    if @journal_entry.is_void?
      return render json: { error: 'Entry is already voided' }, status: :unprocessable_entity
    end

    # Voiding a Year-End Close entry reopens the year, which would let anyone
    # past the admin-only reopen of a closed year's months.
    if @journal_entry.is_closing? && !current_user.effective_admin?
      return render json: { error: 'This is a Year-End Close entry. Only a company admin can void it and reopen the year.' },
                    status: :forbidden
    end

    @journal_entry.void!(current_user)
    render json: { message: 'Journal entry voided', journal_entry: @journal_entry }
  rescue => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # DELETE /api/v1/journal_entries/:id
  def destroy
    return unless authorize_action!('journal_entries', 'delete')

    if @journal_entry.imported_from_quickbooks?
      return render json: { error: IMPORTED_REFUSAL }, status: :unprocessable_entity
    end

    # Voided, auto-posted, locked (reversals, closed months) and
    # closed-period entries are refused. A reversal used to be deletable, and
    # deleting it quietly un-voided the original; deleting a voided entry
    # took its reversal with it and erased the void.
    if (refusal = @journal_entry.deletion_refusal)
      return render json: { error: refusal }, status: :unprocessable_entity
    end

    @journal_entry.destroy!
    head :no_content
  rescue => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST /api/v1/journal_entries/:id/upload_attachment
  def upload_attachment
    return unless authorize_action!('accounting', 'update')

    je = @company.journal_entries.find(params[:id])
    file = params[:file]
    return render json: { error: 'No file provided' }, status: :bad_request unless file

    result = PrivateFiles.upload(file, folder: "journal_entries/#{@company.id}/#{je.id}")

    attachment = {
      'url' => result[:ref],
      's3_key' => result[:key],
      'filename' => file.original_filename,
      'size' => result[:size],
      'content_type' => result[:content_type],
      'uploaded_at' => Time.current.iso8601,
      'uploaded_by_id' => current_user&.id
    }

    je.update!(attachments: (je.attachments || []) + [attachment])
    render json: PrivateFiles.presign_attachments([attachment], 'url').first
  rescue => e
    render json: { error: "Upload failed: #{e.message}" }, status: :unprocessable_entity
  end

  # DELETE /api/v1/journal_entries/:id/delete_attachment
  def delete_attachment
    return unless authorize_action!('accounting', 'update')

    je = @company.journal_entries.find(params[:id])
    s3_key = params[:s3_key]
    return render json: { error: 'No s3_key provided' }, status: :bad_request unless s3_key.present?

    # Only a file attached to this entry; the key comes from the client.
    att = (je.attachments || []).find { |a| a['s3_key'] == s3_key }
    return render json: { error: 'Attachment not found' }, status: :not_found unless att

    PrivateFiles.delete(att['url'].presence || s3_key)
    je.update!(attachments: (je.attachments || []) - [att])
    render json: { message: 'Attachment deleted' }
  end

  private

  # Totals for Expenses & Income over every entry the filters match, not one
  # page. An entry counts the way the screen reads it (deriveTx in
  # RecordTransactionPage): its first expense line with a debit is an
  # expense, otherwise its first revenue line with a credit is income.
  # Voided entries and their reversals are left out, as the cards always did.
  def quick_entry_totals(entries)
    ids = entries.without_voids.unscope(:includes, :order).select(:id)
    rows = JournalEntryLine.joins(:chart_of_account)
                           .where(journal_entry_id: ids)
                           .order(:journal_entry_id, :id)
                           .pluck(:journal_entry_id, 'chart_of_accounts.account_type', :debit_amount, :credit_amount)
    expenses = 0.to_d
    income = 0.to_d
    rows.group_by(&:first).each_value do |lines|
      if (line = lines.find { |_, type, debit, _| type == 'expense' && debit.to_d.positive? })
        expenses += line[2].to_d
      elsif (line = lines.find { |_, type, _, credit| type == 'revenue' && credit.to_d.positive? })
        income += line[3].to_d
      end
    end
    { total_expenses: expenses.to_f, total_income: income.to_f, net: (income - expenses).to_f }
  end

  def set_journal_entry
    @journal_entry = @company.journal_entries.find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: 'Journal entry not found' }, status: :not_found
  end

  def journal_entry_params
    params.require(:journal_entry).permit(
      :entry_date, :memo, :is_adjusting,
      journal_entry_lines_attributes: [
        :id, :chart_of_account_id, :debit_amount, :credit_amount,
        :memo, :location_id, :department, :contact_id, :deal_id,
        :vehicle_id, :project_id, :position, :_destroy
      ]
    )
  end
end

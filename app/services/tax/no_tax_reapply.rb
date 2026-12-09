# frozen_string_literal: true

module Tax
  # "Re-apply this list to open deals" (Accounting settings, Home sale tax
  # rules, Items not taxed). The list only decides a line when the line is
  # added (Tax::NoTaxList), so a dealer who changes the list brings open deals
  # in line with it here, on purpose, after seeing what would change.
  #
  # A line flips to untaxed when the list names it, and back to taxed when the
  # list made it untaxed and no longer names it. A line the rep set by hand
  # (or one untaxed before anyone kept who set it) is left alone, and so is
  # the home itself.
  #
  # Skipped, and listed with the reason: a won deal and one posted to the
  # books (their tax is what they closed with), and a deal whose Deal Sheet is
  # locked by a signed agreement or has one out for signature. A lost or
  # deleted deal is not open and is not looked at.
  class NoTaxReapply
    def initialize(company, state)
      @company = company
      @state = Tax::DealTax.state_code(state)
      @list = Tax::NoTaxList.entries(company, @state)
    end

    attr_reader :state, :list

    # { state:, entries:, deals: [...], skipped: [...], tax_change: } and
    # nothing written.
    def preview
      run(apply: false)
    end

    # The same, done. deal_ids: only these deals (the ones the preview showed).
    def apply!(deal_ids: nil)
      run(apply: true, only: deal_ids&.map(&:to_i))
    end

    private

    def run(apply:, only: nil)
      deals = []
      skipped = []
      candidates.each do |deal|
        next if only && !only.include?(deal.id)

        flips = flips_for(deal)
        next if flips.empty?

        row = { id: deal.id, deal_number: deal.deal_number, name: deal.name, customer: deal.customer_name.presence,
                stage: deal.stage, deal_sheet: sheet_of(deal).present?, lines: flips.map { |f| f.except(:record) } }
        if (reason = skip_reason(deal))
          skipped << row.merge(reason: reason)
          next
        end

        before = tax_now(deal)
        after = before.is_a?(String) ? before : (apply ? apply_to(deal, flips) : tax_with(deal, flips))
        if after.is_a?(String)
          skipped << row.merge(reason: after)
          next
        end
        deals << row.merge(tax_before: before.to_f, tax_after: after.to_f, tax_change: (after - before).to_f)
      end
      { state: @state, entries: @list, applied: apply, deals: deals, skipped: skipped,
        lines: deals.sum { |d| d[:lines].size }, tax_change: deals.sum { |d| d[:tax_change].to_d }.to_f }
    end

    # Open home sales taxed in this state.
    def candidates
      return [] if @state.blank?

      lost = @company.lost_stage_keys
      @company.deals.active.where.not(stage: lost).includes(:deal_products, :location).order(:id).select do |deal|
        Tax::DealTax.home_sale?(deal) && Tax::DealTax.taxing_state(deal) == @state
      end
    end

    def sheet_of(deal)
      build = deal.home_build
      build&.live? ? build : nil
    end

    # The lines whose flag the list would change: [{ id, name, from:, to:, entry:, record: }].
    def flips_for(deal)
      if (build = sheet_of(deal))
        untaxed_tags = Truebuild::DealBuild.untaxed_tags_for(deal)
        build.lines.reload.reject { |l| l.kind == 'base' || l.required_fee? }.filter_map do |line|
          flip(line, line.label, Truebuild::DealBuild.no_tax_line?(line, untaxed_tags), line.metadata.to_h['no_tax_by'])
        end
      else
        deal.deal_products.reload.reject { |dp| dp.home_line_item? || Tax::NoTaxList.home_note?(dp.notes) }.filter_map do |dp|
          flip(dp, dp.product_name, Tax::NoTaxList.untaxed_note?(dp.notes), Tax::NoTaxList.choice(dp.notes))
        end
      end
    end

    def flip(record, name, untaxed, by)
      return nil if by == 'rep' || name.blank?

      entry = Tax::NoTaxList.entry_for(@list, name)
      if entry && !untaxed
        { id: record.id, name: name, from: 'taxed', to: 'not taxed', entry: entry, untaxed: true, record: record }
      elsif !entry && untaxed && by == 'list'
        { id: record.id, name: name, from: 'not taxed', to: 'taxed', entry: nil, untaxed: false, record: record }
      end
    end

    def skip_reason(deal)
      return 'Won: its tax is what it closed with' if deal.stage_is_won?
      return 'Posted to the books: its tax is what it closed with' if deal.gl_posted?

      if (build = sheet_of(deal))
        return 'The Deal Sheet is locked by a signed agreement' if build.locked?

        out = Agreements::DealSheetLock.out_for_signature(build)
        return "#{out.agreement_number} is out for signature" if out
      else
        agreements = @company.agreements.where(deal_id: deal.id).select { |a| Agreements::DealSheetLock.purchase?(a) }
        out = agreements.find { |a| Agreements::DealSheetLock::OPEN.include?(a.status) }
        return "#{out.agreement_number} is out for signature" if out

        signed = agreements.find { |a| a.status == Agreement::STATUS_COMPLETED }
        return "#{signed.agreement_number} is signed" if signed
      end
      nil
    end

    # The tax the deal collects now, worked out the same way as after.
    def tax_now(deal)
      tax_with(deal, [])
    end

    def tax_with(deal, flips)
      changes = flips.to_h { |f| [f[:id], f[:untaxed]] }
      if (build = sheet_of(deal))
        Truebuild::DealBuild.new(build).tax_with(changes)
      else
        lines = Tax::DealLines.new(deal)
        lines.applies? ? lines.result(untaxed: changes)[:collected].to_d : deal.tax_amount.to_d
      end
    rescue StandardError => e
      Rails.logger.error("[Tax::NoTaxReapply] deal #{deal.id}: #{e.class} #{e.message}")
      "Could not work out its tax (#{e.message})"
    end

    def apply_to(deal, flips)
      ActiveRecord::Base.transaction do
        if (build = sheet_of(deal))
          flips.each do |f|
            meta = f[:record].metadata.to_h.merge('no_tax' => f[:untaxed])
            f[:untaxed] ? meta['no_tax_by'] = 'list' : meta.delete('no_tax_by')
            f[:record].update!(metadata: meta)
          end
          Truebuild::DealBuild.new(build).reprice!
          build.reload.totals.to_h.dig('tax', 'collected').to_d
        else
          flips.each do |f|
            dp = f[:record]
            attrs = { notes: Tax::NoTaxList.with_tax(dp.notes, untaxed: f[:untaxed], by: f[:untaxed] ? 'list' : nil) }
            attrs[:tax] = 0 if f[:untaxed]
            dp.update!(attrs)
          end
          Tax::DealLines.refresh!(deal)
          deal.reload.tax_amount.to_d
        end
      end
    rescue StandardError => e
      Rails.logger.error("[Tax::NoTaxReapply] apply deal #{deal.id}: #{e.class} #{e.message}")
      "Could not change it (#{e.message})"
    end
  end
end

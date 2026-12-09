# frozen_string_literal: true

module Reports
  class ApAgingReportService
    def initialize(company)
      @company = company
    end

    # Ages what the company owes on its bills: the documents that post to
    # Accounts Payable. It used to age purchase orders, which post nothing,
    # so the total did not match the books (outline issue 3, 2026-12-09).
    # Draft bills are not on the books yet and void or paid ones owe nothing.
    def generate(as_of_date: Date.current, location_id: nil)
      bills = @company.bills
        .includes(:vendor, :contact)
        .unpaid
        .where(is_deleted: false)
        .where('balance_due > 0')
        .order(:due_date, :bill_date, :id)

      bills = bills.where(location_id: location_id) if location_id

      buckets = { current: [], days_1_30: [], days_31_60: [], days_61_90: [], days_90_plus: [] }
      totals = { current: BigDecimal('0'), days_1_30: BigDecimal('0'), days_31_60: BigDecimal('0'), days_61_90: BigDecimal('0'), days_90_plus: BigDecimal('0') }

      bills.each do |bill|
        balance = bill.balance_due.to_d
        due_date = bill.due_date || bill.bill_date
        days_past = (as_of_date - due_date).to_i

        row = {
          id: bill.id,
          reference_number: bill.bill_number.presence || bill.reference_number.presence || "##{bill.id}",
          party: {
            id: bill.vendor_id,
            name: vendor_name(bill)
          },
          document_date: bill.bill_date.to_s,
          due_date: due_date.to_s,
          total: bill.total_amount,
          balance_due: balance,
          days_past_due: [days_past, 0].max
        }

        bucket = case days_past
                 when ..0 then :current
                 when 1..30 then :days_1_30
                 when 31..60 then :days_31_60
                 when 61..90 then :days_61_90
                 else :days_90_plus
                 end

        buckets[bucket] << row
        totals[bucket] += balance
      end

      grand_total = totals.values.sum

      {
        as_of_date: as_of_date,
        location_id: location_id,
        buckets: {
          current: { label: 'Current', items: buckets[:current], total: totals[:current] },
          days_1_30: { label: '1-30 Days', items: buckets[:days_1_30], total: totals[:days_1_30] },
          days_31_60: { label: '31-60 Days', items: buckets[:days_31_60], total: totals[:days_31_60] },
          days_61_90: { label: '61-90 Days', items: buckets[:days_61_90], total: totals[:days_61_90] },
          days_90_plus: { label: '90+ Days', items: buckets[:days_90_plus], total: totals[:days_90_plus] }
        },
        grand_total: grand_total,
        summary: {
          total_items: buckets.values.flatten.count,
          current_pct: grand_total.zero? ? 0 : (totals[:current] / grand_total * 100).round(1),
          past_due_pct: grand_total.zero? ? 0 : ((grand_total - totals[:current]) / grand_total * 100).round(1)
        }
      }
    end

    private

    def vendor_name(bill)
      bill.vendor&.name.presence ||
        bill.vendor_name.presence ||
        [bill.contact&.first_name, bill.contact&.last_name].compact.join(' ').presence ||
        'Unknown'
    end
  end
end

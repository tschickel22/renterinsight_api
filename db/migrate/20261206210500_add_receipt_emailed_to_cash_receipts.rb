# frozen_string_literal: true

# When a payment recorded on a deal was emailed to the buyer as a receipt, and
# to whom, so the deal's Payments Received list shows it and a resend is a
# deliberate choice.
class AddReceiptEmailedToCashReceipts < ActiveRecord::Migration[8.0]
  def change
    add_column :cash_receipts, :receipt_emailed_at, :datetime
    add_column :cash_receipts, :receipt_emailed_to, :string
  end
end

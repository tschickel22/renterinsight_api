# frozen_string_literal: true

# A line on a bill for a job can say it is not for any job (a showroom
# expense on the same invoice). A blank project_id means "same as the bill",
# so the choice needs its own flag.
class AddNoProjectToBillLineItems < ActiveRecord::Migration[8.0]
  def change
    add_column :bill_line_items, :no_project, :boolean, default: false, null: false
  end
end

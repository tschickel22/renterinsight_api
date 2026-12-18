# frozen_string_literal: true

# Several vendors on a project, a phase, and a template's defaults. The single
# vendor column stays as the lead vendor (see VendorList).
class AddAdditionalVendorsToProjectsAndTemplates < ActiveRecord::Migration[8.0]
  TABLES = %i[projects project_phases project_templates project_template_phases project_template_phase_tasks].freeze

  def change
    TABLES.each { |table| add_column table, :additional_vendor_ids, :bigint, array: true, default: [], null: false }
  end
end

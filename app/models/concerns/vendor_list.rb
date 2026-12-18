# frozen_string_literal: true

# Several vendors on one project, phase or template item (Tom, 2026-12-18).
#
#   vendor_list :assigned_vendor_ids, lead: :assigned_vendor_id
#
# The lead vendor stays in the single column every record already had, which
# bids, installer links and older rows read and write. The others sit beside it
# in additional_vendor_ids. The list is the lead first, then the others, so a
# row written before the list existed reads as a list of one.
module VendorList
  extend ActiveSupport::Concern

  def self.clean(ids)
    Array(ids).filter_map { |id| id.to_i if id.present? && id.to_i.positive? }.uniq
  end

  class_methods do
    def vendor_list(name, lead:)
      define_method(name) { VendorList.clean([self[lead], *additional_vendor_ids]) }

      define_method("#{name}=") do |ids|
        first, *others = VendorList.clean(ids)
        self[lead] = first
        self.additional_vendor_ids = others
      end

      # The vendors themselves, in list order. Just the lead needs no query
      # beyond the association, which the project page already preloads.
      singular = lead.to_s.delete_suffix('_id')
      define_method(singular.pluralize) do
        ids = public_send(name)
        next [public_send(singular)].compact if ids.size <= 1 && ids.first == self[lead]

        found = Vendor.where(id: ids).index_by(&:id)
        ids.filter_map { |id| found[id] }
      end

      # Rows where any of these vendors is on the list.
      scope :with_any_vendor, lambda { |ids|
        ids = VendorList.clean(ids)
        next none if ids.empty?

        where(lead => ids).or(where("#{table_name}.additional_vendor_ids && ARRAY[?]::bigint[]", ids))
      }
    end
  end
end

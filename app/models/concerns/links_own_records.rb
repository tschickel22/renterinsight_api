# frozen_string_literal: true

# Refuses a link to another company's record. A deal and a Deal Desk scenario copy
# their home's price and cost, so saving an id from a request unchecked handed over
# another dealer's numbers (2026-12-14).
#
#   links_own_records vehicle: 'home', account: 'account'
#
# Only a new or changed link is checked, so a record whose link went stale still
# saves. Unscoped, because a merged contact or account is still the company's own.
module LinksOwnRecords
  extend ActiveSupport::Concern

  class_methods do
    def links_own_records(labels)
      validate do
        labels.each do |name, label|
          link = self.class.reflect_on_association(name)
          id = self[link.foreign_key]
          next if id.blank? || company_id.blank?
          next unless new_record? || will_save_change_to_attribute?(link.foreign_key)
          next if link.klass.unscoped.exists?(id: id, company_id: company_id)

          errors.add(:base, "That #{label} was not found.")
        end
      end
    end
  end
end

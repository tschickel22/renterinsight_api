# frozen_string_literal: true

# One try at an outline in a factory run, kept while a Claude Code session
# checks it (Truebuild::Trueview::OutlineChecks).
class TruebuildOutlineCheck < ApplicationRecord
  belongs_to :factory_run, class_name: 'TruebuildFactoryRun', foreign_key: :truebuild_factory_run_id, inverse_of: false

  # traced: painted, not asked about yet. waiting: for a session's verdict.
  # answered: it has one. api: nobody answered in time, the API checks it.
  validates :status, inclusion: { in: %w[traced waiting answered api] }
  validates :source_url, :surface, presence: true
end

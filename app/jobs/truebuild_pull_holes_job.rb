# frozen_string_literal: true

# Every 10 minutes (config/recurring.yml): photos with a pulls layer get the
# patch and cabinet copies without the photo's own pulls (PullHoles), for
# pulls and cabinet colors drawn since. Nothing is drawn; a photo already up
# to date costs one query.
class TruebuildPullHolesJob < ApplicationJob
  queue_as :low
  limits_concurrency to: 1, key: 'truebuild-pull-holes', duration: 1.hour

  def perform
    Truebuild::Trueview::PullHoles.sweep
  end
end

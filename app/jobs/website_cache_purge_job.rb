# frozen_string_literal: true

# Clears a site's stored pages so a publish shows at once instead of when the
# five minute copies run out.
#
# In the background because it is a third-party call on the path of Publish. If
# it never succeeds the site still updates by itself within minutes, so it gives
# up quietly after a few tries rather than counting as a failed job.
class WebsiteCachePurgeJob < ApplicationJob
  queue_as :default

  retry_on StandardError, wait: 10.seconds, attempts: 3 do |job, error|
    Rails.logger.warn("[WebsiteCachePurge] website #{job.arguments.first} not cleared: #{error.message}")
  end

  def perform(website_id)
    website = Website.find_by(id: website_id)
    return if website.nil? || !CloudflareSaasService.configured?

    hosts = website.served_hosts
    CloudflareSaasService.new.purge_hosts(hosts) if hosts.any?
  end
end

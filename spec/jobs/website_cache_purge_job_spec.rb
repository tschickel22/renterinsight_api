# frozen_string_literal: true

require 'rails_helper'

# Best Buy Homes, 2026-12-18: published new hours, opened the live site and
# still saw the old ones, from a copy stored before the publish.
RSpec.describe WebsiteCachePurgeJob, type: :job do
  include ActiveJob::TestHelper

  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:website) do
    company.websites.create!(location_id: company.locations.create!(name: 'Lot').id, name: 'Best Homes',
                             slug: "s-#{SecureRandom.hex(4)}", subdomain: "best-#{SecureRandom.hex(4)}")
  end
  let(:cloudflare) { instance_double(CloudflareSaasService, purge_hosts: true) }

  before do
    allow(CloudflareSaasService).to receive(:configured?).and_return(true)
    allow(CloudflareSaasService).to receive(:new).and_return(cloudflare)
  end

  it 'runs on every publish and on unpublish, not on an ordinary save' do
    website
    expect { website.publish! }.to have_enqueued_job(described_class).with(website.id)
    expect { website.publish! }.to have_enqueued_job(described_class)
    expect { website.unpublish! }.to have_enqueued_job(described_class)
    expect { website.update!(name: 'Better Homes') }.not_to have_enqueued_job(described_class)
  end

  it 'clears the platform address and the custom domain' do
    company.company_domains.create!(hostname: 'best-homes.test', website_id: website.id,
                                    verification_status: 'active', web_enabled: true)
    described_class.perform_now(website.id)

    expect(cloudflare).to have_received(:purge_hosts).with([website.platform_host, 'best-homes.test'])
  end

  it 'gives up quietly when Cloudflare refuses' do
    allow(cloudflare).to receive(:purge_hosts).and_raise(CloudflareSaasService::CloudflareError, 'Authentication error')
    website

    expect { perform_enqueued_jobs { described_class.perform_later(website.id) } }.not_to raise_error
    expect(cloudflare).to have_received(:purge_hosts).exactly(3).times
  end

  it 'does nothing where Cloudflare is not set up' do
    allow(CloudflareSaasService).to receive(:configured?).and_return(false)
    described_class.perform_now(website.id)

    expect(cloudflare).not_to have_received(:purge_hosts)
  end
end

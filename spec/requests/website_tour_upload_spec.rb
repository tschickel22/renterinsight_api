# frozen_string_literal: true

require 'rails_helper'

# Keystead at Wheatland, 2026-12-05: the owners made 3D tours of their two model
# homes with Claude, each one self-contained HTML file, and asked for them on
# the site. The 3D Home Tours block frames the uploaded file, so the file has to
# be served as a page (text/html), even when the browser calls it something else.
RSpec.describe 'Uploading a 3D tour file', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:location) do
    company.locations.create!(name: 'Wheatland', address_line1: '1 Main St', city: 'Wheatland',
                              state: 'WY', zip_code: '82201', timezone: 'America/Denver')
  end
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:auth_headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  let(:website) { company.websites.create!(location_id: location.id, name: 'Keystead', slug: "s-#{SecureRandom.hex(4)}") }

  def upload(file)
    uploaded = []
    service = instance_double(S3UploadService)
    allow(service).to receive(:upload) do |f, folder:|
      uploaded << { content_type: f.content_type, folder: folder }
      { url: "https://renterinsight-website-assets-staging.s3.us-west-2.amazonaws.com/#{folder}/t.html", key: "#{folder}/t.html",
        size: 120, content_type: f.content_type }
    end
    allow(S3UploadService).to receive(:new).and_return(service)
    post "/api/v1/websites/#{website.id}/media", params: { file: file }, headers: auth_headers
    uploaded.first
  end

  it 'stores the tour in the tours folder as text/html, whatever the browser called it' do
    file = Rack::Test::UploadedFile.new(StringIO.new('<!doctype html><title>tour</title>'), 'application/octet-stream',
                                        original_filename: 'high-plains-2049-3d-tour.html')
    sent = upload(file)

    expect(response).to have_http_status(:created)
    expect(sent[:folder]).to eq("websites/#{website.id}/tours")
    expect(sent[:content_type]).to eq('text/html; charset=utf-8')
    expect(WebsiteMedia.last.mime_type).to eq('text/html; charset=utf-8')
  end

  it 'leaves an ordinary image where it always went' do
    file = Rack::Test::UploadedFile.new(StringIO.new('png'), 'image/png', original_filename: 'kitchen.png')
    sent = upload(file)

    expect(response).to have_http_status(:created)
    expect(sent[:folder]).to eq("websites/#{website.id}/media")
    expect(sent[:content_type]).to eq('image/png')
  end
end

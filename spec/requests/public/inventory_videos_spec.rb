# frozen_string_literal: true

require 'rails_helper'

# Every video on a home reaches its website page, an uploaded file included
# (Tom, 2026-12-09: a video uploaded on a home did not show on the website).
RSpec.describe 'Public inventory: videos', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end

  def home(attrs)
    Vehicle.create!({ company: company, year: 2025, make: 'Clayton', model: 'M', status: 'available',
                      vin: "VIN#{SecureRandom.hex(6).upcase}", is_deleted: false }.merge(attrs))
  end

  def detail(v)
    get "/public/inventory/#{v.id}", params: { token: company.public_inventory_token, company_id: company.id }
    JSON.parse(response.body)['vehicle']
  end

  it 'sends the uploaded video and the video list, main video first, once each' do
    v = home(video_url: 'https://b.s3.us-west-2.amazonaws.com/uploads/27/vehicles/a.mp4',
             videos: ['https://youtu.be/x', 'https://b.s3.us-west-2.amazonaws.com/uploads/27/vehicles/a.mp4'])
    body = detail(v)
    expect(body['video_url']).to eq('https://b.s3.us-west-2.amazonaws.com/uploads/27/vehicles/a.mp4')
    expect(body['videos']).to eq(['https://b.s3.us-west-2.amazonaws.com/uploads/27/vehicles/a.mp4', 'https://youtu.be/x'])
  end

  it 'sends an empty list for a home with no video' do
    expect(detail(home({}))['videos']).to eq([])
  end
end

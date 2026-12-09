# frozen_string_literal: true

require 'rails_helper'

# Coastal Breeze home 2855, 2026-12-09: an edit tab opened before the photo
# fix saved the 24 factory photos as /uploads/2025/04/... and they vanished,
# twice; and removing the video then saving kept the video.
RSpec.describe 'Saving a home: photos and video', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:wp) { 'https://liveoakmanufacturedhomes.com/wp-content/uploads/2025/04' }
  let(:s3) { 'https://bucket.s3.us-west-2.amazonaws.com/uploads/27/vehicles' }
  let(:home) do
    Vehicle.create!(company: company, year: 2026, make: 'Live Oak', model: 'Georgia Giant', status: 'available',
                    vin: "VIN#{SecureRandom.hex(6).upcase}", is_deleted: false,
                    photo_url: "#{wp}/DSC05114_1000.jpg",
                    images: ["#{wp}/DSC05114_1000.jpg", "#{wp}/DSC05089_1000.jpg", "#{s3}/mine.jpg"],
                    video_url: "#{s3}/tour.mp4")
  end

  def save(attrs) = patch("/api/v1/vehicles/#{home.id}", params: { vehicle: attrs }.to_json, headers: headers)

  it 'keeps the full photo URLs when an old tab sends them cut at /uploads/' do
    save(images: ['/uploads/2025/04/DSC05089_1000.jpg', '/uploads/2025/04/DSC05114_1000.jpg', '/uploads/27/vehicles/mine.jpg'])

    expect(response).to have_http_status(:ok)
    expect(home.reload.images).to eq(["#{wp}/DSC05089_1000.jpg", "#{wp}/DSC05114_1000.jpg", "#{s3}/mine.jpg"])
  end

  it 'still removes a photo and adds a new one' do
    save(images: ['/uploads/2025/04/DSC05114_1000.jpg', 'https://other.example/new.jpg'])

    expect(home.reload.images).to eq(["#{wp}/DSC05114_1000.jpg", 'https://other.example/new.jpg'])
  end

  it 'leaves an upload of our own that has no full URL on record as sent' do
    save(images: ['/uploads/27/vehicles/local.jpg'])

    expect(home.reload.images).to eq(['/uploads/27/vehicles/local.jpg'])
  end

  it 'removes the video when the form sends it empty' do
    save(videoUrl: '')

    expect(response).to have_http_status(:ok)
    expect(home.reload.video_url).to be_nil
  end

  it 'leaves the video alone when a save does not mention it' do
    save(sale_price: 150_000)

    expect(home.reload.video_url).to eq("#{s3}/tour.mp4")
  end
end

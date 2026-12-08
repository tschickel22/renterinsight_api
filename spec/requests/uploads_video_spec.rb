# frozen_string_literal: true

require 'rails_helper'

# A home's video uploaded from its Media tab instead of pasted as a link
# (Tom, 2026-12-08). Videos get the website media library's 200MB limit and are
# stored on S3 only: there is no disk on staging or production to fall back to.
RSpec.describe 'POST /api/uploads with a video', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:admin) do
    User.create!(email: "ca-#{SecureRandom.hex(3)}@example.com", first_name: 'C', last_name: 'A', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}" } }
  let(:s3) { instance_double(S3UploadService) }

  def video_file(name = 'walkthrough.mov', type = 'video/quicktime')
    Rack::Test::UploadedFile.new(StringIO.new('not really a video'), type, original_filename: name)
  end

  before do
    stub_const('ENV', ENV.to_h.merge('AWS_ACCESS_KEY_ID' => 'k', 'AWS_SECRET_ACCESS_KEY' => 's', 'AWS_S3_BUCKET' => 'b'))
    allow(S3UploadService).to receive(:new).and_return(s3)
  end

  it 'stores the video on S3 and answers with its link' do
    allow(s3).to receive(:upload).and_return(url: 'https://b.s3.us-west-2.amazonaws.com/uploads/1/vehicles/x.mov', key: 'k')

    post '/api/uploads', params: { file: video_file, category: 'vehicles' }, headers: headers

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)['url']).to eq('https://b.s3.us-west-2.amazonaws.com/uploads/1/vehicles/x.mov')
    expect(s3).to have_received(:upload).with(anything, folder: "uploads/#{company.id}/vehicles")
  end

  it 'takes a video over the 10MB photo limit' do
    allow(s3).to receive(:upload).and_return(url: 'https://b/x.mp4', key: 'k')
    allow_any_instance_of(ActionDispatch::Http::UploadedFile).to receive(:size).and_return(150.megabytes)

    post '/api/uploads', params: { file: video_file('tour.mp4', 'video/mp4') }, headers: headers

    expect(response).to have_http_status(:ok)
  end

  it 'refuses a video over 200MB before sending anything to S3' do
    allow(s3).to receive(:upload)
    allow_any_instance_of(ActionDispatch::Http::UploadedFile).to receive(:size).and_return(250.megabytes)

    post '/api/uploads', params: { file: video_file('tour.mp4', 'video/mp4') }, headers: headers

    expect(response).to have_http_status(413)
    expect(JSON.parse(response.body)['error']).to include('Videos can be up to 200 MB')
    expect(s3).not_to have_received(:upload)
  end

  it 'says the upload failed rather than keeping a video on a disk that a deploy wipes' do
    allow(s3).to receive(:upload).and_raise(StandardError, 'S3 down')

    post '/api/uploads', params: { file: video_file }, headers: headers

    expect(response).to have_http_status(:internal_server_error)
    expect(JSON.parse(response.body)['error']).to include('S3 down')
  end

  it 'still holds a photo to 10MB' do
    allow_any_instance_of(ActionDispatch::Http::UploadedFile).to receive(:size).and_return(12.megabytes)
    photo = Rack::Test::UploadedFile.new(StringIO.new('img'), 'image/jpeg', original_filename: 'a.jpg')

    post '/api/uploads', params: { file: photo }, headers: headers

    expect(response).to have_http_status(:internal_server_error)
    expect(JSON.parse(response.body)['error']).to include('10MB')
  end
end

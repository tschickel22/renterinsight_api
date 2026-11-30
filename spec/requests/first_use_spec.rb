# frozen_string_literal: true

require 'rails_helper'

# First time on a screen, help offers its tour or video (backlog E120 phase 2).
RSpec.describe 'First-use offers', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:rep) do
    User.create!(email: "rep-#{SecureRandom.hex(3)}@example.com", first_name: 'R', last_name: 'P', password: 'Pass1234!',
                 company_id: company.id, role: 'sales_rep', last_sign_in_at: 1.hour.ago)
  end
  let(:admin) do
    User.create!(email: "ca-#{SecureRandom.hex(3)}@example.com", first_name: 'C', last_name: 'A', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let(:platform) do
    User.create!(email: "pa-#{SecureRandom.hex(3)}@example.com", first_name: 'P', last_name: 'A', password: 'Pass1234!',
                 company_id: company.id, role: 'platform_admin')
  end
  let!(:video) do
    TrainingVideo.create!(title: 'Inside a deal', slug: "deal-#{SecureRandom.hex(3)}", share_token: SecureRandom.hex(8),
                          video_url: 'https://example.com/v.mp4', is_published: true, duration_seconds: 120,
                          covers: { 'routes' => ['/deals', '/deals/:id'] })
  end

  before { allow(TrainingVideo).to receive(:enabled?).and_return(true) }

  def h(user, extra = {}) = { 'Authorization' => "Bearer #{JsonWebToken.encode({ user_id: user.id, company_id: user.company_id }.merge(extra))}" }
  def offer(user = rep, path: '/deals/12', feature: 'page:/deals/:id', extra: {})
    get '/api/v1/first_use', params: { path: path, feature: feature }, headers: h(user, extra)
    JSON.parse(response.body)['offer']
  end
  def answer(act, user = rep) = post('/api/v1/first_use/record', params: { screen: '/deals/12|', feature: 'page:/deals/:id', act: act }, headers: h(user))
  def sign_in_again(user = rep) = user.update_columns(last_sign_in_at: Time.current + 1.second)

  it "offers the screen's video the first time, and not once the screen was used before" do
    got = offer
    expect(got['video']).to include('id' => video.id, 'title' => 'Inside a deal')
    expect(got['tour']).to be_nil
    GuideFeatureUsage.create!(user_id: rep.id, company_id: company.id, feature_key: 'page:/deals/:id',
                              first_used_at: 2.days.ago, last_used_at: 1.minute.ago, use_count: 4)
    expect(offer).to be_nil
  end

  it 'offers the video made for the screen over one that only also shows it' do
    TrainingVideo.create!(title: 'Quick Log settings', slug: "ql-#{SecureRandom.hex(3)}", share_token: SecureRandom.hex(8),
                          video_url: 'https://example.com/q.mp4', is_published: true, module_key: 'company_settings', position: 0,
                          covers: { 'routes' => ['/settings', '/deals/:id'] })
    TrainingVideo.create!(title: 'Followers and owners', slug: "fo-#{SecureRandom.hex(3)}", share_token: SecureRandom.hex(8),
                          video_url: 'https://example.com/f.mp4', is_published: true, module_key: 'crm_sales', position: 0,
                          covers: { 'routes' => ['/crm', '/accounts', '/contacts', '/deals/:id'] })
    expect(offer['video']['title']).to eq('Inside a deal')
  end

  it 'still counts as new when the tracker recorded this very visit a moment ago' do
    GuideFeatureUsage.create!(user_id: rep.id, company_id: company.id, feature_key: 'page:/deals/:id',
                              first_used_at: 10.seconds.ago, last_used_at: 10.seconds.ago, use_count: 1)
    expect(offer).to be_present
  end

  it 'offers nothing where there is no tour or video to offer' do
    expect(offer(path: '/calendar', feature: 'page:/calendar')).to be_nil
  end

  it 'offers it once per sign-in; Later brings it back next time; any other choice ends it' do
    answer('shown')
    expect(offer).to be_nil
    answer('later')
    expect(offer).to be_nil
    sign_in_again
    expect(offer).to be_present
    answer('video')
    sign_in_again
    expect(offer).to be_nil
  end

  it "doesn't come back after it was shown and passed by without an answer" do
    answer('shown')
    sign_in_again
    expect(offer).to be_nil
  end

  it 'Not again here ends it' do
    answer('never')
    sign_in_again
    expect(offer).to be_nil
  end

  it 'leaves out a video already watched' do
    TrainingVideoView.create!(user_id: rep.id, training_video_id: video.id, company_id: company.id, completed_at: 1.day.ago)
    expect(offer).to be_nil
  end

  it 'follows the dealer switch and the switch for everyone' do
    put '/api/v1/first_use/settings', params: { enabled: false }, headers: h(rep)
    expect(response).to have_http_status(:forbidden)
    put '/api/v1/first_use/settings', params: { enabled: false }, headers: h(admin)
    expect(offer).to be_nil
    put '/api/v1/first_use/settings', params: { enabled: true }, headers: h(admin)
    expect(offer).to be_present
    put '/api/admin/first_use', params: { paused: true }, headers: h(platform)
    expect(offer).to be_nil
  end

  it 'shows a platform admin viewing as someone what they would see, recording nothing' do
    got = offer(extra: { impersonated_by: platform.id })
    expect(got).to include('preview' => true)
    post '/api/v1/first_use/record', params: { screen: '/deals/12|', act: 'never' }, headers: h(rep, impersonated_by: platform.id)
    expect(FirstUseOffer.count).to eq(0)
  end

  it 'reports per screen what people chose, for platform admins only' do
    answer('shown'); answer('video')
    get '/api/admin/first_use', headers: h(rep)
    expect(response).not_to have_http_status(:ok)
    get '/api/admin/first_use', headers: h(platform)
    row = JSON.parse(response.body)['screens'].first
    expect(row).to include('screen' => '/deals/12|', 'shown' => 1, 'video' => 1, 'never' => 0)
  end

  it 'offers nothing to a platform admin working in a dealer account, only when viewing as someone' do
    expect(offer(platform)).to be_nil
  end

  it 'refuses an answer it does not know' do
    answer('maybe')
    expect(response).to have_http_status(:unprocessable_entity)
  end
end

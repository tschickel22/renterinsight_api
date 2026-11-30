# frozen_string_literal: true

require 'rails_helper'

# The what's new pop-up after sign-in (backlog E120).
RSpec.describe 'Announcements', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:rep) do
    User.create!(email: "rep-#{SecureRandom.hex(3)}@example.com", first_name: 'R', last_name: 'P', password: 'Pass1234!',
                 company_id: company.id, role: 'sales_rep', last_sign_in_at: 1.hour.ago)
  end
  let(:admin) do
    User.create!(email: "pa-#{SecureRandom.hex(3)}@example.com", first_name: 'P', last_name: 'A', password: 'Pass1234!',
                 company_id: company.id, role: 'platform_admin')
  end
  let(:video) do
    TrainingVideo.create!(title: 'Ask DealerTide', slug: "ask-#{SecureRandom.hex(3)}", share_token: SecureRandom.hex(8),
                          video_url: 'https://example.com/v.mp4', is_published: true, duration_seconds: 80)
  end
  let!(:ann) { Announcement.create!(title: 'AI help is here', body: 'Ask in your own words.', training_video_uid: video.uid, is_published: true) }

  def h(user, extra = {}) = { 'Authorization' => "Bearer #{JsonWebToken.encode({ user_id: user.id, company_id: user.company_id }.merge(extra))}" }
  def next_for(user, extra = {})
    get '/api/v1/announcements/next', headers: h(user, extra)
    JSON.parse(response.body)['announcement']
  end
  def act(user, what) = post("/api/v1/announcements/#{ann.id}/record", params: { act: what }, headers: h(user))
  def sign_in_again(user) = user.update_columns(last_sign_in_at: Time.current + 1.second)

  it 'shows a published announcement with its video, once per sign-in' do
    got = next_for(rep)
    expect(got).to include('title' => 'AI help is here')
    expect(got['video']).to include('video_url' => 'https://example.com/v.mp4')
    act(rep, 'shown')
    expect(next_for(rep)).to be_nil
    sign_in_again(rep)
    expect(next_for(rep)).to be_present
  end

  it 'Later brings it back at the next sign-in, not before' do
    act(rep, 'shown'); act(rep, 'later')
    expect(next_for(rep)).to be_nil
    sign_in_again(rep)
    expect(next_for(rep)).to include('id' => ann.id)
  end

  it 'Dismiss ends it for that person only' do
    act(rep, 'dismissed')
    sign_in_again(rep)
    expect(next_for(rep)).to be_nil
    other = User.create!(email: "o-#{SecureRandom.hex(3)}@example.com", first_name: 'O', last_name: 'T', password: 'Pass1234!',
                         company_id: company.id, role: 'sales_rep')
    expect(next_for(other)).to be_present
  end

  it "lists live ones for Help's What's new, dismissed or not, marking the unopened as new" do
    act(rep, 'dismissed')
    Announcement.create!(title: 'Draft', is_published: false)
    Announcement.create!(title: 'Staff only', is_published: true, audience: { 'roles' => ['platform_admin'] })
    get '/api/v1/announcements', headers: h(rep)
    list = JSON.parse(response.body)['announcements']
    expect(list.map { |a| a['title'] }).to eq(['AI help is here'])
    expect(list.first['new']).to be(true)
    act(rep, 'opened')
    get '/api/v1/announcements', headers: h(rep)
    expect(JSON.parse(response.body)['announcements'].first['new']).to be(false)
  end

  it 'leaves out drafts, ones not started or already ended' do
    ann.update!(is_published: false)
    expect(next_for(rep)).to be_nil
    ann.update!(is_published: true, starts_at: 1.day.from_now)
    expect(next_for(rep)).to be_nil
    ann.update!(starts_at: 2.days.ago, ends_at: 1.day.ago)
    expect(next_for(rep)).to be_nil
  end

  it 'follows the audience: roles, admins only' do
    ann.update!(audience: { 'roles' => ['company_admin'] })
    expect(next_for(rep)).to be_nil
    ann.update!(audience: { 'admins_only' => true })
    expect(next_for(rep)).to be_nil
    ann.update!(audience: {})
    expect(next_for(rep)).to be_present
  end

  it 'leaves the video off when it is not published' do
    video.update!(is_published: false)
    expect(next_for(rep)['video']).to be_nil
  end

  it 'shows a platform admin viewing as someone what they would see, and records nothing' do
    got = next_for(rep, impersonated_by: admin.id)
    expect(got).to include('id' => ann.id, 'preview' => true)
    post "/api/v1/announcements/#{ann.id}/record", params: { act: 'dismissed' }, headers: h(rep, impersonated_by: admin.id)
    post "/api/v1/announcements/#{ann.id}/progress", params: { position: 80, seconds: 60 }, headers: h(rep, impersonated_by: admin.id)
    expect(AnnouncementReceipt.count).to eq(0)
    expect(TrainingVideoView.count).to eq(0)
    # The person's own pop-up still waits for them.
    expect(next_for(rep)).to include('id' => ann.id)
    expect(next_for(rep)).not_to have_key('preview')
  end

  it 'shows nothing when viewing as someone who dismissed it' do
    act(rep, 'dismissed')
    expect(next_for(rep, impersonated_by: admin.id)).to be_nil
  end

  it 'counts watching in the pop-up as watching the video, even with the Learning Center switched off' do
    allow(TrainingVideo).to receive(:enabled?).and_return(false)
    post "/api/v1/announcements/#{ann.id}/progress", params: { position: 75, seconds: 60, started: true }, headers: h(rep)
    expect(response).to have_http_status(:ok)
    expect(TrainingVideoView.find_by(user_id: rep.id, training_video_id: video.id).furthest_seconds).to eq(75)
  end

  describe 'Knowledge admin' do
    it 'lists, creates and counts, platform admins only' do
      get '/api/admin/announcements', headers: h(rep)
      expect(response).not_to have_http_status(:ok)

      act(rep, 'shown'); act(rep, 'opened'); act(rep, 'later')
      get '/api/admin/announcements', headers: h(admin)
      row = JSON.parse(response.body)['announcements'].find { |a| a['id'] == ann.id }
      expect(row['stats']).to include('shown' => 1, 'opened' => 1, 'later' => 1, 'dismissed' => 0)

      post '/api/admin/announcements', params: { announcement: { title: 'Next one', audience: { roles: ['', 'company_admin'], admins_only: 'false' } } }, headers: h(admin)
      expect(response).to have_http_status(:created)
      expect(Announcement.find_by(title: 'Next one').audience).to eq('roles' => ['company_admin'])

      get "/api/admin/announcements/#{ann.id}/stats", headers: h(admin)
      expect(JSON.parse(response.body)['by_role'].first).to include('name' => 'sales_rep', 'shown' => 1)
    end

    it 'refuses a link that is not https or a page in the app' do
      post '/api/admin/announcements', params: { announcement: { title: 'X', link_url: 'javascript:alert(1)' } }, headers: h(admin)
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe Guide::AnnouncementSync do
    it 'copies published ones by uid, skips new drafts, and unpublishes what staging deleted' do
      remote = [ann.slice(:uid, :updated_at, *Guide::AnnouncementSync::FIELDS).merge('uid' => SecureRandom.uuid, 'title' => 'From staging').as_json,
                { 'uid' => SecureRandom.uuid, 'title' => 'Draft', 'is_published' => false, 'updated_at' => Time.current.iso8601 }]
      expect(described_class.new.apply(remote)).to eq(1)
      copy = Announcement.find_by(uid: remote.first['uid'])
      expect(copy).to have_attributes(title: 'From staging', is_published: true)
      expect(Announcement.exists?(uid: remote.last['uid'])).to be(false)
      described_class.new.apply([])
      expect(copy.reload.is_published).to be(false)
      expect(ann.reload.is_published).to be(true) # made here, not copied: left alone
    end
  end
end

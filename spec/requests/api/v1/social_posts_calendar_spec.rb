# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Api::V1::SocialPosts calendar range', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin', status: 'active')
  end
  let(:token)   { JsonWebToken.encode(user_id: user.id, company_id: company.id) }
  let(:headers) { { 'Authorization' => "Bearer #{token}" } }

  let(:december) { Time.utc(2026, 12, 10, 15) }

  let!(:scheduled_for_january) do
    company.social_posts.create!(platform: 'facebook', status: 'scheduled', caption: 'Jan',
                                 scheduled_at: Time.utc(2027, 1, 5, 16), created_at: december)
  end
  let!(:published_in_january) do
    company.social_posts.create!(platform: 'facebook', status: 'published', caption: 'Pub',
                                 scheduled_at: Time.utc(2026, 12, 30, 16),
                                 published_at: Time.utc(2027, 1, 10, 16), created_at: december)
  end
  let!(:december_draft) do
    company.social_posts.create!(platform: 'facebook', status: 'draft', caption: 'Draft',
                                 scheduled_at: Time.utc(2027, 1, 20, 16), created_at: december)
  end

  def ids_for(from, to, extra = {})
    get '/api/v1/social-posts', params: { from: from, to: to, per_page: 200 }.merge(extra), headers: headers
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)['social_posts'].map { |p| p['id'] }
  end

  it "puts a post on January's page when it goes out in January, even though it was written in December" do
    ids = ids_for('2026-12-25T00:00:00Z', '2027-02-07T23:59:59Z', date_basis: 'calendar')

    expect(ids).to contain_exactly(scheduled_for_january.id, published_in_january.id)
  end

  it "keeps a draft on the day it was written, and leaves December's page without the January posts" do
    ids = ids_for('2026-11-24T00:00:00Z', '2027-01-04T23:59:59Z', date_basis: 'calendar')

    expect(ids).to contain_exactly(december_draft.id)
  end

  it 'still filters by the date written when the calendar mode is not asked for' do
    ids = ids_for('2026-12-01T00:00:00Z', '2026-12-31T23:59:59Z')

    expect(ids).to contain_exactly(scheduled_for_january.id, published_in_january.id, december_draft.id)
  end
end

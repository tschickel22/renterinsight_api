# frozen_string_literal: true

require 'rails_helper'

# Edit User: an admin sets how a person's lists open after signing in (My
# records or All records). Small dealers give admin rights to reps who sell,
# so it is set per person, not decided by role.
RSpec.describe 'Edit User: Lists open on', type: :request do
  let(:company) { create(:company) }
  let!(:admin) { make_user('company_admin') }
  let!(:target) { make_user('company_staff') }

  def make_user(role)
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'U', last_name: 'Ser', password: 'Pass1234!',
                 company_id: company.id, role: role, status: 'active')
  end

  def auth(user) = { 'Authorization' => "Bearer #{JsonWebToken.generate_access_token(user)}" }

  def save(value)
    put "/api/companies/#{company.id}/users/#{target.id}", params: { user: { first_name: 'U' }, lists_open_on: value }, headers: auth(admin), as: :json
  end

  it 'saves it for that person and company and shows it back' do
    save('all')
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig('user', 'listsOpenOn')).to eq('all')
    expect(target.reload.lists_open_on(company.id)).to eq('all')
    # The same place the person's own My Settings and their lists read.
    expect(target.list_filter_preferences.dig(company.id.to_s, 'general')).to eq('lists_open_on' => 'all')
  end

  it 'clears it back to each list as left' do
    save('mine')
    save('')
    expect(target.reload.lists_open_on(company.id)).to be_nil
  end

  it 'refuses a value it does not know and leaves the setting alone' do
    save('mine')
    save('everything')
    expect(response).to have_http_status(:unprocessable_entity)
    expect(target.reload.lists_open_on(company.id)).to eq('mine')
  end

  it 'leaves it alone when Edit User does not send it' do
    save('all')
    put "/api/companies/#{company.id}/users/#{target.id}", params: { user: { first_name: 'Ann' } }, headers: auth(admin), as: :json
    expect(target.reload.lists_open_on(company.id)).to eq('all')
  end
end

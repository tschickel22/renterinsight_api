# frozen_string_literal: true

require 'rails_helper'

# Saving a contact with a tags list must use this company's tags (or a shared
# global one), never another dealer's tag that happens to share the name.
RSpec.describe 'Api::V1::Contacts update tags', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:token) { JsonWebToken.encode(user_id: user.id, company_id: company.id) }
  let(:auth_headers) { { 'Authorization' => "Bearer #{token}", 'Content-Type' => 'application/json' } }
  let(:contact) do
    Contact.create!(company_id: company.id, first_name: 'A', last_name: 'B', email: "c-#{SecureRandom.hex(4)}@x.com")
  end

  it "creates the tag on this company instead of reusing another company's" do
    other_company = Company.create!(name: "Other-#{SecureRandom.hex(4)}")
    foreign_tag = Tag.create!(name: 'VIP', company_id: other_company.id, color: '#111')

    put "/api/v1/contacts/#{contact.id}", params: { contact: { tags: ['VIP'] } }.to_json, headers: auth_headers

    expect(response).to have_http_status(:ok)
    assignment = TagAssignment.find_by(entity_type: 'Contact', entity_id: contact.id)
    expect(assignment.tag_id).not_to eq(foreign_tag.id)
    expect(assignment.tag.company_id).to eq(company.id)
    expect(assignment.company_id).to eq(company.id)
  end

  it "reuses this company's existing tag" do
    own = company.tags.create!(name: 'VIP', color: '#111')

    put "/api/v1/contacts/#{contact.id}", params: { contact: { tags: ['VIP'] } }.to_json, headers: auth_headers

    expect(response).to have_http_status(:ok)
    expect(TagAssignment.where(entity_type: 'Contact', entity_id: contact.id).pluck(:tag_id)).to eq([own.id])
  end
end

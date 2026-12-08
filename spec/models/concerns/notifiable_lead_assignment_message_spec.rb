# frozen_string_literal: true

require 'rails_helper'

# A lead that came in with no one signed in (a website form, a rotation) told
# its new owner "Someone assigned lead 'X' to you".
RSpec.describe NotifiableLead, 'assignment message', type: :model do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }

  def make_user(first)
    User.create!(email: "#{first.downcase}-#{SecureRandom.hex(4)}@example.com", first_name: first, last_name: 'Rep',
                 password: 'Pass1234!', company_id: company.id, role: 'sales_rep')
  end

  let!(:owner) { make_user('Riley') }

  after { Current.user = nil }

  def assignment_for(lead)
    Notification.where(recipient: owner, notifiable: lead, notification_type: 'lead_assigned').last
  end

  it 'says the lead was assigned when no one is signed in' do
    Current.user = nil
    lead = Lead.create!(company_id: company.id, first_name: 'Dana', last_name: 'Price',
                        email: "d-#{SecureRandom.hex(3)}@example.com", owner_id: owner.id)

    expect(assignment_for(lead).message).to eq("Lead 'Dana Price' was assigned to you")
  end

  it 'names the person who assigned it when someone is signed in' do
    manager = make_user('Morgan')
    Current.user = manager
    lead = Lead.create!(company_id: company.id, first_name: 'Dana', last_name: 'Price',
                        email: "d-#{SecureRandom.hex(3)}@example.com", owner_id: owner.id)

    expect(assignment_for(lead).message).to eq("#{manager.name} assigned lead 'Dana Price' to you")
  end
end

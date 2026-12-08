# frozen_string_literal: true

require 'rails_helper'

# Every intake-form lead used to give the rep two identical bell items and two
# pop-ups: LeadActivity's after_create :schedule_reminders already sends a
# reminder whose time is now, and IntakeSubmission then sent it a second time.
RSpec.describe IntakeSubmission, 'one reminder per intake lead', type: :model do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let!(:rep) do
    User.create!(email: "rep-#{SecureRandom.hex(4)}@example.com", first_name: 'Rep', last_name: 'One',
                 password: 'Pass1234!', company_id: company.id, role: 'sales_rep')
  end
  let(:form) do
    IntakeForm.create!(
      company_id: company.id,
      name: 'Contact Us',
      schema: [{ 'name' => 'first_name', 'type' => 'text', 'leadField' => 'first_name' }],
      is_active: true,
      auto_create_lead: true,
      auto_create_activity: true,
      notified_user_id: rep.id
    )
  end

  before do
    allow(CommunicationService).to receive(:send_email).and_return(nil)
    allow(ActivityReminderService).to receive(:send_reminder).and_call_original
  end

  it 'sends the reminder once and leaves one bell notice for the rep' do
    submission = IntakeSubmission.create!(
      intake_form_id: form.id,
      data: { 'first_name' => 'Frederick', 'email' => "f-#{SecureRandom.hex(3)}@example.com" }
    )
    activity = LeadActivity.find_by!(lead_id: submission.lead_id, activity_type: 'reminder')

    expect(ActivityReminderService).to have_received(:send_reminder).once
    expect(activity.reload.reminder_sent).to be(true)
    expect(Notification.where(recipient: rep, notification_type: 'activity_reminder', title: activity.subject).count).to eq(1)
  end
end

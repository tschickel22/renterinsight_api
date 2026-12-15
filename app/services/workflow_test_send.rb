# frozen_string_literal: true

# Sends one email or text step of a workflow to the person asking, filled in
# from the newest record the rule matches, so they can read it as a customer
# would. It starts no run, copies nobody, and is filed on the rule rather than
# on the sample record, so the test never shows in that customer's history.
class WorkflowTestSend
  CHANNELS = { 'send_email' => 'email', 'send_sms' => 'sms' }.freeze

  def initialize(rule, company:, user:)
    @rule = rule
    @company = company
    @user = user
  end

  def call(step_id)
    step = ((@rule.steps || {})['nodes'] || []).find { |node| node['id'] == step_id.to_s }
    channel = CHANNELS[step && step['type']]
    return failure('Choose an email or text step to test.') unless channel

    to = channel == 'email' ? @user&.email : @user&.phone
    return failure("Add #{channel == 'email' ? 'an email address' : 'a mobile number'} to your own profile first.") if to.blank?

    preview = WorkflowPreviewService.new(@rule, company: @company)
    record = preview.sample_record
    return failure("There is no #{@rule.entity_type.to_s.underscore.humanize.downcase} to fill this in with yet.") unless record

    result = deliver(channel, to, step['config'] || {}, record)
    return failure(result[:error].presence || 'The test could not be sent.') unless result[:success]

    { success: true, sent_to: to, sample_label: preview.entity_label(record) }
  rescue CommunicationService::Error => e
    failure(e.message)
  rescue ActiveRecord::RecordInvalid => e
    # A company with no sender set up fails here, on a blank from address.
    failure("The test could not be sent: #{e.record.errors.full_messages.to_sentence}.")
  end

  private

  def deliver(channel, to, config, record)
    variables = WorkflowEngine.variables_for(record, parameters: @rule.parameters)
    fill = ->(text) { WorkflowEngine::VariableResolver.resolve(text.to_s, variables) }
    common = { communicable: @rule, to: to, sender_user_id: @user.id,
               metadata: { workflow_test: true, workflow_rule_id: @rule.id } }

    if channel == 'email'
      # The "Send from" mailbox (else the record owner's), as a real run would use.
      CommunicationService.send_email(**common, subject: "[Test] #{fill.call(config['subject'])}",
                                                body: fill.call(config['body']),
                                                user: WorkflowEngine.email_sender(config, record),
                                                reply_to: @user.email)
    else
      CommunicationService.send_sms(**common, body: fill.call(config['body']))
    end
  end

  def failure(message)
    { success: false, error: message }
  end
end

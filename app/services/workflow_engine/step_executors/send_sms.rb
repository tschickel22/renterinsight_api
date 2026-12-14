module WorkflowEngine
  module StepExecutors
    class SendSms < Base
      def call
        config = @step['config'] || {}
        to = resolve_variables(config['to'].to_s)
        body = resolve_variables(config['body'].to_s)

        Rails.logger.info "[SendSms] run=#{@run.id} step=#{@step['id']} to=#{to}"

        # The opt-out check inside CommunicationService looks at the record the
        # text is filed on. For a deal that is the deal, which never opts out,
        # so a buyer who texted STOP or was marked opted out on their contact
        # was still texted. Checked by number, so it holds for every record type.
        if CommunicationOptOut.check(channel: 'sms', company: @run.company, address: to).opted_out?
          Rails.logger.info "[SendSms] run=#{@run.id} skipped: recipient has opted out of texts"
          return { status: 'success', output: { to: to, skipped: 'opted_out' }, next_step_id: next_step_from_edges, wait: nil, error: {} }
        end

        begin
          # Lead Assistant (E96): when the dealer has it on for this lead, the
          # play's text opens (or continues) a conversation the assistant
          # answers, on the dealer's own number or a shared pool number.
          # Only a text TO the lead: a staff alert addressed to the owner must
          # never go into the buyer's conversation (it would reach the buyer).
          starter = Assistant::Starter.for(@run.entity)
          route = starter.automation_route(to)
          if route == :skip
            Rails.logger.info "[SendSms] run=#{@run.id} skipped: Quinn AI has this lead's conversation"
            return { status: 'success', output: { to: to, skipped: 'quinn_ai' }, next_step_id: next_step_from_edges, wait: nil, error: {} }
          end
          result = if route == :quinn
                     starter.send_first_text!(body: body, metadata: { workflow_run_id: @run.id, step_id: @step['id'] })
                   else
                     CommunicationService.send_sms(
                       communicable: @run.entity,
                       to: to,
                       body: body,
                       metadata: { workflow_run_id: @run.id, step_id: @step['id'] }
                     )
                   end
        rescue => e
          Rails.logger.error "[SendSms] CommunicationService.send_sms failed: #{e.message} — adapt if signature differs"
          return { status: 'failed', output: {}, next_step_id: nil, wait: nil, error: { message: e.message } }
        end

        # A reply finds its run through the outbound message's workflow_run_id
        # column (Communication#notify_workflow_of_inbound). send_email set it;
        # this only put the run id in metadata, so a wait_for_reply after a text
        # never heard the answer.
        communication = result.is_a?(Hash) ? result[:communication] : nil
        if communication.respond_to?(:persisted?) && communication.persisted?
          communication.update_column(:workflow_run_id, @run.id)
        end

        { status: 'success', output: { to: to }, next_step_id: next_step_from_edges, wait: nil, error: {} }
      end
    end
  end
end

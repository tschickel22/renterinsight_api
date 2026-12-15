module WorkflowEngine
  module StepExecutors
    class SendEmail < Base
      def call
        # Guard: if this is a Champion lead and it's already been accepted/declined,
        # skip this email and end the run. Returning next_step_id: nil completes the run.
        entity = @run.entity
        if entity.is_a?(Lead) && entity.champion_salesforce_id.present?
          entity.reload
          unless entity.champion_status == 'new'
            Rails.logger.info "[SendEmail] Champion lead #{entity.id} already #{entity.champion_status}, skipping reminder"
            return { status: 'success', output: { skipped: true, reason: 'champion_lead_already_actioned' }, next_step_id: nil, wait: nil, error: {} }
          end
        end

        config = @step['config'] || {}
        to = resolve_variables(config['to'].to_s)
        subject = resolve_variables(config['subject'].to_s)
        body = resolve_variables(config['body'].to_s)

        # The "Send from" user, else the record's owner, so their email
        # connection (Gmail OAuth, etc.) is used instead of falling
        # back to platform-level AWS SES credentials.
        sending_user = WorkflowEngine.email_sender(config, @run.entity)
        owner = @run.entity.try(:owner)

        # If an owner address resolved to blank (e.g. {{entity.owner_email}}
        # from a variables snapshot taken before round-robin), use the live
        # owner's email. Only for owner addresses: a customer email with no
        # address used to go to the owner instead, so the rep got the
        # customer's welcome email.
        if to.blank? && config['to'].to_s.include?('owner_email') && owner&.email.present?
          to = owner.email
          Rails.logger.info "[SendEmail] 'to' was blank, using live owner email: #{to}"
        end

        if to.blank?
          Rails.logger.info "[SendEmail] run=#{@run.id} skipped: no email address to send to"
          return { status: 'success', output: { skipped: 'no_address' }, next_step_id: next_step_from_edges, wait: nil, error: {} }
        end

        # CC was saved on the step but never sent. Blank tags and the main
        # recipient are dropped, so a blank 'to' that fell back to the owner
        # does not also copy them.
        copies = { cc: copy_list(config['cc'], except: [to]) }
        copies[:bcc] = copy_list(config['bcc'], except: [to, *copies[:cc].to_s.split(', ')])

        Rails.logger.info "[SendEmail] run=#{@run.id} step=#{@step['id']} to=#{to}"

        comm = nil
        begin
          result = CommunicationService.send_email(
            communicable: @run.entity,
            to: to,
            subject: subject,
            body: body,
            user: sending_user,
            metadata: { workflow_run_id: @run.id, step_id: @step['id'] },
            **copies.compact
          )
          comm = result if result.is_a?(Communication)
          comm ||= Communication.where(communicable: @run.entity, direction: 'outbound', channel: 'email')
                                .order(created_at: :desc).first
        rescue => e
          Rails.logger.error "[SendEmail] CommunicationService.send_email failed: #{e.message} — adapt if signature differs"
          # Fallback: create a Communication row so reply-pause still has a
          # parent, but stamp it as FAILED with the real (possibly blank)
          # addresses. Previously this wrote status: 'sent' with placeholder
          # addresses like 'unknown@example.com' / 'workflow@renterinsight.test',
          # which polluted the comm log and misled audits into thinking the
          # email actually went out.
          begin
            comm = Communication.create!(
              communicable: @run.entity,
              direction: 'outbound',
              channel: 'email',
              status: 'failed',
              subject: subject.presence || '(no subject)',
              body: body.presence || '(empty)',
              to_address: to,
              from_address: sending_user&.email,
              sent_at: nil,
              company: (@run.entity.respond_to?(:company) ? @run.entity.company : nil),
              metadata: {
                workflow_run_id: @run.id,
                step_id: @step['id'],
                error: e.message
              }
            )
          rescue => e2
            Rails.logger.error "[SendEmail] fallback Communication.create! failed: #{e2.message}"
            return { status: 'failed', output: {}, next_step_id: nil, wait: nil, error: { message: e.message } }
          end
        end

        if comm
          begin
            comm.update_columns(workflow_run_id: @run.id, workflow_step_id: @step['id'].to_s)
          rescue => e
            Rails.logger.warn "[SendEmail] failed to stamp workflow_run_id on Communication: #{e.message}"
          end
        end

        { status: 'success', output: { to: to, communication_id: comm&.id }, next_step_id: next_step_from_edges, wait: nil, error: {} }
      end

      private

      # "a@x.com, b@x.com" from a CC or BCC setting (text or a list), or nil.
      def copy_list(setting, except: [])
        seen = except.map { |address| address.to_s.strip.downcase }
        Array(setting).flat_map { |entry| resolve_variables(entry.to_s).split(',') }
                      .map(&:strip)
                      .select { |address| address.match?(URI::MailTo::EMAIL_REGEXP) }
                      .reject { |address| seen.include?(address.downcase) }
                      .uniq(&:downcase).join(', ').presence
      end
    end
  end
end

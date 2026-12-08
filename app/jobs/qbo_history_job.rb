# frozen_string_literal: true

# Checks, posts or undoes a QuickBooks switch's year of transactions (E123,
# Accounting::QboMigration::History). Reading a year from QuickBooks and
# writing a thousand entries is too long for a web request, so the screen
# starts this and watches history.running.
class QboHistoryJob < ApplicationJob
  queue_as :default

  MODES = %w[check post undo].freeze

  def perform(import_id, user_id, mode)
    import = AccountingImport.find(import_id)
    user = User.find(user_id)
    history = Accounting::QboMigration::History.new(Accounting::QboMigration::Wizard.new(import))

    case mode
    when 'check' then history.check!
    when 'post'
      history.post!(user)
      begin
        history.archive!
      rescue StandardError => e
        history.save_state('archive_error' => "The QuickBooks copy was not saved: #{e.message}")
      end
    when 'undo' then history.undo!(user)
    end
  rescue Accounting::QboMigration::Error, QuickbooksApiError, QuickbooksAuthError, ActiveRecord::RecordInvalid => e
    history&.save_state('error' => e.message)
  rescue StandardError => e
    history&.save_state('error' => "Something went wrong: #{e.message}")
    raise
  ensure
    history&.save_state('running' => nil)
  end
end

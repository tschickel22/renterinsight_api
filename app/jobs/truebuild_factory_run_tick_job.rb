# frozen_string_literal: true

# Every few minutes (config/recurring.yml): starts scheduled factory runs
# whose time has come, puts back work a deploy dropped, sends a batch run's
# waiting drawings to Google and collects the batches Google has finished. A run scheduled for tonight and
# drawn by batch needs nobody to watch it.
class TruebuildFactoryRunTickJob < ApplicationJob
  queue_as :low
  # Preparing a batch of 120 drawings with their outlines can outlast half
  # an hour; at 30 minutes the next tick started beside it and both sent
  # Decatur's drawings (Batch.submit! now claims each drawing as well).
  # Ticking every 2 minutes, a long tick would gather a line of blocked ones
  # that then ran back to back; one due while another runs is dropped, and
  # the next after it finishes does its work.
  limits_concurrency to: 1, key: 'truebuild-factory-run-tick', duration: 2.hours, on_conflict: :discard

  def perform
    TruebuildFactoryRun.due.find_each { |run| Truebuild::Trueview::FactoryRun.begin!(run) }
    # Work a deploy dropped is put back here too, not only when someone has
    # the Factory Runs page open: a run left overnight has nobody watching.
    TruebuildFactoryRun.where(status: 'running').find_each do |run|
      Truebuild::Trueview::FactoryRun.resume_lost(run)
      # Checks a Claude Code session has left too long go to the API.
      Truebuild::Trueview::SessionChecks.fallback!(run) if run.progress['checks'] == 'session'
      Truebuild::Trueview::OutlineChecks.fallback!(run) if run.progress['checks'] == 'session'
    rescue StandardError => e
      Rails.logger.warn("TruebuildFactoryRunTickJob resume run #{run.id}: #{e.message}")
    end
    # A stopped or budget-reached batch run still has its batches at Google
    # collected: those drawings are paid for. A running one sends more, and
    # so does one that reached its budget while queuing models, until it has
    # spent it: the models it queued fit the budget (FactoryRun.queue! stops
    # at the first that would not). Before this, two Champion runs left 244
    # queued drawings unsent.
    TruebuildFactoryRun.where(status: %w[running stopped budget_reached], mode: 'batch').find_each do |run|
      batch = Truebuild::Trueview::Batch
      # Drawings a run left waiting on an outline when it stopped queuing at its budget.
      Truebuild::Trueview::OutlineChecks.fallback!(run) if run.status == 'budget_reached' && run.progress['checks'] == 'session'
      # Running batch drawings are at Google, or were cut off before they
      # were sent (recover! puts those back): either way, still looked after.
      next unless sends?(run) || run.renders.where(status: 'running').where("usage->>'batch' = 'true'").exists?

      batch.after_credits!(run) if run.status == 'running'
      batch.recover!(run)
      batch.poll!(run)
      # First checks waiting on Anthropic's batch (ClaudeCheckBatch).
      Truebuild::Trueview::ClaudeCheckBatch.poll!(run)
      Truebuild::Trueview::ClaudeCheckBatch.submit!(run)
      next unless sends?(run.reload)

      batch.submit!(run)
      Truebuild::Trueview::FactoryRun.drawing_finished!(run.reload)
    rescue StandardError => e
      Rails.logger.warn("TruebuildFactoryRunTickJob run #{run.id}: #{e.message}")
    end
  end

  private

  def sends?(run)
    return true if run.status == 'running'

    run.status == 'budget_reached' && Truebuild::Trueview::Batch.waiting(run).exists? && run.spent_usd < run.budget_usd.to_f
  end
end

# frozen_string_literal: true

module Ops
  # Restarts the background worker process on purpose before it runs out of
  # memory, instead of letting Render kill the whole jobs container.
  #
  # A TrueView drawing holds full-size photos in libvips, and the worker
  # process does not hand that memory back afterwards: one process drawing in
  # a row climbed from 0.83 to 1.37 GB over three drawings. Live Oak run 21
  # (2026-12-02) restarted the production worker three times even at two
  # drawings at a time, each restart failing the jobs it held.
  #
  # After each drawing job, check! reads the container's memory. Above
  # SHARE, it sends TERM to its own worker process. Solid Queue then stops
  # taking jobs, waits up to its shutdown_timeout for the ones running, hands
  # back any still unfinished to the queue, and exits; the supervisor starts a
  # fresh worker process at once. The container and the other processes in it
  # (dispatcher, scheduler) keep running.
  module WorkerRecycle
    module_function

    SHARE = 0.70
    # A fresh worker process must get some work done before it can be
    # recycled, so a container that sits above SHARE for another reason does
    # not restart its worker after every job.
    MIN_UPTIME = 2.minutes
    # Above SHARE but below this, the restart waits while other TrueView
    # drawings are under way in this process. Since 2026-12-17 four are under
    # way at once and most of them are only waiting on Gemini or Claude; a
    # restart cuts them off and each is drawn and paid for again. One drawing
    # alone swings the worker between about 800 and 1,900 MB and the memory
    # comes back (production, 2026-12-17 22:22 to 22:38), so a high reading
    # just after a drawing is mostly transient. Above HARD it restarts anyway,
    # before Render kills the whole container.
    HARD = 0.90

    def check!
      return unless enabled?

      @first_check ||= Time.current
      return if Time.current - @first_check < MIN_UPTIME

      m = Watch.memory or return
      share = m[:used].to_f / m[:max]
      return if share < SHARE
      return if share < HARD && Truebuild::Trueview::ImageWork.under_way.positive?

      recycle!(share, m)
    rescue StandardError => e
      Rails.logger.error("[Ops::WorkerRecycle] #{e.message}")
    end

    # Only a Solid Queue worker running as its own process, under bin/jobs.
    # Where jobs run inside the web server (staging, SOLID_QUEUE_IN_PUMA),
    # signalling would reach Puma's process tree, so it stays off there.
    def enabled?
      return false if ENV['SOLID_QUEUE_IN_PUMA'].present?
      return false if ENV['WORKER_RECYCLE'] == 'off'

      ::Process.pid != 1 && $PROGRAM_NAME.to_s.include?('solid-queue-worker')
    end

    def recycle!(share, mem)
      return if @recycling

      @recycling = true
      note = "pid #{::Process.pid} at #{(share * 100).round}% (#{mem[:used] / 1.megabyte} of #{mem[:max] / 1.megabyte} MB)"
      Rails.logger.warn("[Ops::WorkerRecycle] restarting worker process: #{note}")
      OpsMark.stamp!("recycle:#{Watch.service}", note: note)
      ::Process.kill('TERM', ::Process.pid)
    end
  end
end

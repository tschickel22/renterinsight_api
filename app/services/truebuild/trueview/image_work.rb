# frozen_string_literal: true

module Truebuild
  module Trueview
    # How many drawings cut and judge images at once in this process, apart
    # from how many are under way. A drawing takes about 26 seconds (median),
    # and only 1 to 6 of them are libvips work on full-size photos; the rest
    # is waiting on Gemini and Claude (2026-12-17). The worker ran one
    # drawing at a time (TRUEVIEW_DRAW_CONCURRENCY=1) for memory, so it also
    # waited one at a time: 242 drawings for Clayton's Epic took about four
    # hours. Now a drawing job holds a slot here while it works on images
    # and gives it up while it waits on a model (waiting), so several wait
    # at once and only LIMIT ever hold full-size photos together.
    #
    # One process, threads: a counting semaphore in memory is enough. The
    # jobs worker runs one process (JOB_CONCURRENCY); a second would have
    # its own slots, as it would have its own memory.
    module ImageWork
      module_function

      # TRUEVIEW_DRAW_CONCURRENCY used to bound whole drawings for memory;
      # what it guarded is this, so it keeps meaning the same memory limit.
      LIMIT = Integer(ENV.fetch('TRUEVIEW_CUT_CONCURRENCY') do
        ENV.fetch('TRUEVIEW_DRAW_CONCURRENCY') { ENV['SOLID_QUEUE_IN_PUMA'].present? ? 1 : 2 }
      end)
      SLOTS = Concurrent::Semaphore.new(LIMIT)
      HELD = :truebuild_image_work_held
      # Drawings under way in this process, holding a slot or waiting on a
      # model. Ops::WorkerRecycle reads it so a restart does not cut off
      # drawings that are only waiting (each would be drawn and paid again).
      UNDER_WAY = Concurrent::AtomicFixnum.new(0)

      # Runs the block holding a slot. Nested holds share the outer one.
      def hold
        return yield if Thread.current[HELD]

        UNDER_WAY.increment
        begin
          SLOTS.acquire
          Thread.current[HELD] = true
          begin
            yield
          ensure
            Thread.current[HELD] = nil
            SLOTS.release
          end
        ensure
          UNDER_WAY.decrement
        end
      end

      def under_way = UNDER_WAY.value

      # Runs the block (a call to a model) without the slot, and takes it
      # back afterwards. Outside a hold it only runs the block.
      def waiting
        return yield unless Thread.current[HELD]

        Thread.current[HELD] = nil
        SLOTS.release
        begin
          yield
        ensure
          SLOTS.acquire
          Thread.current[HELD] = true
        end
      end

      def held? = Thread.current[HELD] == true
    end
  end
end

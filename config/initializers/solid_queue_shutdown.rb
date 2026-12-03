# frozen_string_literal: true

# How long a stopping worker waits for the jobs it is running before handing
# them back to the queue. Solid Queue's default is 5 seconds; cutting a
# TrueView drawing takes 15 to 35, so most were cut off and redone. Kept under
# Render's 30 second wait between SIGTERM and SIGKILL on a deploy, so a
# release still hands unfinished jobs back instead of leaving them to be found
# dead. Ops::WorkerRecycle stops the worker the same way.
Rails.application.config.after_initialize do
  SolidQueue.shutdown_timeout = 25.seconds if defined?(SolidQueue)
end

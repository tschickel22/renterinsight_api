# frozen_string_literal: true

# QuickBooks failed on its side (5xx) or did not answer in time. The message
# is what the dealer sees (sync logs, settings screens, migration wizard), so
# it explains what happened and what to do instead of a bare status code.
#
# From 2026-12-15 Intuit ends any Accounting API request that runs longer
# than 45 seconds and answers 503 or 504. Our own clients stop waiting after
# 30 seconds. Both read as "QuickBooks took too long".
class QuickbooksServerError < QuickbooksApiError
  TIMEOUT_STATUSES = [503, 504].freeze

  attr_reader :timed_out

  def initialize(msg, status_code = nil, response_body = nil, timed_out: false)
    super(msg, status_code, response_body)
    @timed_out = timed_out
  end

  # A 5xx reply from QuickBooks. `write` is true for anything that creates,
  # updates or voids, where QuickBooks may have saved the change before it
  # gave up, so retrying blindly could enter it twice.
  def self.from_status(code, write:, intuit_tid: nil, response_body: nil)
    code = code.to_i
    timed_out = TIMEOUT_STATUSES.include?(code)
    message =
      if timed_out
        "#{too_slow_text(write)} (QuickBooks error #{code})"
      else
        "QuickBooks had a problem on its side and could not finish the request " \
          "(QuickBooks error #{code}). This is usually temporary. Please try again in a few minutes. " \
          "If it keeps happening, QuickBooks may be having an outage."
      end
    message = "#{message} QuickBooks reference: #{intuit_tid}." if intuit_tid.present?
    new(message, code, response_body, timed_out: timed_out)
  end

  # Our own HTTP client stopped waiting for an answer.
  def self.read_timeout(write:)
    new(too_slow_text(write), nil, nil, timed_out: true)
  end

  # Could not open a connection at all, so nothing reached QuickBooks.
  def self.unreachable
    new("We could not reach QuickBooks, so nothing was sent. " \
        "Please check that QuickBooks is up and try again in a few minutes.", nil, nil, timed_out: true)
  end

  def self.too_slow_text(write)
    base = "QuickBooks took too long to answer and the request was stopped."
    if write
      "#{base} QuickBooks may still have saved the change, so check it in QuickBooks before " \
        "trying again to avoid entering it twice. If it keeps happening, sync fewer records at a time."
    else
      "#{base} Nothing was changed. Please try again in a few minutes. " \
        "If it keeps happening, try a shorter date range or fewer records at a time."
    end
  end
  private_class_method :too_slow_text
end

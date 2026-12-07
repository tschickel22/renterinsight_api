# frozen_string_literal: true

module Outreach
  # Someone asked to be contacted later, like "after the first of the year"
  # (Tom, 2026-12-07: a prospect said that in December, the reply said okay, and
  # three days later a follow-up went out claiming it was after the first of the
  # year). The model names the day; this keeps that day ahead of today, since a
  # date that has already passed always means its next turn around.
  module Later
    # Asked to wait longer than this, the day is held to it.
    MAX_AHEAD = 13.months
    # A few days into January, once people are back at work.
    NEW_YEAR_DAY = 5
    NEW_YEAR = /\b(after|until|till|til|past)\s+(the\s+)?(first of the year|1st of the year|new year|holidays|january)\b|\bnext year\b/i

    module_function

    # The day to reach back out, or nil when they did not ask to wait.
    def resume_on(model_day, text, today:)
      day = parse(model_day) || from_words(text, today)
      return nil unless day

      day = day.next_year while day <= today
      [day, today + MAX_AHEAD].min
    end

    # Morning that day where the lead is. The send clock still skips weekends.
    def resume_at(day, lead, company)
      Clock.lead_zone(lead, company).local(day.year, day.month, day.day, Clock::FIRST_HOUR, rand(0..45))
    end

    def parse(value)
      Date.iso8601(value.to_s.strip)
    rescue ArgumentError
      nil
    end

    # Only for the plainest case, when the model gave no day, and only late in
    # the year, so a "happy new year" in January never puts anyone off a year.
    def from_words(text, today)
      return nil unless today.month >= 10 && text.to_s.match?(NEW_YEAR)

      Date.new(today.year + 1, 1, NEW_YEAR_DAY)
    end
  end
end

# frozen_string_literal: true

module CreditApplications
  # Writes the step-by-step rules (help lines, show-when, ask-first yes/no) from
  # db/agreement_specs/credit_application_guided_rules.json onto a credit
  # application template's boxes (Tom, 2026-12-07: "if there is a no, the fill
  # form doesn't show the corresponding questions").
  #
  # The rules only change how "Fill in step by step" asks; the PDF, its boxes and
  # what is printed stay the same. Applicant keys (a_...) carry over to the
  # co-applicant's matching b_... boxes. Running it again gives the same result.
  class GuidedRules
    FILE = Rails.root.join('db/agreement_specs/credit_application_guided_rules.json')
    PREFIX = 'credit_app.'

    def self.rules = JSON.parse(File.read(FILE))

    # @return [Hash] { changed: Integer } boxes that gained or changed a hint
    def self.apply!(template)
      placements = Array(template.merge_field_placements).map { |p| p.to_h.deep_stringify_keys }
      changed = 0
      out = placements.map do |p|
        updated = with_rules(p, rules)
        changed += 1 if updated != p
        updated
      end
      template.update!(merge_field_placements: out) if changed.positive?
      { changed: changed }
    end

    def self.with_rules(placement, rules)
      p = placement.dup
      key = p['fieldKey'].to_s
      return p unless key.start_with?(PREFIX)

      short = key.delete_prefix(PREFIX)
      co = short.start_with?('b_')
      base = co ? "a_#{short.delete_prefix('b_')}" : short
      side = ->(k) { co && k.start_with?('a_') ? "b_#{k.delete_prefix('a_')}" : k }
      full = ->(k) { "#{PREFIX}#{side.call(k)}" }

      p.delete('helpText')
      p.delete('showWhen')
      p.delete('askFirst')
      p.delete('required')

      if (help = rules['help'][base])
        p['helpText'] = help
      end
      if (w = rules['showWhen'][base])
        when_ = {}
        when_['checked'] = w['checked'].map(&full) if w['checked'].present?
        when_['numberAbove0'] = full.call(w['numberAbove0']) if w['numberAbove0'].present?
        p['showWhen'] = when_
      end
      p['required'] = true if Array(rules['required']).include?(base)
      if (gate = rules['askFirst'].find { |g| g['keys'].include?(base) })
        p['askFirst'] = { 'id' => side.call(gate['id']), 'question' => gate['question'] }
      end
      p
    end
  end
end

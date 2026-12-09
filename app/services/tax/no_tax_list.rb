# frozen_string_literal: true

module Tax
  # A state's "Items not taxed" list (rules['no_tax_items'], Accounting
  # settings, Home sale tax rules) and how a deal's line is matched to it.
  #
  # The list applies when a line is ADDED, on every path: the Deal Sheet,
  # Products and a Products line the sheet takes in. The line then stores its
  # own taxed or untaxed flag, and that flag is what the sheet, the deal and
  # posting read. The list is never evaluated live at posting: a dealer who
  # changes the list re-applies it to open deals on purpose
  # (Tax::NoTaxReapply), which shows what would change first.
  #
  # Who set a line's flag is kept with it, so neither the list nor a re-apply
  # overrules a rep:
  #   Products line notes: tax_choice:rep (the rep ticked or unticked Taxable)
  #                        tax_choice:list (the list made it untaxed)
  #   Deal Sheet line metadata: 'no_tax_by' => 'rep' | 'list'
  #
  # Matching forgives how the entry was written (Easy Homesource, 2026-12-09:
  # their entry "Dirt Pad (loads)" missed the line "Dirt Pad (2 loads)"): words
  # in parentheses in the entry are ignored, so is punctuation and case, and a
  # line matches when every remaining word of the entry is in its name. A word
  # matches the start of a word in the name, so "Porch" covers "Porches" and
  # "Deck" covers "Decking". An entry with a slash ("Garage / Carport") names
  # either thing.
  module NoTaxList
    REP = 'tax_choice:rep'
    LIST = 'tax_choice:list'
    CHOICE = /,?\s*tax_choice:(rep|list)/

    module_function

    # The state's entries for a home sale.
    def entries(company, state)
      return [] if company.nil? || state.blank?

      Array(Tax::DealTax.rules_for(company, state)['no_tax_items']).map { |e| e.to_s.squish }.reject(&:empty?)
    end

    # The words of an entry's alternatives: [["dirt", "pad"]] for "Dirt Pad (loads)".
    def entry_words(entry)
      entry.to_s.downcase.gsub(/\([^)]*\)/, ' ').split('/').map { |alt| words(alt) }.reject(&:empty?)
    end

    def words(text)
      text.to_s.downcase.gsub(/[^a-z0-9]+/, ' ').split.map { |w| stem(w) }
    end

    # Plural and singular are the same word: "pavers" is "paver".
    def stem(word)
      word.length > 3 && word.end_with?('s') && !word.end_with?('ss') ? word.chomp('s') : word
    end

    def match?(entry, name)
      have = words(name)
      return false if have.empty?

      entry_words(entry).any? { |alt| alt.all? { |w| have.any? { |h| h.start_with?(w) } } }
    end

    # The entry that names this line, or nil.
    def entry_for(list, name)
      return nil if name.blank?

      list.find { |entry| match?(entry, name) }
    end

    def listed?(company, state, name)
      entry_for(entries(company, state), name).present?
    end

    # ---- Products line notes ---------------------------------------------

    def untaxed_note?(notes) = notes.to_s.include?('taxable:no')

    def choice(notes) = notes.to_s[/tax_choice:(rep|list)/, 1]

    # The notes with the line untaxed (or taxed) and who decided, by.
    def with_tax(notes, untaxed:, by:)
      kept = notes.to_s.gsub(/,?\s*taxable:no/, '').gsub(CHOICE, '').sub(/\A\s*,\s*/, '').strip
      [kept.presence, ('taxable:no' if untaxed), ("tax_choice:#{by}" if by)].compact.join(', ')
    end

    def home_note?(notes)
      notes.to_s.match?(/category:\s*home\b/i) || notes.to_s.match?(/source:\s*home\b/i)
    end

    def name_key(name) = name.to_s.downcase.squish

    # What a deal's lines say before a Products save, by name, so a save that
    # recreates every line keeps each existing line as it was and treats only
    # a name it has not seen as added.
    def snapshot(deal)
      deal.deal_products.reload.each_with_object({}) do |dp, h|
        h[name_key(dp.product_name)] ||= { untaxed: untaxed_note?(dp.notes), by: choice(dp.notes) }
      end
    end

    # The attributes of a line Products is saving, with the list applied
    # when the line is new to the deal and the rep did not choose. A line that
    # was already on the deal keeps the flag it had (the page may still hold
    # the copy from before the server marked it).
    def products_attrs(deal, attrs, prior, state: :unset)
      attrs = attrs.to_h.symbolize_keys
      notes = attrs[:notes].to_s
      return attrs if choice(notes) == 'rep' || home_note?(notes) || attrs[:product_name].blank?
      return attrs if attrs[:source_type].to_s == 'home'

      seen = prior[name_key(attrs[:product_name])]
      if seen
        return attrs unless seen[:untaxed] && !untaxed_note?(notes)

        return attrs.merge(notes: with_tax(notes, untaxed: true, by: seen[:by]), tax: 0)
      end
      return attrs if untaxed_note?(notes)

      state = Tax::DealTax.taxing_state(deal) if state == :unset
      return attrs unless deal.company&.industry.to_s == 'manufactured_housing' && listed?(deal.company, state, attrs[:product_name])

      attrs.merge(notes: with_tax(notes, untaxed: true, by: 'list'), tax: 0)
    end
  end
end

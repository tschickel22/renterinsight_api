# frozen_string_literal: true

module Agreements
  # Several templates as one agreement: one document, printed, sent and signed once.
  # The answer has the shape of a single template, so whatever starts an agreement from
  # a template can start one from several.
  #
  # What has to change when forms are put together:
  # - pages: each form's boxes move down by the pages before it
  # - signers: boxes name a signer by position, and the positions differ by form, so the
  #   same person (Buyer, Buyer 1, Signer 1) becomes one signer across all of them
  # - the rep's own boxes: the same box on two forms is filled once; two different boxes
  #   that happen to share a key are kept apart
  class CombineForms
    class NotPossible < StandardError; end

    MAX_FORMS = 12
    GENERIC = /\A(signer\s*\d*)?\z/i
    DEALER = /dealer|approved|manager|witness|representative/i
    SECOND_BUYER = /co-?\s?(buyer|applicant|borrower|purchaser)|second buyer|spouse/i
    BUYER = /buyer|purchaser|applicant|borrower|customer|client|owner|resident|tenant/i
    PAGE_BREAK = '<div style="page-break-before: always; break-before: page;"></div>'
    SAME_BOX = %w[label type formula merge_from filled_by options options_from].freeze

    Form = Struct.new(:template, :placements, :definitions, :signers, :signer_map, :renames, :offset)

    # A credit application has its own locked process, and an agreement package is drawn
    # from the Deal Sheet, so neither is a blank form to put with others.
    def self.combinable?(template)
      return false if template.sensitive? || template.packet?

      template.template_type == 'editor' ? template.content.present? : source_document(template).present?
    end

    def self.source_document(template)
      template.read_attribute(:document_url).presence || Array(template.read_attribute(:document_urls)).first
    end

    # template_ids in the order the pages should come.
    def initialize(company, template_ids)
      @company = company
      ids = Array(template_ids).map(&:to_i).reject(&:zero?).uniq
      raise NotPossible, 'Choose at least one form' if ids.empty?
      raise NotPossible, "Choose #{MAX_FORMS} forms or fewer" if ids.length > MAX_FORMS

      found = AgreementTemplate.available_for_company(company).where(id: ids, status: 'active').index_by(&:id)
      @templates = ids.filter_map { |id| found[id] }
      raise NotPossible, 'One of these forms is no longer available. Choose again.' if @templates.length != ids.length

      check!
    end

    # The form the agreement belongs to: it decides Deal Sheet locking (a purchase
    # agreement) and the state whose dealer license prints.
    def primary
      @templates.find { |t| t.form_type == AgreementTemplate::FORM_TYPE_PURCHASE_AGREEMENT } ||
        @templates.find { |t| t.state_code.present? } || @templates.first
    end

    def definitions
      forms.flat_map do |form|
        form.definitions.map { |d| renamed_definition(form, d) }
      end.uniq { |d| d['key'] }
    end

    # { the box's name on its own form => its name here } for the ones that changed.
    def renames_for(template_id)
      forms.find { |f| f.template.id == template_id }&.renames || {}
    end

    def call
      text? ? text_result : pdf_result
    end

    private

    def text? = @templates.first.template_type == 'editor'

    def check!
      if (bad = @templates.find { |t| !self.class.combinable?(t) })
        raise NotPossible, "#{bad.name} cannot be used here. Start it on its own from New Agreement."
      end
      return if @templates.map { |t| t.template_type == 'editor' }.uniq.length == 1

      raise NotPossible, 'Text templates and PDF forms cannot go in the same agreement. Make one for each.'
    end

    def pdf_result
      documents = @templates.map { |t| self.class.source_document(t) }
      document = documents.first
      if documents.length > 1
        joined = PdfJoiner.call(documents.map { |d| PrivateFiles.read(d) })
        offset = 0
        forms.each_with_index do |form, i|
          form.offset = offset
          offset += joined.page_counts[i]
        end
        document = PrivateFiles.put(joined.data, key: "agreements/#{@company.id}/documents/forms-#{SecureRandom.hex(8)}.pdf",
                                                 content_type: 'application/pdf')
      end
      base.merge(template_type: 'upload', content: nil,
                 document_url: PrivateFiles.url(document), document_urls: documents.map { |d| PrivateFiles.url(d) })
    end

    def text_result
      content = forms.map do |form|
        form.renames.reduce(form.template.content.to_s) do |html, (from, to)|
          html.gsub(/(?<![\w.])custom\.#{Regexp.escape(from)}(?![\w.])/, "custom.#{to}")
        end
      end
      base.merge(template_type: 'editor', content: content.join(PAGE_BREAK), document_url: nil, document_urls: [])
    end

    def base
      {
        id: primary.id, template_ids: @templates.map(&:id), document_names: @templates.map(&:name),
        name: @templates.map(&:name).join(' + ').truncate(250),
        is_platform_template: primary.is_platform_template, sensitive: false, state_code: primary.state_code,
        default_signers: roles.map { |r| r[:signer] } + copies,
        merge_field_placements: forms.flat_map { |form| placements_for(form) },
        custom_field_definitions: definitions
      }
    end

    # ── Reading each template ─────────────────────────────────────────

    def forms
      @forms ||= begin
        list = @templates.map do |t|
          Form.new(t, raw_placements(t), Array(t.custom_field_definitions).map(&:stringify_keys), raw_signers(t), {}, {}, 0)
        end
        map_signers(list)
        rename_clashes(list)
        list
      end
    end

    # As the PDF service reads them: the builder's boxes win over the copied ones.
    def raw_placements(template)
      (Array(template.merge_field_placements) + Array(template.field_placements)).map(&:stringify_keys)
        .uniq { |p| p['id'] || [p['fieldKey'], p['page'] || p['pageIndex'], p['x'], p['y']] }
    end

    # Boxes can name more signers than the template lists (or it lists none).
    def raw_signers(template)
      listed = Array(template.default_signers).map(&:stringify_keys).reject { |s| s['role'] == 'cc' }
      placed = raw_placements(template).filter_map { |p| p['signerIndex']&.to_i if p['isSignerField'] }.max
      listed << { 'role' => 'signer', 'label' => '' } while placed && listed.length <= placed
      listed
    end

    def copies
      @templates.flat_map { |t| Array(t.default_signers).map(&:stringify_keys).select { |s| s['role'] == 'cc' } }
                .uniq { |s| s['email'].presence&.downcase || s.values_at('label', 'name') }
    end

    # ── Signers ───────────────────────────────────────────────────────

    # Buyers are matched by their place among the buyers, everyone else by the role's
    # name. A form's only dealer spot is the same person as another form's only dealer
    # spot, whatever each calls it; with two on a form the names decide.
    def map_signers(list)
      @roles = []
      list.each do |form|
        dealers = form.signers.count { |s| dealer?(s) }
        buyers = 0
        form.signers.each_with_index do |signer, i|
          label = signer['label'].to_s.strip
          key = if dealer?(signer)
                  dealers == 1 ? [:dealer, sole_dealer_name(list, label)] : [:dealer, label.downcase]
                elsif signer['role'] == 'counter_signer' then [:other, "counter #{label.downcase}"]
                elsif label.match?(GENERIC) || label.match?(BUYER) || label.match?(SECOND_BUYER)
                  buyers += 1
                  buyers = 2 if buyers < 2 && label.match?(SECOND_BUYER)
                  [:buyer, buyers]
                else [:other, label.downcase]
                end
          role = @roles.find { |r| r[:key] == key } || { key: key, signer: signer }.tap { |r| @roles << r }
          # A real name beats "Signer 1".
          role[:signer] = signer if role[:signer]['label'].to_s.strip.match?(GENERIC) && !label.match?(GENERIC)
          form.signer_map[i] = role
        end
      end
      order = { buyer: 0, other: 1, dealer: 2 }
      @roles = @roles.each_with_index.sort_by { |r, i| [order[r[:key][0]], r[:key][0] == :buyer ? r[:key][1] : i] }.map(&:first)
      name_generic_roles
    end

    # Worked out with the forms, across all of them.
    def roles
      forms
      @roles
    end

    def dealer?(signer) = signer['label'].to_s.match?(DEALER)

    def sole_dealer_name(list, label)
      names = list.flat_map { |f| f.signers.select { |s| dealer?(s) }.map { |s| s['label'].to_s.strip.downcase } }
      crowded = list.any? { |f| f.signers.count { |s| dealer?(s) } > 1 }
      crowded ? label.downcase : names.first
    end

    # The builder shows roles only when every one has a real name.
    def name_generic_roles
      named = @roles.any? { |r| !r[:signer]['label'].to_s.strip.match?(GENERIC) }
      @roles.each_with_index do |role, i|
        signer = role[:signer]
        label = signer['label'].to_s.strip
        if label.match?(GENERIC)
          label = named && role[:key][0] == :buyer ? "Buyer #{role[:key][1]}" : "Signer #{i + 1}"
        end
        role[:signer] = signer.merge('label' => label, 'order_index' => i)
      end
    end

    # ── Boxes that share a key ────────────────────────────────────────

    def rename_clashes(list)
      taken = {}
      ordered = list.sort_by.with_index { |f, i| [f.template.id == primary.id ? 0 : 1, i] }
      ordered.each do |form|
        mine = box_signatures(form)
        clashing = mine.keys.select { |key| taken.key?(key) && taken[key] != mine[key] }
        # A total worked out from a box kept apart has to be kept apart too.
        loop do
          more = form.definitions.select do |d|
            !clashing.include?(d['key']) && taken.key?(d['key']) && clashing.any? { |k| d['formula'].to_s.match?(word(k)) }
          end
          break if more.empty?

          clashing.concat(more.map { |d| d['key'] })
        end
        clashing.each do |key|
          n = 2
          n += 1 while taken.key?("#{key}_form#{n}") || mine.key?("#{key}_form#{n}")
          form.renames[key] = "#{key}_form#{n}"
        end
        mine.each { |key, signature| taken[form.renames[key] || key] ||= signature }
      end
    end

    # What a box is, by key: two forms mean the same box only when all of this matches.
    def box_signatures(form)
      out = form.definitions.to_h { |d| [d['key'].to_s, [:defined, *d.values_at(*SAME_BOX).map { |v| v.to_s.strip.downcase }]] }
      form.placements.each do |p|
        key = p['fieldKey'].to_s
        next unless key.start_with?('custom.')

        key = key.delete_prefix('custom.')
        out[key] ||= [:placed, p['fieldLabel'].to_s.strip.downcase, p['fieldType'], p['isSignerField'] ? form.signer_map[p['signerIndex'].to_i]&.dig(:key) : nil]
      end
      out
    end

    def word(key) = /(?<![\w.])(custom\.)?#{Regexp.escape(key)}(?![\w.])/

    def rename(form, value)
      case value
      when String then form.renames.reduce(value) { |s, (from, to)| s.gsub(word(from)) { "#{Regexp.last_match(1)}#{to}" } }
      when Array then value.map { |v| rename(form, v) }
      when Hash then value.transform_values { |v| rename(form, v) }
      else value
      end
    end

    def renamed_definition(form, definition)
      out = definition.merge('key' => form.renames[definition['key']] || definition['key'])
      out['formula'] = rename(form, out['formula']) if out['formula'].present?
      out['page'] = out['page'].to_i + form.offset if out['page'].present?
      out
    end

    def placements_for(form)
      nth = forms.index(form)
      form.placements.map do |p|
        out = p.merge('page' => (p['page'] || p['pageIndex']).to_i + form.offset).except('pageIndex')
        %w[fieldKey formula prefillFrom showWhen].each { |k| out[k] = rename(form, out[k]) if out[k].present? }
        out['signerIndex'] = roles.index(form.signer_map[p['signerIndex'].to_i]) if p['isSignerField'] && p['signerIndex'] && form.signer_map[p['signerIndex'].to_i]
        next out if nth.zero?

        # Copies of one template carry the same ids, and a repeated id is drawn once.
        %w[id groupId choiceGroup].each { |k| out[k] = "f#{nth}_#{out[k]}" if out[k].present? }
        out['askFirst'] = out['askFirst'].merge('id' => "f#{nth}_#{out['askFirst']['id']}") if out['askFirst'].is_a?(Hash)
        out
      end
    end
  end
end

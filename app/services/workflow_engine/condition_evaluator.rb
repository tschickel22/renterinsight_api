module WorkflowEngine
  module ConditionEvaluator
    module_function

    # The canvas condition builder names two operators differently from the
    # ones this evaluator grew up with. Both spellings are accepted, so a check
    # built on the canvas behaves the same as one built by a starter play.
    OPERATOR_ALIASES = { 'is_empty' => 'is_blank', 'is_not_empty' => 'is_set' }.freeze
    TRUE_VALUES = %w[true t 1 yes].freeze
    # The roots a branch context carries. A field naming none of them
    # (the canvas builder saves "stage", not "entity.stage") reads from the record.
    CONTEXT_ROOTS = %w[entity entity_hash variables trigger].freeze

    # trigger: the event payload that started the rule. A field beginning with
    # "trigger." reads from it, so a rule can act on the stage a deal moved TO
    # rather than whatever stage it happens to sit in. Branch steps already pass
    # a hash context carrying 'trigger' and don't use this argument.
    def evaluate(conditions, context, trigger: nil)
      return true if conditions.blank?
      return true if conditions.is_a?(Array) && conditions.empty?
      return true if conditions.is_a?(Hash) && conditions.empty?
      evaluate_node(conditions, context, trigger)
    end

    def evaluate_node(node, context, trigger = nil)
      case node
      when Array
        node.all? { |n| evaluate_node(n, context, trigger) }
      when Hash
        type = node['type'] || node['logic']
        children = node['children'] || node['conditions']
        if type == 'and'
          Array(children).all? { |c| evaluate_node(c, context, trigger) }
        elsif type == 'or'
          Array(children).any? { |c| evaluate_node(c, context, trigger) }
        else
          evaluate_leaf(node, context, trigger)
        end
      else
        true
      end
    end

    def evaluate_leaf(leaf, context, trigger = nil)
      field_value = resolve_leaf_field(leaf['field'], context, trigger)
      value = leaf['value']
      case OPERATOR_ALIASES.fetch(leaf['operator'].to_s, leaf['operator'].to_s)
      when 'equals' then same_value?(field_value, value)
      when 'not_equals' then !same_value?(field_value, value)
      when 'contains'
        # Case-insensitive to match the SQL ILIKE semantics used by Audiences::FilterCompiler
        # (the audience preview/count). Without this, enrollment silently matches fewer records
        # than the preview promised whenever case differs (e.g. "Champion" vs "champion").
        if field_value.is_a?(String) then field_value.downcase.include?(value.to_s.downcase)
        elsif field_value.is_a?(Array) then field_value.include?(value)
        else false
        end
      when 'not_contains'
        if field_value.is_a?(String) then !field_value.downcase.include?(value.to_s.downcase)
        elsif field_value.is_a?(Array) then !field_value.include?(value)
        else true
        end
      when 'starts_with' then field_value.to_s.downcase.start_with?(value.to_s.downcase)
      when 'ends_with' then field_value.to_s.downcase.end_with?(value.to_s.downcase)
      when 'greater_than' then compare(field_value, value) { |a, b| a > b }
      when 'less_than' then compare(field_value, value) { |a, b| a < b }
      when 'greater_than_or_equal' then compare(field_value, value) { |a, b| a >= b }
      when 'less_than_or_equal' then compare(field_value, value) { |a, b| a <= b }
      when 'is_set' then !field_value.nil? && field_value != ''
      when 'is_blank' then field_value.nil? || field_value == ''
      when 'is_true' then TRUE_VALUES.include?(field_value.to_s.downcase)
      when 'is_false' then !TRUE_VALUES.include?(field_value.to_s.downcase)
      when 'in' then Array(value).include?(field_value)
      when 'not_in' then !Array(value).include?(field_value)
      when 'days_since_greater_than'
        begin
          (Date.current - Date.parse(field_value.to_s)).to_i > value.to_i
        rescue ArgumentError, TypeError
          false
        end
      when 'is_business_hours'
        t = Time.current
        (9..16).cover?(t.hour) && (1..5).cover?(t.wday)
      when 'matches_regex'
        Regexp.new(value.to_s).match?(field_value.to_s)
      when 'tags_include'
        evaluate_tags_include(field_value, value)
      when 'tags_exclude'
        !evaluate_tags_include(field_value, value)
      when 'tags_any_of'
        Array(value).any? { |v| evaluate_tags_include(field_value, v) }
      else
        false
      end
    rescue => e
      Rails.logger.error "[ConditionEvaluator] leaf error: #{e.message}"
      false
    end

    # Form values arrive as text ("50000", "12") while the record holds
    # numbers, dates and ids, so a strict == never matched them.
    def same_value?(field_value, value)
      return true if field_value == value
      return false if field_value.nil? || value.nil?
      a = comparable(field_value)
      b = comparable(value, like: a)
      a.class == b.class ? a == b : field_value.to_s == value.to_s
    end

    def compare(field_value, value)
      return false if field_value.nil? || value.nil? || value == ''
      a = comparable(field_value)
      b = comparable(value, like: a)
      return false unless a.class == b.class
      yield(a, b)
    rescue ArgumentError, TypeError
      false
    end

    # Turns a value into something that compares naturally: numbers as
    # BigDecimal, dates and times as Time. `like` says what the other side is,
    # so a text value is read the same way.
    def comparable(v, like: nil)
      case v
      when Numeric then BigDecimal(v.to_s)
      when Time, DateTime, ActiveSupport::TimeWithZone then v.to_time
      when Date then v.in_time_zone
      when true, false then v.to_s
      when String
        if like.is_a?(BigDecimal) || (like.nil? && v.match?(/\A-?\d+(\.\d+)?\z/))
          v.match?(/\A-?\d+(\.\d+)?\z/) ? BigDecimal(v) : v
        elsif like.is_a?(Time) || (like.nil? && v.match?(/\A\d{4}-\d{2}-\d{2}/))
          Time.zone.parse(v) || v
        else
          v
        end
      else v
      end
    end

    def evaluate_tags_include(field_value, value)
      return false if field_value.nil?
      tags = Array(field_value)
      tags.any? do |t|
        case t
        when String then t == value.to_s
        when Integer then t == value.to_i
        when Hash
          t['name'] == value.to_s || t['id'] == value.to_i ||
            t[:name] == value.to_s || t[:id] == value.to_i
        else
          (t.respond_to?(:name) && t.name == value.to_s) ||
            (t.respond_to?(:id) && t.id == value.to_i)
        end
      end
    end

    def resolve_leaf_field(path, context, trigger)
      if trigger && path.to_s.start_with?('trigger.')
        resolve_field(path.to_s.delete_prefix('trigger.'), trigger)
      else
        resolve_field(path, context)
      end
    end

    def resolve_field(path, context)
      return nil if path.blank?
      parts = path.to_s.split('.')
      current = context
      if context.is_a?(Hash) && context.key?('entity') && !CONTEXT_ROOTS.include?(parts.first)
        current = context['entity']
      end
      parts.each do |part|
        return nil if current.nil?
        current = step_into(current, part)
      end
      current
    end

    # One step of the path walk. Falls through to custom_field_values when the
    # segment isn't a real attribute — otherwise conditions comparing a custom
    # field (e.g. `entity.next_appointment` on Evangeline leads) always came
    # back nil and branches silently took the wrong path.
    def step_into(current, part)
      if current.is_a?(Hash)
        current[part] || current[part.to_sym]
      elsif %w[tags tag_names].include?(part.to_s) && current.respond_to?(:tags)
        # `tags` is a has_many association, so attribute_missing? routes it to the
        # custom-field fallback (returning nil) — which left the tags_include /
        # tags_exclude / tags_any_of operators unable to see a record's tags.
        # Resolve it to an array of tag names so those operators work (e.g. the
        # lead.tagged trigger with a "tags include 'hot-lead'" condition).
        current.tags.map { |t| t.respond_to?(:name) ? t.name : t }
      elsif current.respond_to?(part) && !attribute_missing?(current, part)
        current.public_send(part)
      elsif current.respond_to?(:custom_field_values)
        CustomFieldsAccess.read(current, part)
      end
    end

    # An AR model responds_to? every column, but we want the custom-field
    # fallback to fire when the segment is a JSONB key rather than a real
    # column. This picks the fallback when the AR model doesn't have the
    # attribute at all.
    #
    # Associations count as present. Their readers are neither columns nor
    # methods defined on the class itself, so `source.name` fell through to the
    # custom-field lookup, came back nil, and every rule conditioned on a lead's
    # source (the seeded Champion round robin among them) silently never ran.
    def attribute_missing?(record, name)
      return false unless record.class.respond_to?(:column_names)
      return false if record.class.respond_to?(:reflect_on_association) && record.class.reflect_on_association(name.to_sym)
      !record.class.column_names.include?(name.to_s) &&
        !record.class.instance_methods(false).include?(name.to_sym)
    end
  end
end

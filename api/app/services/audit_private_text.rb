# frozen_string_literal: true

# Text someone typed to explain a change: notes, reasons, memos. It can say
# anything about a person, so the activity log only says that it changed. This
# covers a field of its own and one inside a set of values, such as the notes
# on a payroll adjustment.
#
# An entry's own "reason", which an action asks for and stores beside its
# before and after values, is not touched.
class AuditPrivateText
  NAME = /(?:\A|_)(?:notes?|reasons?|memos?|comments?|explanations?)\z/i
  SIDES = [ %w[before_values after_values], %w[before after] ].freeze

  class << self
    def name?(name) = name.to_s.match?(NAME)

    # A value with the typed text inside it left out.
    def without(value)
      case value
      when Hash then value.reject { |key, item| typed?(key, item) }.transform_values { |item| without(item) }
      when Array then value.map { |item| without(item) }
      else value
      end
    end

    # "payroll_adjustments_notes" when the notes inside that field differ.
    def changed_inside(field, was, now)
      return [] unless [ was, now ].any? { |value| value.is_a?(Hash) || value.is_a?(Array) }

      before, after = texts(was), texts(now)
      (before.keys | after.keys).reject { |key| before[key] == after[key] }.map { |key| "#{field}_#{key}" }
    end

    # An entry's metadata with typed text taken out of its before and after
    # values, and named as changed instead: how the activity log screen and its
    # file show an entry whose action keeps the text for a record of its own.
    def clean(value)
      case value
      when Array then value.map { |item| clean(item) }
      when Hash
        cleaned = value.transform_values { |item| clean(item) }
        SIDES.reduce(cleaned) { |details, sides| clean_sides(details, sides) }
      else value
      end
    end

    private

    def typed?(key, item) = name?(key) && (item.nil? || item.is_a?(String))

    def texts(value, found = Hash.new { |hash, key| hash[key] = [] })
      case value
      when Hash then value.each { |key, item| typed?(key, item) ? (found[key.to_s] << item if item.present?) : texts(item, found) }
      when Array then value.each { |item| texts(item, found) }
      end
      found
    end

    def clean_sides(details, sides)
      before_key, after_key = sides.map { |side| details.keys.find { |key| key.to_s == side } }
      before = before_key && details[before_key]
      after = after_key && details[after_key]
      return details unless before.is_a?(Hash) || after.is_a?(Hash)

      before_values, after_values = [ before, after ].map { |side| side.is_a?(Hash) ? side.transform_keys(&:to_s) : {} }
      changed = (before_values.keys | after_values.keys).flat_map do |field|
        was, now = before_values[field], after_values[field]
        next was.to_s == now.to_s ? [] : [ field ] if typed?(field, was) && typed?(field, now)

        changed_inside(field, was, now)
      end
      details = details.merge({ before_key => before, after_key => after }.select { |_, side| side.is_a?(Hash) }.transform_values { |side| without(side) })
      changed.any? ? name_changed(details, changed) : details
    end

    def name_changed(details, fields)
      %w[changed_fields redacted_fields].reduce(details) do |named, list|
        key = named.keys.find { |name| name.to_s == list } || list
        named.merge(key => (Array(named[key]).map(&:to_s) | fields))
      end
    end
  end
end

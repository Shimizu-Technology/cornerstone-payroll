# frozen_string_literal: true

require "digest"

module Books
  # SHA-256 of a value in one written form: keys sorted, symbols and dates as
  # text, so a copy read back from the database gives the same answer.
  module Fingerprint
    module_function

    def of(value)
      Digest::SHA256.hexdigest(JSON.generate(canonical(value.as_json)))
    end

    # The payroll part of an entry, without accounts or answers. Line order
    # doesn't count.
    def payroll(journal)
      lines = journal.lines.map do |line|
        of(category: line.category, label: line.label, side: line.side, amount_cents: line.amount_cents, source_ids: line.source_ids)
      end
      of(kind: journal.kind, date: journal.date, source_id: journal.source_id, lines: lines.sort)
    end

    def canonical(value)
      case value
      when Hash then value.sort.to_h { |key, entry| [ key, canonical(entry) ] }
      when Array then value.map { |entry| canonical(entry) }
      else value
      end
    end
  end
end

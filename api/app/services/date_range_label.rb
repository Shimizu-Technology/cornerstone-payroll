# frozen_string_literal: true

# Joins two already-formatted period dates. A one-day run (the same start and
# end) prints its one date instead of "12/24/2026 - 12/24/2026".
module DateRangeLabel
  def self.join(first, last, separator = " - ")
    first.to_s == last.to_s ? last.to_s : "#{first}#{separator}#{last}"
  end
end

# frozen_string_literal: true

# One identity for check numbers. A paper check's number is a number, so
# "03000" and "3000" name the same check. Assignment, retirement and
# collision checks compare by this identity; the numbers themselves are
# stored, printed and shown exactly as entered.
module CheckNumberIdentity
  # A number's identity: digits without leading zeros ("0" stays "0");
  # anything else, trimmed, as written. nil when blank.
  def self.normalize(value)
    text = value.to_s.strip
    return nil if text.empty?

    text.match?(/\A\d+\z/) ? text.sub(/\A0+(?=\d)/, "") : text
  end

  # The identity of an all-digit number, or nil for anything else.
  def self.numeric(value)
    text = value.to_s.strip
    text.match?(/\A\d+\z/) ? normalize(text) : nil
  end

  def self.same?(left, right)
    identity = normalize(left)
    !identity.nil? && identity == normalize(right)
  end

  # The check-number columns an identity can be taken of.
  COLUMNS = %i[check_number reprint_of_check_number replaced_check_number].freeze
  # An identity, or a trimmed value, that is a number.
  ALL_DIGITS = "^[0-9]+$"
  # The characters Ruby's String#strip removes.
  WHITESPACE = " \t\n\v\f\r"

  # A check-number column's identity in SQL, matching .normalize, built from
  # Arel nodes on the scope's own table (no SQL strings):
  #   t = BTRIM(col, whitespace)
  #   CASE WHEN t ~ '^[0-9]+$' THEN COALESCE(NULLIF(LTRIM(t, '0'), ''), '0') ELSE t END
  def self.expression(scope, column)
    raise ArgumentError, "Not a check-number column: #{column.inspect}" unless COLUMNS.include?(column)

    expression_for_value(scope.arel_table[column])
  end

  def self.expression_for_value(value)
    trimmed = Arel::Nodes::NamedFunction.new("BTRIM", [ value, Arel::Nodes.build_quoted(WHITESPACE) ])
    zero = Arel::Nodes.build_quoted("0")
    stripped = Arel::Nodes::NamedFunction.new("LTRIM", [ trimmed, zero ])
    numeric = Arel::Nodes::NamedFunction.new("COALESCE",
      [ Arel::Nodes::NamedFunction.new("NULLIF", [ stripped, Arel::Nodes.build_quoted("") ]), zero ])
    Arel::Nodes::Case.new.when(Arel::Nodes::Regexp.new(trimmed, Arel::Nodes.build_quoted(ALL_DIGITS))).then(numeric).else(trimmed)
  end

  # The highest all-digit identity of column among the rows of scope, as an
  # Integer of any size (compared as SQL numeric, so no integer overflow), or
  # nil when no row's identity is all digits.
  def self.maximum_numeric(scope, column)
    identity = expression(scope, column)
    all_digits = Arel::Nodes::Regexp.new(identity, Arel::Nodes.build_quoted(ALL_DIGITS))
    scope.where(all_digits).maximum(Arel::Nodes::NamedFunction.new("CAST", [ identity.as("numeric") ]))&.to_i
  end

  # Rows of scope whose column (a column of the scope's own table) has the
  # identity of any of numbers.
  def self.matching(scope, column, numbers)
    identities = Array(numbers).filter_map { |number| normalize(number) }.uniq
    return scope.none if identities.empty?

    scope.where(expression(scope, column).in(identities))
  end

  # Distinct identities of column among the rows of scope having the identity
  # of any of numbers.
  def self.identities(scope, column, numbers)
    matching(scope, column, numbers).distinct.pluck(expression(scope, column)).to_set
  end
end

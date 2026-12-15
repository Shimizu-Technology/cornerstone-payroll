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

  # A check-number column's identity in SQL, matching .normalize, built from
  # Arel nodes on the scope's own table (no SQL strings):
  #   CASE WHEN col ~ '^[0-9]+$' THEN COALESCE(NULLIF(LTRIM(col, '0'), ''), '0') ELSE BTRIM(col) END
  def self.expression(scope, column)
    attribute = scope.arel_table[column]
    digits = Arel::Nodes.build_quoted("^[0-9]+$")
    zero = Arel::Nodes.build_quoted("0")
    stripped = Arel::Nodes::NamedFunction.new("LTRIM", [ attribute, zero ])
    numeric = Arel::Nodes::NamedFunction.new("COALESCE",
      [ Arel::Nodes::NamedFunction.new("NULLIF", [ stripped, Arel::Nodes.build_quoted("") ]), zero ])
    Arel::Nodes::Case.new.when(Arel::Nodes::Regexp.new(attribute, digits)).then(numeric)
      .else(Arel::Nodes::NamedFunction.new("BTRIM", [ attribute ]))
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

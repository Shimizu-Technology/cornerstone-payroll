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

  # SQL for a check-number column's identity, matching .normalize.
  def self.sql(column)
    "(CASE WHEN #{column} ~ '^[0-9]+$' THEN COALESCE(NULLIF(LTRIM(#{column}, '0'), ''), '0') ELSE BTRIM(#{column}) END)"
  end

  # Rows of scope whose column has the identity of any of numbers.
  def self.matching(scope, column, numbers)
    identities = Array(numbers).filter_map { |number| normalize(number) }.uniq
    return scope.none if identities.empty?

    scope.where("#{sql(column)} IN (?)", identities)
  end

  # Distinct identities of column among rows of scope.
  def self.identities(scope, column)
    scope.distinct.pluck(Arel.sql(sql(column))).to_set
  end
end

# frozen_string_literal: true

# Allows the timekeeping.phone_clock module switch key (off by default per company;
# demo-only in Phase 1). Strictly parses the live PostgreSQL constraint definition
# so concurrent module switch keys (such as payroll.filing_corrections_and_notices)
# are preserved on both upgrade and rollback, and fails before any DDL if the
# constraint is missing, unrecognized, or partially parsed. Rolling back fails while
# any phone clock history exists, because module activation history is retained.
class AddTimekeepingPhoneClockModuleSwitchKey < ActiveRecord::Migration[8.1]
  CONSTRAINT = "company_module_switches_key_check"
  PHONE_CLOCK_KEY = "timekeeping.phone_clock"
  KEY_VALUE_PATTERN = /\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+\z/
  KEY_COLUMN_EXPR = /\A(?:\(key\)|key)(?:::(?:character varying|text))?\z/
  SINGLE_LITERAL_EXPR = /\A(?:\('([^']*)'(?:::(?:character varying|text))?\)|'([^']*)'(?:::(?:character varying|text))?)(?:::(?:character varying|text))?\z/

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
    keys = (current_allowed_keys! + [ PHONE_CLOCK_KEY ]).uniq
    replace_key_check(keys, validate: false)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(PHONE_CLOCK_KEY)})")
      raise ActiveRecord::IrreversibleMigration, "Phone clock module history must be retained. Switch off Phone clock and roll back the application code."
    end

    remaining_keys = current_allowed_keys! - [ PHONE_CLOCK_KEY ]
    raise ActiveRecord::IrreversibleMigration, "Cannot remove #{PHONE_CLOCK_KEY} when no other module keys remain." if remaining_keys.empty?

    replace_key_check(remaining_keys, validate: true)
  end

  private

  def current_allowed_keys!
    definition = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(c.oid)
      FROM pg_constraint c
      JOIN pg_class t ON t.oid = c.conrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = current_schema()
        AND t.relname = 'company_module_switches'
        AND c.conname = #{connection.quote(CONSTRAINT)}
    SQL
    if definition.blank?
      raise ActiveRecord::IrreversibleMigration,
        "Missing #{CONSTRAINT} on company_module_switches; refusing to replace allowlist."
    end

    parse_allowed_keys!(definition)
  end

  def parse_allowed_keys!(definition)
    normalized = definition.to_s.strip.sub(/\s+NOT\s+VALID\z/i, "")
    unless normalized.start_with?("CHECK (") && normalized.end_with?(")")
      unrecognized_constraint!(definition)
    end

    inner = strip_outer_parens(normalized.delete_prefix("CHECK ").strip)
    unrecognized_constraint!(definition) if inner.nil?

    if (match = inner.match(/\A(.+?)\s*=\s*ANY\s*\((.+)\)\z/m))
      lhs = strip_outer_parens(match[1].strip)
      rhs = strip_outer_parens(match[2].strip)
      unrecognized_constraint!(definition) unless lhs && rhs && KEY_COLUMN_EXPR.match?(lhs)

      array_expr = strip_outer_parens(rhs.sub(/::(?:text|character varying)\[\]\z/, ""))
      unrecognized_constraint!(definition) unless array_expr&.start_with?("ARRAY[") && array_expr.end_with?("]")

      body = array_expr.delete_prefix("ARRAY[").delete_suffix("]").strip
      unrecognized_constraint!(definition) if body.empty?

      keys = body.split(",").map { |element| parse_key_literal!(element.strip, definition) }
      unrecognized_constraint!(definition) if keys.empty?
      keys.uniq
    elsif (match = inner.match(/\A(.+?)\s*=\s*(.+)\z/m))
      lhs = strip_outer_parens(match[1].strip)
      rhs = strip_outer_parens(match[2].strip)
      unrecognized_constraint!(definition) unless lhs && rhs && KEY_COLUMN_EXPR.match?(lhs)

      [ parse_key_literal!(rhs, definition) ]
    else
      unrecognized_constraint!(definition)
    end
  end

  def parse_key_literal!(element, definition)
    stripped = strip_outer_parens(element)
    unrecognized_constraint!(definition) unless stripped

    match = SINGLE_LITERAL_EXPR.match(stripped)
    value = match&.[](1) || match&.[](2)
    unrecognized_constraint!(definition) unless value.is_a?(String) && KEY_VALUE_PATTERN.match?(value)

    value
  end

  def strip_outer_parens(text)
    return nil unless balanced_parens?(text)

    current = text.strip
    while current.start_with?("(") && current.end_with?(")")
      candidate = current[1..-2].strip
      break unless balanced_parens?(candidate)

      current = candidate
    end
    current
  end

  def balanced_parens?(text)
    depth = 0
    in_quote = false
    text.each_char do |char|
      if char == "'"
        in_quote = !in_quote
        next
      end
      next if in_quote

      if char == "("
        depth += 1
      elsif char == ")"
        depth -= 1
        return false if depth.negative?
      end
    end
    !in_quote && depth.zero?
  end

  def unrecognized_constraint!(definition)
    raise ActiveRecord::IrreversibleMigration,
      "Unrecognized #{CONSTRAINT} definition on company_module_switches; refusing to replace allowlist: #{definition}"
  end

  def replace_key_check(keys, validate:)
    remove_check_constraint :company_module_switches, name: CONSTRAINT
    add_check_constraint :company_module_switches,
      "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: CONSTRAINT,
      validate: validate
  end
end

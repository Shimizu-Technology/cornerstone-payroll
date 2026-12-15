# frozen_string_literal: true

# Reads and replaces the company_module_switches_key_check allowlist by strictly
# parsing its live PostgreSQL definition, so a key migration preserves every
# other key whatever order concurrent key migrations merge in. Anything other
# than a plain `key IN (...)` / `key = ANY (ARRAY[...])` / `key = '...'` rule is
# refused before any DDL. Same parser as AddTimekeepingPhoneClockModuleSwitchKey.
module ModuleSwitchKeyConstraint
  KEY_CHECK_CONSTRAINT = "company_module_switches_key_check"
  KEY_VALUE_PATTERN = /\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+\z/
  KEY_COLUMN_EXPR = /\A(?:\(key\)|key)(?:::(?:character varying|text))?\z/
  SINGLE_LITERAL_EXPR = /\A(?:\('([^']*)'(?:::(?:character varying|text))?\)|'([^']*)'(?:::(?:character varying|text))?)(?:::(?:character varying|text))?\z/

  private

  # Row security off so the history checks and validation see every company.
  def lock_module_switches!
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
  end

  def current_allowed_keys!
    definition = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(c.oid)
      FROM pg_constraint c
      JOIN pg_class t ON t.oid = c.conrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = current_schema()
        AND t.relname = 'company_module_switches'
        AND c.conname = #{connection.quote(KEY_CHECK_CONSTRAINT)}
    SQL
    if definition.blank?
      raise ActiveRecord::IrreversibleMigration,
        "Missing #{KEY_CHECK_CONSTRAINT} on company_module_switches; refusing to replace allowlist."
    end

    parse_allowed_keys!(definition)
  end

  def parse_allowed_keys!(definition)
    normalized = definition.to_s.strip.sub(/\s+NOT\s+VALID\z/i, "")
    unrecognized_constraint!(definition) unless normalized.start_with?("CHECK (") && normalized.end_with?(")")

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
      "Unrecognized #{KEY_CHECK_CONSTRAINT} definition on company_module_switches; refusing to replace allowlist: #{definition}"
  end

  def key_check_validated?
    connection.select_value(<<~SQL) == true
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass
        AND conname = #{connection.quote(KEY_CHECK_CONSTRAINT)}
    SQL
  end

  def replace_key_check(keys, validate:)
    remove_check_constraint :company_module_switches, name: KEY_CHECK_CONSTRAINT
    add_check_constraint :company_module_switches,
      "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: KEY_CHECK_CONSTRAINT,
      validate: validate
  end
end

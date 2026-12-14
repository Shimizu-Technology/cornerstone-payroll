# frozen_string_literal: true

require_relative "module_switch_key_constraint"

# The organization_module_switches_key_check allowlist, read and replaced the
# way ModuleSwitchKeyConstraint handles company_module_switches: the live
# PostgreSQL definition is strictly parsed so every other key survives
# whatever order key migrations merge in, and anything but a plain key list
# is refused before any DDL.
module OrganizationModuleSwitchKeyConstraint
  include ModuleSwitchKeyConstraint

  ORGANIZATION_KEY_CHECK_CONSTRAINT = "organization_module_switches_key_check"

  private

  # Row security off so the history checks and validation see every organization.
  def lock_organization_module_switches!
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE organization_module_switches IN ACCESS EXCLUSIVE MODE"
  end

  def current_organization_allowed_keys!
    definition = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(c.oid)
      FROM pg_constraint c
      JOIN pg_class t ON t.oid = c.conrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = current_schema()
        AND t.relname = 'organization_module_switches'
        AND c.conname = #{connection.quote(ORGANIZATION_KEY_CHECK_CONSTRAINT)}
    SQL
    if definition.blank?
      raise ActiveRecord::IrreversibleMigration,
        "Missing #{ORGANIZATION_KEY_CHECK_CONSTRAINT} on organization_module_switches; refusing to replace allowlist."
    end

    parse_allowed_keys!(definition)
  end

  def organization_key_check_validated?
    connection.select_value(<<~SQL) == true
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = 'organization_module_switches'::regclass
        AND conname = #{connection.quote(ORGANIZATION_KEY_CHECK_CONSTRAINT)}
    SQL
  end

  def replace_organization_key_check(keys, validate:)
    remove_check_constraint :organization_module_switches, name: ORGANIZATION_KEY_CHECK_CONSTRAINT
    add_check_constraint :organization_module_switches,
      "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: ORGANIZATION_KEY_CHECK_CONSTRAINT,
      validate: validate
  end

  def unrecognized_constraint!(definition)
    raise ActiveRecord::IrreversibleMigration,
      "Unrecognized #{ORGANIZATION_KEY_CHECK_CONSTRAINT} definition on organization_module_switches; " \
      "refusing to replace allowlist: #{definition}"
  end
end

# frozen_string_literal: true

# Digital W-4 slice W4-1: receipt evidence, exempt and nonresident-alien
# elections, the sources later slices write, and a database guard that keeps
# election history append-only. Link columns land with their target tables.
# Constraints are added NOT VALID so this migration holds its exclusive lock
# only briefly; 20261202010100 validates the existing rows separately.
class AddW4ElectionFoundations < ActiveRecord::Migration[8.1]
  TABLE = :employee_w4_elections
  SOURCE_CONSTRAINT = "employee_w4_elections_source_check"
  ORIGINAL_SOURCES = %w[staff client_approved client_direct employee_creation legacy_profile quickbooks_history default_withholding].freeze
  EXPANDED_SOURCES = (ORIGINAL_SOURCES + %w[employee_esigned paper agency_lock_in agency_release system_exempt_lapse]).freeze

  CONSTRAINTS = {
    "employee_w4_elections_receipt_method_check" =>
      "receipt_method IS NULL OR receipt_method IN ('employee_esign', 'paper', 'agency_letter', 'system')",
    # A form never governs wages paid before the employer received it.
    "employee_w4_elections_received_on_check" => <<~SQL.squish,
      (source NOT IN ('employee_esigned', 'paper') OR (received_on IS NOT NULL AND effective_on >= received_on))
      AND (received_on IS NULL OR w4_signed_on IS NULL OR received_on >= w4_signed_on)
    SQL
    "employee_w4_elections_exempt_check" => <<~SQL.squish,
      NOT withholding_exempt OR (filing_status = 'single' AND NOT w4_step2_multiple_jobs
        AND w4_dependent_credit = 0 AND w4_step4a_other_income = 0 AND w4_step4b_deductions = 0
        AND additional_withholding = 0 AND exempt_tax_year IS NOT NULL AND NOT nonresident_alien)
    SQL
    "employee_w4_elections_exempt_year_check" =>
      "exempt_tax_year IS NULL OR (withholding_exempt AND exempt_tax_year >= 2020)",
    "employee_w4_elections_nonresident_alien_check" =>
      "NOT nonresident_alien OR (NOT withholding_exempt AND filing_status IN ('single', 'married_separate'))",
    "employee_w4_elections_unsigned_sources_check" =>
      "source NOT IN ('agency_lock_in', 'agency_release', 'system_exempt_lapse') OR w4_signed_on IS NULL"
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column TABLE, :received_on, :date
    add_column TABLE, :receipt_method, :string
    add_column TABLE, :withholding_exempt, :boolean, null: false, default: false
    add_column TABLE, :exempt_tax_year, :integer
    add_column TABLE, :nonresident_alien, :boolean, null: false, default: false

    # Deleting a user would null created_by_id on elections they recorded,
    # which the append-only trigger refuses. Keep the user instead, as for
    # other evidence tables; the users controller already explains it.
    replace_creator_foreign_key!(:restrict, validate: false)
    replace_source_constraint!(EXPANDED_SOURCES, validate: false)
    CONSTRAINTS.each { |name, expression| add_check_constraint TABLE, expression, name: name, validate: false }

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_employee_w4_election_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'W-4 election history is append-only' USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_w4_elections_append_only ON employee_w4_elections;
      CREATE TRIGGER employee_w4_elections_append_only BEFORE UPDATE OR DELETE ON employee_w4_elections
        FOR EACH ROW EXECUTE FUNCTION prevent_employee_w4_election_mutation();

      DROP TRIGGER IF EXISTS employee_w4_elections_no_truncate ON employee_w4_elections;
      CREATE TRIGGER employee_w4_elections_no_truncate BEFORE TRUNCATE ON employee_w4_elections
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_w4_election_mutation();
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # Hold the table from the check through the drops, so no row with the new
    # data can commit in between.
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    # Dropping the columns would silently erase W-4 data an original-source row
    # can also carry (a staff election marked exempt, say). Refuse instead.
    if select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM #{TABLE}
        WHERE withholding_exempt OR nonresident_alien OR exempt_tax_year IS NOT NULL
          OR receipt_method IS NOT NULL OR received_on IS NOT NULL
      )
    SQL
      raise ActiveRecord::IrreversibleMigration, "W-4 elections already use the new columns; roll forward instead."
    end
    execute <<~SQL
      DROP TRIGGER IF EXISTS employee_w4_elections_no_truncate ON employee_w4_elections;
      DROP TRIGGER IF EXISTS employee_w4_elections_append_only ON employee_w4_elections;
      DROP FUNCTION IF EXISTS prevent_employee_w4_election_mutation();
    SQL
    CONSTRAINTS.each_key { |name| remove_check_constraint TABLE, name: name }
    # Validated at once: rolling back fails, atomically, once rows use a new
    # source. Recovery from there is a forward fix.
    replace_source_constraint!(ORIGINAL_SOURCES, validate: true)
    replace_creator_foreign_key!(:nullify, validate: true)
    %i[nonresident_alien exempt_tax_year withholding_exempt receipt_method received_on].each { |column| remove_column TABLE, column }
  end

  private

  def replace_creator_foreign_key!(on_delete, validate:)
    remove_foreign_key TABLE, :users, column: :created_by_id
    add_foreign_key TABLE, :users, column: :created_by_id, on_delete: on_delete, validate: validate
  end

  def replace_source_constraint!(sources, validate:)
    remove_check_constraint TABLE, name: SOURCE_CONSTRAINT
    add_check_constraint TABLE, "source IN (#{sources.map { |source| connection.quote(source) }.join(', ')})",
      name: SOURCE_CONSTRAINT, validate: validate
  end
end

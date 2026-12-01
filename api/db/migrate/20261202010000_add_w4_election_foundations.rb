# frozen_string_literal: true

# Digital W-4 slice W4-1: receipt evidence, exempt and nonresident-alien
# elections, the sources later slices write, and a database guard that keeps
# election history append-only. Link columns land with their target tables.
class AddW4ElectionFoundations < ActiveRecord::Migration[8.1]
  TABLE = :employee_w4_elections
  SOURCE_CONSTRAINT = "employee_w4_elections_source_check"
  ORIGINAL_SOURCES = %w[staff client_approved client_direct employee_creation legacy_profile quickbooks_history default_withholding].freeze
  EXPANDED_SOURCES = (ORIGINAL_SOURCES + %w[employee_esigned paper agency_lock_in agency_release system_exempt_lapse]).freeze

  CONSTRAINTS = {
    "employee_w4_elections_receipt_method_check" =>
      "receipt_method IS NULL OR receipt_method IN ('employee_esign', 'paper', 'agency_letter', 'system')",
    "employee_w4_elections_received_on_check" => <<~SQL.squish,
      (source NOT IN ('employee_esigned', 'paper') OR received_on IS NOT NULL)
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
    replace_creator_foreign_key!(:restrict)
    replace_source_constraint!(EXPANDED_SOURCES)
    CONSTRAINTS.each { |name, expression| add_check_constraint TABLE, expression, name: name }

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_employee_w4_election_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        -- Promoting a migration rehearsal into a clean client replaces elections
        -- that never governed a paycheck (MigrationPromotion::SetupSynchronizer).
        IF TG_OP = 'DELETE' AND COALESCE(current_setting('app.w4_election_promotion_purge', true), '') = 'on'
          AND NOT EXISTS (SELECT 1 FROM payroll_items WHERE payroll_items.employee_id = OLD.employee_id) THEN
          RETURN OLD;
        END IF;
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
    execute <<~SQL
      DROP TRIGGER IF EXISTS employee_w4_elections_no_truncate ON employee_w4_elections;
      DROP TRIGGER IF EXISTS employee_w4_elections_append_only ON employee_w4_elections;
      DROP FUNCTION IF EXISTS prevent_employee_w4_election_mutation();
    SQL
    CONSTRAINTS.each_key { |name| remove_check_constraint TABLE, name: name }
    replace_source_constraint!(ORIGINAL_SOURCES)
    replace_creator_foreign_key!(:nullify)
    %i[nonresident_alien exempt_tax_year withholding_exempt receipt_method received_on].each { |column| remove_column TABLE, column }
  end

  private

  def replace_creator_foreign_key!(on_delete)
    remove_foreign_key TABLE, :users, column: :created_by_id
    add_foreign_key TABLE, :users, column: :created_by_id, on_delete: on_delete
  end

  def replace_source_constraint!(sources)
    remove_check_constraint TABLE, name: SOURCE_CONSTRAINT
    add_check_constraint TABLE, "source IN (#{sources.map { |source| connection.quote(source) }.join(', ')})", name: SOURCE_CONSTRAINT
  end
end

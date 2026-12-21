# frozen_string_literal: true

require_relative "support/payroll_source_seal_guards"

# W-F PR 2 (docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md, 3.3
# and 5.1): an Organization Admin's append-only confirmation that a committed
# run's native time was already paid or is still owed. One per pay period,
# idempotent per company key. No backfill: nothing existing is a confirmation.
class AddReleaseConfirmationToPayrollSourceSeals < ActiveRecord::Migration[8.1]
  ORIGINAL_STAGES = "stage IN ('staff_approval', 'client_approval', 'commit')"
  STAGES = "stage IN ('staff_approval', 'client_approval', 'commit', 'release_confirmation')"
  # The three columns are all set on a confirmation and all empty on every other stage.
  CONFIRMATION = <<~SQL.squish
    (stage = 'release_confirmation'
      AND confirmation_reason IS NOT NULL AND idempotency_key IS NOT NULL AND request_fingerprint IS NOT NULL
      AND char_length(btrim(confirmation_reason)) BETWEEN 10 AND 1000
      AND char_length(idempotency_key) BETWEEN 8 AND 128
      AND request_fingerprint ~ '^[0-9a-f]{64}$')
    OR (stage <> 'release_confirmation'
      AND confirmation_reason IS NULL AND idempotency_key IS NULL AND request_fingerprint IS NULL)
  SQL

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :payroll_source_seals, :confirmation_reason, :text
    add_column :payroll_source_seals, :idempotency_key, :string
    add_column :payroll_source_seals, :request_fingerprint, :string

    remove_check_constraint :payroll_source_seals, name: :payroll_source_seals_stage_check
    add_check_constraint :payroll_source_seals, STAGES, name: :payroll_source_seals_stage_check
    add_check_constraint :payroll_source_seals, CONFIRMATION, name: :payroll_source_seals_confirmation_check

    add_index :payroll_source_seals, :pay_period_id, unique: true, where: "stage = 'release_confirmation'",
      name: :idx_payroll_source_seals_one_confirmation
    add_index :payroll_source_seals, %i[company_id idempotency_key], unique: true,
      where: "idempotency_key IS NOT NULL", name: :idx_payroll_source_seals_confirmation_key

    execute PayrollSourceSealGuards.confirmation_schema_sql
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE payroll_source_seals IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_source_seals WHERE stage = 'release_confirmation')")
      raise ActiveRecord::IrreversibleMigration,
        "Payroll time confirmations must be retained. Turn PAYROLL_SOURCE_HOLD_RULE off and keep these columns."
    end

    execute "DROP TRIGGER IF EXISTS payroll_source_seals_confirmation_guard ON payroll_source_seals"
    execute "DROP FUNCTION IF EXISTS guard_payroll_source_release_confirmation()"
    remove_index :payroll_source_seals, name: :idx_payroll_source_seals_confirmation_key
    remove_index :payroll_source_seals, name: :idx_payroll_source_seals_one_confirmation
    remove_check_constraint :payroll_source_seals, name: :payroll_source_seals_confirmation_check
    remove_check_constraint :payroll_source_seals, name: :payroll_source_seals_stage_check
    add_check_constraint :payroll_source_seals, ORIGINAL_STAGES, name: :payroll_source_seals_stage_check
    remove_column :payroll_source_seals, :request_fingerprint
    remove_column :payroll_source_seals, :idempotency_key
    remove_column :payroll_source_seals, :confirmation_reason
  end
end

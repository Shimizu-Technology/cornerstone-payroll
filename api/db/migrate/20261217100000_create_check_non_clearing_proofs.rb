# frozen_string_literal: true

require_relative "support/check_non_clearing_proof_guards"

# Positive non-clearing proof for legacy AIRE checks retired while the prior
# timekeeping service is detached (p5.04, #901). Additive only: one
# company-scoped, append-only table under the standard company RLS policy,
# with composite tenant foreign keys, paired proof checks, an insert guard and
# retained-evidence rollback protection.
class CreateCheckNonClearingProofs < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :check_non_clearing_proofs
  OPERATION_KINDS = %w[detached_check_reissue detached_whole_payroll_void stop_payment_renewal].freeze
  RETIREMENT_KINDS = %w[detached_check_reissue detached_whole_payroll_void].freeze
  # proof_kind => the pending-presentment dispositions it may carry.
  PROOF_DISPOSITIONS = {
    "bank_stop_payment_confirmed" => %w[
      none_confirmed_by_bank presentment_blocked_by_stop_payment presentment_returned_unpaid_and_blocked
    ],
    "bank_dishonored_and_stop_placed" => %w[presentment_returned_unpaid_and_blocked],
    "bank_stale_dated_non_honorable" => %w[none_confirmed_by_bank presentment_rejected_stale_dated],
    "payer_destroyed_and_bank_positive_pay_voided" => %w[none_confirmed_by_bank presentment_blocked_by_positive_pay_void]
  }.freeze
  STOP_PAYMENT_KINDS = %w[bank_stop_payment_confirmed bank_dishonored_and_stop_placed].freeze
  DESTRUCTION_KIND = "payer_destroyed_and_bank_positive_pay_voided"

  def up
    # All indexes and checks belong to a new, empty table. Release the locks
    # on referenced tables before validating each foreign key separately.
    with_lock_timeout { create_proof_table }

    connection.foreign_keys(TABLE).each do |key|
      with_lock_timeout { validate_foreign_key TABLE, name: key.name }
    end
  end

  def down
    with_lock_timeout do
      # app.rls_mode = 'system' evaluates the RLS policy across all tenants
      # even under FORCE RLS and NOBYPASSRLS roles.
      execute "SET LOCAL app.rls_mode = 'system'"
      CheckNonClearingProofGuards.refuse_retained_evidence!(connection)

      # The reconciliation guard without the retired-check branch, as before.
      execute CheckNonClearingProofGuards.reconciliation_guard_sql(retired_instruments: false)
      drop_table TABLE if table_exists?(TABLE)
      execute "DROP FUNCTION IF EXISTS protect_check_non_clearing_proofs()"
      execute "DROP FUNCTION IF EXISTS guard_check_non_clearing_proof_insert()"
      execute "DROP FUNCTION IF EXISTS check_non_clearing_proof_identity(text)"
    end
  end

  private

  def with_lock_timeout
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      yield
    end
  end

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def create_proof_table
    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.bigint :payroll_item_id, null: false
      t.string :source_system, null: false, default: "aire"
      t.bigint :external_workforce_snapshot_id, null: false
      t.bigint :confirmed_by_user_id, null: false
      t.string :operation_kind, null: false
      t.bigint :prior_proof_id
      t.string :original_check_number, null: false
      t.string :normalized_check_number, null: false
      t.bigint :original_amount_cents, null: false
      t.string :proof_kind, null: false
      t.string :pending_presentment_disposition, null: false
      t.string :evidence_reference, null: false
      t.string :destruction_attestation_reference
      t.date :confirmed_on, null: false
      t.date :stop_payment_expires_on
      t.text :reason, null: false
      t.string :idempotency_key, null: false
      t.string :request_digest, null: false
      t.string :replacement_check_number
      t.jsonb :result_payload, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_cncp_tenant_key
      t.index %i[company_id idempotency_key], unique: true, name: :idx_cncp_idempotency
      t.index %i[company_id payroll_item_id normalized_check_number], unique: true,
        where: "operation_kind IN (#{quoted(RETIREMENT_KINDS)})", name: :idx_cncp_one_retirement_per_instrument
      t.index %i[company_id pay_period_id payroll_item_id created_at], name: :idx_cncp_lookup
      t.index %i[payroll_item_id company_id], name: :idx_cncp_payroll_item
      t.index %i[pay_period_id company_id], name: :idx_cncp_pay_period
      t.index %i[external_workforce_snapshot_id company_id source_system], name: :idx_cncp_snapshot
      t.index :confirmed_by_user_id, name: :idx_cncp_confirmed_by
      # Strictly linear renewals: each proof is renewed at most once.
      t.index %i[company_id prior_proof_id], unique: true, where: "prior_proof_id IS NOT NULL", name: :idx_cncp_one_renewal_per_proof

      t.check_constraint "source_system = 'aire'", name: :cncp_source_system_check
      t.check_constraint "operation_kind IN (#{quoted(OPERATION_KINDS)})", name: :cncp_operation_kind_check
      t.check_constraint "(operation_kind = 'stop_payment_renewal') = (prior_proof_id IS NOT NULL)", name: :cncp_prior_proof_check
      t.check_constraint "btrim(original_check_number) <> ''", name: :cncp_original_check_number_check
      t.check_constraint "btrim(normalized_check_number) <> ''", name: :cncp_normalized_check_number_check
      t.check_constraint "original_amount_cents > 0", name: :cncp_amount_check
      t.check_constraint "proof_kind IN (#{quoted(PROOF_DISPOSITIONS.keys)})", name: :cncp_proof_kind_check
      t.check_constraint PROOF_DISPOSITIONS.map { |kind, dispositions|
        "(proof_kind = '#{kind}' AND pending_presentment_disposition IN (#{quoted(dispositions)}))"
      }.join(" OR "), name: :cncp_disposition_check
      t.check_constraint "btrim(evidence_reference) <> '' AND char_length(evidence_reference) <= 255", name: :cncp_evidence_reference_check
      t.check_constraint "(proof_kind = '#{DESTRUCTION_KIND}' AND destruction_attestation_reference IS NOT NULL " \
        "AND btrim(destruction_attestation_reference) <> '' AND char_length(destruction_attestation_reference) <= 255) OR " \
        "(proof_kind <> '#{DESTRUCTION_KIND}' AND destruction_attestation_reference IS NULL)", name: :cncp_destruction_attestation_check
      t.check_constraint "(proof_kind NOT IN (#{quoted(STOP_PAYMENT_KINDS)}) OR stop_payment_expires_on IS NOT NULL) AND " \
        "(stop_payment_expires_on IS NULL OR stop_payment_expires_on >= confirmed_on)", name: :cncp_stop_payment_expiry_check
      t.check_constraint "char_length(btrim(reason)) >= 10", name: :cncp_reason_check
      t.check_constraint "btrim(idempotency_key) <> '' AND char_length(idempotency_key) <= 100", name: :cncp_idempotency_key_check
      t.check_constraint "request_digest ~ '^[0-9a-f]{64}$'", name: :cncp_request_digest_check
      t.check_constraint "(operation_kind = 'detached_check_reissue') = " \
        "(replacement_check_number IS NOT NULL AND btrim(replacement_check_number) <> '')", name: :cncp_replacement_check
      t.check_constraint "jsonb_typeof(result_payload) = 'object' AND result_payload <> '{}'::jsonb AND result_payload ? 'final_disposition'",
        name: :cncp_result_payload_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict, validate: false
    add_foreign_key TABLE, :pay_periods, column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_cncp_pay_period_tenant, on_delete: :restrict, validate: false
    add_foreign_key TABLE, :payroll_items, column: %i[payroll_item_id company_id], primary_key: %i[id company_id],
      name: :fk_cncp_payroll_item_tenant, on_delete: :restrict, validate: false
    add_foreign_key TABLE, :external_workforce_snapshots, column: %i[external_workforce_snapshot_id company_id source_system],
      primary_key: %i[id company_id source_system], name: :fk_cncp_snapshot_tenant, on_delete: :restrict, validate: false
    add_foreign_key TABLE, :users, column: :confirmed_by_user_id, on_delete: :restrict, validate: false
    add_foreign_key TABLE, TABLE, column: %i[prior_proof_id company_id], primary_key: %i[id company_id],
      name: :fk_cncp_prior_proof_tenant, on_delete: :restrict, validate: false

    execute CheckNonClearingProofGuards.schema_sql
    install_rls_policies
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end

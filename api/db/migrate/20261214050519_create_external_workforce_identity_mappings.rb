# frozen_string_literal: true

require_relative "support/external_workforce_history_guards"

# One row per external worker (current or former) and the Payroll employee it
# maps to (p3.12, #885). The system proposes only an unambiguous match; an
# operator records every decision with a reason. Login-link verification is a
# separate status: matching a worker never binds or grants a sign-in.
class CreateExternalWorkforceIdentityMappings < ActiveRecord::Migration[8.1]
  TABLE = :external_workforce_identity_mappings

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.string :source_worker_id, null: false
      t.bigint :snapshot_id, null: false
      t.bigint :worker_record_id, null: false
      t.string :worker_status, null: false
      t.string :source_display_name
      t.string :source_email
      t.string :disposition, null: false
      t.string :disposition_source, null: false, default: "system"
      t.bigint :proposed_employee_id
      t.string :proposal_basis
      t.bigint :candidate_employee_ids, array: true, null: false, default: []
      t.bigint :employee_id
      t.bigint :decided_by_user_id
      t.datetime :decided_at
      t.text :decision_reason
      t.string :login_link_status, null: false, default: "unverified"
      t.bigint :login_link_verified_by_user_id
      t.datetime :login_link_verified_at
      t.text :login_link_note
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[company_id source_system source_worker_id], unique: true, name: :idx_ext_workforce_mappings_worker
      t.index %i[company_id disposition], name: :idx_ext_workforce_mappings_disposition
      t.index %i[company_id worker_status], name: :idx_ext_workforce_mappings_worker_status
      # One Payroll employee can be matched to only one external worker per source.
      t.index %i[company_id source_system employee_id], unique: true,
        where: "disposition = 'matched' AND employee_id IS NOT NULL", name: :idx_ext_workforce_mappings_employee
      t.index %i[proposed_employee_id company_id], where: "proposed_employee_id IS NOT NULL", name: :idx_ext_workforce_mappings_proposed
      t.index %i[snapshot_id company_id source_system], name: :idx_ext_workforce_mappings_snapshot
      t.index %i[worker_record_id company_id], name: :idx_ext_workforce_mappings_record
      t.index :decided_by_user_id, where: "decided_by_user_id IS NOT NULL", name: :idx_ext_workforce_mappings_decided_by
      t.index :login_link_verified_by_user_id, where: "login_link_verified_by_user_id IS NOT NULL",
        name: :idx_ext_workforce_mappings_login_verifier

      t.check_constraint "source_system IN ('aire')", name: :ext_workforce_mappings_source_check
      t.check_constraint "source_worker_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'", name: :ext_workforce_mappings_worker_id_check
      t.check_constraint "worker_status IN ('current', 'former')", name: :ext_workforce_mappings_worker_status_check
      t.check_constraint <<~SQL.squish, name: :ext_workforce_mappings_disposition_check
        disposition IN ('proposed', 'matched', 'ambiguous', 'unmatched', 'former_worker_archive_only', 'deferred_for_resolution')
      SQL
      t.check_constraint "disposition_source IN ('system', 'operator')", name: :ext_workforce_mappings_disposition_source_check
      # A system row is only a proposal; a decision always names who and why.
      t.check_constraint <<~SQL.squish, name: :ext_workforce_mappings_system_check
        disposition_source <> 'system' OR (disposition IN ('proposed', 'ambiguous', 'unmatched')
          AND employee_id IS NULL AND decided_by_user_id IS NULL AND decided_at IS NULL AND decision_reason IS NULL)
      SQL
      t.check_constraint <<~SQL.squish, name: :ext_workforce_mappings_operator_check
        disposition_source <> 'operator' OR (disposition <> 'proposed' AND decided_by_user_id IS NOT NULL
          AND decided_at IS NOT NULL AND length(btrim(coalesce(decision_reason, ''))) >= 3)
      SQL
      t.check_constraint "(disposition = 'matched') = (employee_id IS NOT NULL)", name: :ext_workforce_mappings_matched_check
      t.check_constraint "(disposition = 'proposed') = (proposed_employee_id IS NOT NULL AND proposal_basis IS NOT NULL) OR disposition_source = 'operator'",
        name: :ext_workforce_mappings_proposed_check
      t.check_constraint "proposal_basis IS NULL OR proposal_basis IN ('existing_time_tracking_mapping', 'email_and_name')",
        name: :ext_workforce_mappings_proposal_basis_check
      t.check_constraint "disposition <> 'former_worker_archive_only' OR worker_status = 'former'",
        name: :ext_workforce_mappings_archive_only_check
      t.check_constraint <<~SQL.squish, name: :ext_workforce_mappings_login_status_check
        login_link_status IN ('unverified', 'verified', 'not_applicable_former', 'mismatch_flagged')
      SQL
      t.check_constraint <<~SQL.squish, name: :ext_workforce_mappings_login_verifier_check
        (login_link_status = 'unverified') =
          (login_link_verified_by_user_id IS NULL AND login_link_verified_at IS NULL)
      SQL
      t.check_constraint "login_link_status <> 'verified' OR (disposition = 'matched' AND worker_status = 'current')",
        name: :ext_workforce_mappings_login_verified_check
      t.check_constraint "login_link_status <> 'not_applicable_former' OR worker_status = 'former'",
        name: :ext_workforce_mappings_login_former_check
      t.check_constraint "login_link_status <> 'mismatch_flagged' OR length(btrim(coalesce(login_link_note, ''))) >= 3",
        name: :ext_workforce_mappings_login_mismatch_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_workforce_mappings_snapshot, on_delete: :restrict
    add_foreign_key TABLE, :external_workforce_snapshot_records,
      column: %i[worker_record_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_workforce_mappings_record, on_delete: :restrict
    add_foreign_key TABLE, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_workforce_mappings_employee, on_delete: :restrict
    add_foreign_key TABLE, :employees, column: %i[proposed_employee_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_workforce_mappings_proposed_employee, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :decided_by_user_id, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :login_link_verified_by_user_id, on_delete: :restrict

    execute ExternalWorkforceHistoryGuards.mapping_schema_sql
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    ExternalWorkforceHistoryGuards.refuse_retained_evidence!(connection)

    # Dropping the table drops its triggers, check constraints, foreign keys
    # and RLS policies with it.
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS protect_external_workforce_identity_mappings()"
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end

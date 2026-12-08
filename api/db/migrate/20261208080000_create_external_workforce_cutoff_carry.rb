# frozen_string_literal: true

require_relative "support/external_workforce_cutoff_carry_guards"

# Carry AIRE's cutoff history, effective cutoff state and cutoff
# acknowledgments into native timekeeping (p3.15, #888). Additive only.
#
# - external_workforce_cutoff_carry_runs: one append-only receipt per executed
#   carry (snapshot, operator, counts, the unresolved and skipped records).
# - external_workforce_cutoff_carry_records: the ledger. One row per source
#   record (revision or acknowledgment) saying what became of it and which
#   native row it became. A rerun finds a carried record here and does nothing.
# - timekeeping_cutoff_events gains provenance: the ledger row a carried event
#   came from and, when the AIRE actor has no Payroll user, the actor's name as
#   AIRE recorded it. actor_user_id becomes nullable for exactly that case; a
#   check keeps native events requiring an actor.
#
# Both new tables carry company_id, composite tenant foreign keys and the
# standard company RLS policy. Nothing reads them until a demo company has the
# phone clock and cutoff controls switches on.
class CreateExternalWorkforceCutoffCarry < ActiveRecord::Migration[8.1]
  RUNS = :external_workforce_cutoff_carry_runs
  RECORDS = :external_workforce_cutoff_carry_records
  SHA256 = "'^[0-9a-f]{64}$'"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table RUNS do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.bigint :snapshot_id, null: false
      t.bigint :actor_user_id, null: false
      t.string :input_sha256, null: false
      t.jsonb :counts, null: false, default: {}
      t.jsonb :manifest, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_ext_cutoff_carry_runs_identity
      t.index %i[company_id created_at], name: :idx_ext_cutoff_carry_runs_company_time
      t.index %i[snapshot_id company_id source_system], name: :idx_ext_cutoff_carry_runs_snapshot
      t.index :actor_user_id, name: :idx_ext_cutoff_carry_runs_actor

      t.check_constraint "source_system IN ('aire')", name: :ext_cutoff_carry_runs_source_check
      t.check_constraint "input_sha256 ~ #{SHA256}", name: :ext_cutoff_carry_runs_sha_check
      t.check_constraint "jsonb_typeof(counts) = 'object' AND jsonb_typeof(manifest) = 'object'",
        name: :ext_cutoff_carry_runs_json_check
    end
    add_foreign_key RUNS, :companies, on_delete: :restrict
    add_foreign_key RUNS, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_cutoff_carry_runs_snapshot, on_delete: :restrict
    add_foreign_key RUNS, :users, column: :actor_user_id, on_delete: :restrict

    create_table RECORDS do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.string :record_type, null: false
      t.string :source_id, null: false
      t.string :payload_sha256, null: false
      t.bigint :snapshot_id, null: false
      t.bigint :snapshot_record_id, null: false
      t.bigint :first_run_id, null: false
      t.bigint :last_run_id, null: false
      t.integer :attempts, null: false, default: 1
      t.string :disposition, null: false
      t.string :reason_code, null: false
      t.text :reason_detail
      t.bigint :pay_period_id
      t.string :native_type
      t.bigint :native_id
      t.integer :notice_version
      t.string :notice_digest
      t.timestamps

      t.index %i[company_id source_system record_type source_id], unique: true, name: :idx_ext_cutoff_carry_records_source
      t.index %i[id company_id], unique: true, name: :idx_ext_cutoff_carry_records_identity
      t.index %i[company_id disposition], name: :idx_ext_cutoff_carry_records_disposition
      t.index %i[native_type native_id], where: "native_id IS NOT NULL", name: :idx_ext_cutoff_carry_records_native
      t.index %i[snapshot_id company_id source_system], name: :idx_ext_cutoff_carry_records_snapshot
      t.index %i[snapshot_record_id company_id], name: :idx_ext_cutoff_carry_records_snapshot_record
      t.index %i[first_run_id company_id], name: :idx_ext_cutoff_carry_records_first_run
      t.index %i[last_run_id company_id], name: :idx_ext_cutoff_carry_records_last_run
      t.index %i[pay_period_id company_id], where: "pay_period_id IS NOT NULL", name: :idx_ext_cutoff_carry_records_period

      t.check_constraint "source_system IN ('aire')", name: :ext_cutoff_carry_records_source_check
      t.check_constraint <<~SQL.squish, name: :ext_cutoff_carry_records_type_check
        record_type IN ('payroll_calendar_period_revision', 'payroll_cutoff_acknowledgement')
      SQL
      t.check_constraint "source_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'", name: :ext_cutoff_carry_records_source_id_check
      t.check_constraint "payload_sha256 ~ #{SHA256}", name: :ext_cutoff_carry_records_sha_check
      t.check_constraint "disposition IN ('carried', 'unresolved', 'skipped')", name: :ext_cutoff_carry_records_disposition_check
      t.check_constraint "attempts >= 1", name: :ext_cutoff_carry_records_attempts_check
      t.check_constraint "length(btrim(reason_code)) BETWEEN 1 AND 80", name: :ext_cutoff_carry_records_reason_check
      t.check_constraint <<~SQL.squish, name: :ext_cutoff_carry_records_native_check
        (disposition = 'carried') = (native_type IS NOT NULL AND native_id IS NOT NULL)
          AND (native_type IS NULL OR native_type IN ('TimekeepingCutoffEvent', 'TimekeepingCutoffAcknowledgement'))
      SQL
      t.check_constraint "notice_digest IS NULL OR notice_digest ~ #{SHA256}", name: :ext_cutoff_carry_records_digest_check
      t.check_constraint "notice_version IS NULL OR notice_version >= 0", name: :ext_cutoff_carry_records_notice_version_check
    end
    add_foreign_key RECORDS, :companies, on_delete: :restrict
    add_foreign_key RECORDS, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_cutoff_carry_records_snapshot, on_delete: :restrict
    add_foreign_key RECORDS, :external_workforce_snapshot_records,
      column: %i[snapshot_record_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_cutoff_carry_records_snapshot_record, on_delete: :restrict
    # The run receipt is written last, after the ledger rows that point at it,
    # so these two checks wait for commit.
    add_foreign_key RECORDS, RUNS, column: %i[first_run_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_cutoff_carry_records_first_run, on_delete: :restrict, deferrable: :deferred
    add_foreign_key RECORDS, RUNS, column: %i[last_run_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_cutoff_carry_records_last_run, on_delete: :restrict, deferrable: :deferred
    # A ledger row can only name a pay period of its own company.
    add_foreign_key RECORDS, :pay_periods, column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_cutoff_carry_records_pay_period, on_delete: :restrict

    # A carried event keeps who set it as AIRE recorded it when that person has
    # no Payroll user. Native events still need a user.
    add_column :timekeeping_cutoff_events, :external_actor_label, :string, limit: 200
    add_column :timekeeping_cutoff_events, :external_carry_record_id, :bigint
    change_column_null :timekeeping_cutoff_events, :actor_user_id, true
    add_index :timekeeping_cutoff_events, :external_carry_record_id, unique: true,
      where: "external_carry_record_id IS NOT NULL", name: :idx_tk_cutoff_events_carry_record
    add_foreign_key :timekeeping_cutoff_events, RECORDS,
      column: %i[external_carry_record_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_cutoff_events_carry_record, on_delete: :restrict
    add_check_constraint :timekeeping_cutoff_events, <<~SQL.squish, name: :tk_cutoff_events_actor_check
      actor_user_id IS NOT NULL
        OR (external_carry_record_id IS NOT NULL AND length(btrim(coalesce(external_actor_label, ''))) BETWEEN 1 AND 200)
    SQL

    execute ExternalWorkforceCutoffCarryGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    ExternalWorkforceCutoffCarryGuards.refuse_retained_evidence!(connection)

    remove_check_constraint :timekeeping_cutoff_events, name: :tk_cutoff_events_actor_check
    remove_foreign_key :timekeeping_cutoff_events, name: :fk_tk_cutoff_events_carry_record
    remove_index :timekeeping_cutoff_events, name: :idx_tk_cutoff_events_carry_record
    remove_column :timekeeping_cutoff_events, :external_carry_record_id
    remove_column :timekeeping_cutoff_events, :external_actor_label
    change_column_null :timekeeping_cutoff_events, :actor_user_id, false

    # Dropping a table drops its triggers, check constraints, foreign keys and
    # RLS policies with it. The ledger references the runs, so it goes first.
    drop_table RECORDS
    drop_table RUNS
    execute "DROP FUNCTION IF EXISTS protect_external_workforce_cutoff_carry_records()"
    execute "DROP FUNCTION IF EXISTS protect_external_workforce_cutoff_carry_runs()"
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ RUNS, RECORDS ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end

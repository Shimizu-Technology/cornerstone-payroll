# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Kiosk delivery (p1.08 B4b, spec 8.1 M8 and 8.10). The tablet tells the
# server when a countdown starts (an intent), every commit and refusal writes
# its outcome on the intent, and a sweep marks the rest unresolved, so a punch
# the worker walked away from is either saved or recorded as not saved. A
# session's commit grant lets a retry land after the 2-minute session ended;
# the session row keeps only its digest. A manager's Mark handled is an
# append-only review row.
#
# The foreign key to timekeeping_clock_actions is added in M8b, once M8a has
# built the (id, company_id) index it needs; the grant check is validated
# there too.
class CreateTimekeepingKioskActionIntents < ActiveRecord::Migration[8.1]
  INTENTS = :timekeeping_kiosk_action_intents
  REVIEWS = :timekeeping_kiosk_action_intent_reviews
  SESSIONS = :timekeeping_kiosk_sessions
  GRANT_CHECK = :tk_kiosk_sessions_commit_grant_check
  GRANT_COLUMNS = %i[commit_grant_revoked_reason commit_grant_revoked_at commit_grant_expires_at commit_grant_digest].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table INTENTS do |t|
      t.bigint :company_id, null: false
      t.bigint :kiosk_device_id, null: false
      t.bigint :kiosk_session_id, null: false
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.string :action_key, null: false
      t.string :action_kind, null: false
      t.string :created_by, null: false
      # The notice's monotonic time since the count began; notice rows only.
      t.integer :elapsed_ms
      t.datetime :received_at, null: false
      t.datetime :commit_due_at, null: false
      t.boolean :timing_trusted, null: false
      t.datetime :grant_expires_at, null: false
      t.string :outcome
      t.string :outcome_reason
      # Committed and refused only: was the worker still at the screen.
      t.boolean :outcome_attended
      t.datetime :outcome_at
      t.bigint :clock_action_id
      t.datetime :created_at, null: false

      t.index %i[company_id kiosk_device_id action_key], unique: true, name: :idx_tk_kiosk_intents_device_key
      t.index %i[id company_id], unique: true, name: :idx_tk_kiosk_intents_tenant_key
      t.index %i[company_id clock_subject_id received_at], name: :idx_tk_kiosk_intents_subject
      t.index %i[company_id kiosk_session_id], name: :idx_tk_kiosk_intents_session
      t.index %i[company_id grant_expires_at], where: "outcome IS NULL", name: :idx_tk_kiosk_intents_sweep
      t.index %i[company_id outcome_at], where: "outcome IN ('unresolved', 'dropped', 'refused')",
        name: :idx_tk_kiosk_intents_problems
      t.index %i[clock_action_id company_id], where: "clock_action_id IS NOT NULL", name: :idx_tk_kiosk_intents_clock_action

      t.check_constraint "action_kind IN ('clock_in', 'clock_out', 'break_start', 'break_end', 'break_end_clock_out')",
        name: :tk_kiosk_intents_kind_check
      t.check_constraint "created_by IN ('notice', 'commit', 'failure_report')", name: :tk_kiosk_intents_created_by_check
      t.check_constraint "(created_by = 'notice') = (elapsed_ms IS NOT NULL) AND (elapsed_ms IS NULL OR elapsed_ms >= 0)",
        name: :tk_kiosk_intents_elapsed_check
      t.check_constraint "NOT timing_trusted OR (created_by = 'notice' AND elapsed_ms <= 10000)",
        name: :tk_kiosk_intents_trusted_check
      t.check_constraint "commit_due_at <= received_at + interval '5 seconds'", name: :tk_kiosk_intents_due_check
      t.check_constraint "outcome IS NULL OR outcome IN ('committed', 'canceled', 'dropped', 'refused', 'unresolved')",
        name: :tk_kiosk_intents_outcome_check
      t.check_constraint "(outcome IS NULL) = (outcome_at IS NULL)", name: :tk_kiosk_intents_outcome_at_check
      # COALESCE: a bare comparison is NULL, and so passes, while outcome is null.
      t.check_constraint "(COALESCE(outcome, '') = 'committed') = (clock_action_id IS NOT NULL)",
        name: :tk_kiosk_intents_committed_check
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_intents_outcome_reason_check
        (outcome IS NULL AND outcome_reason IS NULL) OR (outcome = 'committed' AND outcome_reason IS NULL)
        OR (outcome = 'canceled' AND outcome_reason = 'canceled')
        OR (outcome = 'dropped' AND outcome_reason IN ('slept', 'closed_mid_count'))
        OR (outcome = 'unresolved' AND outcome_reason IN ('tablet_gave_up', 'sweep'))
        OR (outcome = 'refused' AND outcome_reason ~ '^[a-z][a-z_]{1,63}$')
      SQL
      t.check_constraint "(COALESCE(outcome, '') IN ('committed', 'refused')) = (outcome_attended IS NOT NULL)",
        name: :tk_kiosk_intents_outcome_attended_check
    end

    add_foreign_key INTENTS, :companies, on_delete: :restrict
    add_foreign_key INTENTS, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_intents_device, on_delete: :restrict
    # idx_tk_kiosk_sessions_punch_key: the session names this device and worker.
    add_foreign_key INTENTS, SESSIONS,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_tk_kiosk_intents_session, on_delete: :restrict
    add_foreign_key INTENTS, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_kiosk_intents_subject, on_delete: :restrict

    create_table REVIEWS do |t|
      t.bigint :company_id, null: false
      t.bigint :intent_id, null: false
      t.bigint :actor_user_id, null: false
      t.string :note
      t.datetime :created_at, null: false

      # One Mark handled per intent.
      t.index %i[company_id intent_id], unique: true, name: :idx_tk_kiosk_intent_reviews_intent
      t.index :actor_user_id, name: :idx_tk_kiosk_intent_reviews_actor

      t.check_constraint "note IS NULL OR char_length(note) <= 500", name: :tk_kiosk_intent_reviews_note_check
    end

    add_foreign_key REVIEWS, :companies, on_delete: :restrict
    add_foreign_key REVIEWS, INTENTS,
      column: %i[intent_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_intent_reviews_intent, on_delete: :restrict
    add_foreign_key REVIEWS, :users, column: :actor_user_id, on_delete: :restrict

    add_column SESSIONS, :commit_grant_digest, :string
    add_column SESSIONS, :commit_grant_expires_at, :datetime
    add_column SESSIONS, :commit_grant_revoked_at, :datetime
    add_column SESSIONS, :commit_grant_revoked_reason, :string
    add_check_constraint SESSIONS, <<~SQL.squish, name: GRANT_CHECK, validate: false
      (commit_grant_digest IS NULL) = (commit_grant_expires_at IS NULL)
      AND (commit_grant_digest IS NULL OR (commit_grant_digest ~ '^[0-9a-f]{64}$'
        AND commit_grant_expires_at > started_at AND commit_grant_expires_at <= started_at + interval '20 minutes'))
      AND (commit_grant_revoked_at IS NULL) = (commit_grant_revoked_reason IS NULL)
      AND (commit_grant_revoked_at IS NULL OR commit_grant_digest IS NOT NULL)
      AND (commit_grant_revoked_reason IS NULL OR commit_grant_revoked_reason IN
        ('credential_updated', 'credential_disabled', 'pin_reset', 'device_revoked'))
    SQL

    execute TimekeepingKioskGuards.session_lifecycle_sql(extension: true, grant: true)
    execute TimekeepingKioskGuards.delivery_schema_sql
    install_rls_policy(INTENTS)
    install_rls_policy(REVIEWS)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The kiosk tables force RLS; without this the guard would see no rows.
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    execute TimekeepingKioskGuards.session_lifecycle_sql(extension: true)
    remove_check_constraint SESSIONS, name: GRANT_CHECK
    GRANT_COLUMNS.each { |column| remove_column SESSIONS, column }

    # Dropping a table drops its triggers, checks, foreign keys and policies.
    drop_table REVIEWS
    drop_table INTENTS
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_action_intent_reviews()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_action_intent()"
  end

  private

  def install_rls_policy(table)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
  end
end

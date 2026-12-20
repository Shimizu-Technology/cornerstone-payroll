# frozen_string_literal: true

# Forms tracker MVP-1 (onboarding spec v6 §3, §4, §7; owner decision Dec 20).
# Additive only: four new, empty company-scoped tables under the standard
# company RLS policy (EXPECT_RLS 323 -> 327).
#
# - onboarding_form_settings: the per-company "ask everyone for a new form"
#   choice. Off unless someone turns it on. It preselects every worker for a
#   bulk request and changes the email's wording; it never changes withholding.
# - onboarding_form_batches: one bulk W-4 invite (at most 50 people, on-file
#   addresses only), with its exclusions. One open batch per company.
# - onboarding_form_sends: one W-4 invite sent to one worker, alone or in a
#   batch. The open request line on the tracker reads from it. Holds no email
#   address or taxpayer ID.
# - employee_form_searches: append-only "Searched, not found" marks. Withholding
#   never changes because of one.
#
# The onboarding_form_requests table (PR #1448) isn't touched; MVP-2 links each
# send (a delivery attempt) to its request once both are on main. form_kind
# already allows 'w9' on batches and sends, and wording 'w9_required', so W-9
# sending in MVP-2 needs no constraint change. This migration sorts after
# #1448's (20261220130000) and main's 20261220120000.
class CreateOnboardingFormTracker < ActiveRecord::Migration[8.1]
  SETTINGS = :onboarding_form_settings
  BATCHES = :onboarding_form_batches
  SENDS = :onboarding_form_sends
  SEARCHES = :employee_form_searches
  TABLES = [ SETTINGS, BATCHES, SENDS, SEARCHES ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table SETTINGS do |t|
      t.bigint :company_id, null: false
      t.datetime :redo_all_since
      t.bigint :updated_by_id
      t.timestamps

      t.index :company_id, unique: true, name: :idx_onboarding_form_settings_company
      t.index %i[id company_id], unique: true, name: :idx_onboarding_form_settings_tenant_key
      t.index :updated_by_id, where: "updated_by_id IS NOT NULL", name: :idx_onboarding_form_settings_updated_by
    end

    create_table BATCHES do |t|
      t.bigint :company_id, null: false
      t.string :form_kind, null: false, default: "w4"
      t.string :request_key, null: false
      t.string :status, null: false, default: "running"
      t.bigint :started_by_id, null: false
      t.boolean :started_by_staff, null: false, default: false
      t.integer :selected_count, null: false
      t.integer :excluded_count, null: false, default: 0
      t.jsonb :exclusions, null: false, default: []
      t.datetime :started_at, null: false
      t.datetime :finished_at
      t.datetime :cancelled_at
      t.bigint :cancelled_by_id
      t.string :request_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_onboarding_form_batches_tenant_key
      t.index %i[company_id request_key], unique: true, name: :idx_onboarding_form_batches_request_key
      t.index %i[company_id started_at], name: :idx_onboarding_form_batches_company_started
      # One batch at a time per company.
      t.index :company_id, unique: true, where: "status = 'running'", name: :idx_onboarding_form_batches_one_running
      t.index :started_by_id, name: :idx_onboarding_form_batches_started_by
      t.index :cancelled_by_id, where: "cancelled_by_id IS NOT NULL", name: :idx_onboarding_form_batches_cancelled_by

      t.check_constraint "form_kind IN ('w4', 'w9')", name: :onboarding_form_batches_kind_check
      t.check_constraint "status IN ('running', 'finished', 'cancelled')", name: :onboarding_form_batches_status_check
      # The cap of 50 per batch is the server's, here and in OnboardingForms::Batch.
      t.check_constraint "selected_count BETWEEN 1 AND 50", name: :onboarding_form_batches_size_check
      t.check_constraint "excluded_count >= 0", name: :onboarding_form_batches_excluded_check
      t.check_constraint "jsonb_typeof(exclusions) = 'array'", name: :onboarding_form_batches_exclusions_check
      t.check_constraint "char_length(request_key) BETWEEN 16 AND 64", name: :onboarding_form_batches_key_check
      t.check_constraint "(status = 'cancelled') = (cancelled_at IS NOT NULL)", name: :onboarding_form_batches_cancelled_check
      t.check_constraint "(status = 'running') = (finished_at IS NULL)", name: :onboarding_form_batches_finished_check
    end

    create_table SENDS do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :onboarding_form_batch_id
      t.string :form_kind, null: false, default: "w4"
      # invite: a new app invite; resend: a fresh link for an open invite;
      # app_request: the worker already has the app, so the email opens the W-4.
      t.string :channel
      # please_complete: no valid election. optional_update: one is in effect.
      # redo_requested: the company asks everyone for a new 2027 form; an
      # employee's current withholding still continues if they don't.
      t.string :wording, null: false
      t.string :status, null: false, default: "queued"
      t.string :email_status
      # message is what anyone may read, clients included. staff_message keeps
      # a refusal's detail (it can name a login and its role) for staff only;
      # reason_code says which kind of refusal it was.
      t.text :message
      t.string :reason_code
      t.text :staff_message
      t.bigint :employee_account_link_id
      # The link's invite_generation this send issued: a cancel revokes only
      # that generation, never a later resend's.
      t.integer :invite_generation
      # A cancel's revoke that the sweep still owes (status revoke_pending):
      # when it's next due, and how many tries failed so far.
      t.integer :revoke_attempts, null: false, default: 0
      t.datetime :revoke_due_at
      t.bigint :sent_by_id, null: false
      t.datetime :sent_at
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_onboarding_form_sends_tenant_key
      t.index %i[company_id employee_id form_kind created_at], name: :idx_onboarding_form_sends_employee
      # Nobody is worked through twice in one batch.
      t.index %i[onboarding_form_batch_id employee_id], unique: true, where: "onboarding_form_batch_id IS NOT NULL",
        name: :idx_onboarding_form_sends_batch_person
      t.index :employee_account_link_id, where: "employee_account_link_id IS NOT NULL", name: :idx_onboarding_form_sends_link
      t.index :sent_by_id, name: :idx_onboarding_form_sends_sent_by
      t.index :revoke_due_at, where: "status = 'revoke_pending'", name: :idx_onboarding_form_sends_revoke_due

      t.check_constraint "form_kind IN ('w4', 'w9')", name: :onboarding_form_sends_kind_check
      t.check_constraint "channel IS NULL OR channel IN ('invite', 'resend', 'app_request')", name: :onboarding_form_sends_channel_check
      t.check_constraint "wording IN ('please_complete', 'optional_update', 'redo_requested', 'exempt_renewal', 'w9_required')", name: :onboarding_form_sends_wording_check
      t.check_constraint "status IN ('queued', 'sent', 'failed', 'skipped', 'cancelled', 'revoke_pending', 'revoked', 'revoke_failed')", name: :onboarding_form_sends_status_check
      t.check_constraint "message IS NULL OR char_length(message) <= 500", name: :onboarding_form_sends_message_check
      t.check_constraint "staff_message IS NULL OR char_length(staff_message) <= 500", name: :onboarding_form_sends_staff_message_check
      t.check_constraint "invite_generation IS NULL OR invite_generation > 0", name: :onboarding_form_sends_invite_generation_check
      t.check_constraint "reason_code IS NULL OR reason_code ~ '^[a-z_]{1,50}$'", name: :onboarding_form_sends_reason_code_check
      # A sent row has a send time and a queued, cancelled or skipped one has
      # none. A revoke can also close an invite whose email never confirmed.
      t.check_constraint "(status <> 'sent' OR sent_at IS NOT NULL) AND (status NOT IN ('queued', 'cancelled', 'skipped') OR sent_at IS NULL)",
        name: :onboarding_form_sends_sent_at_check
      t.check_constraint "revoke_attempts >= 0", name: :onboarding_form_sends_revoke_attempts_check
      t.check_constraint "(status = 'revoke_pending') = (revoke_due_at IS NOT NULL)", name: :onboarding_form_sends_revoke_due_check
    end

    create_table SEARCHES do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.string :form_kind, null: false
      t.string :outcome, null: false, default: "not_found"
      t.text :reason, null: false
      t.bigint :recorded_by_id, null: false
      t.boolean :recorded_by_staff, null: false, default: false
      t.datetime :recorded_at, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_employee_form_searches_tenant_key
      t.index %i[company_id employee_id form_kind recorded_at], name: :idx_employee_form_searches_employee
      t.index :recorded_by_id, name: :idx_employee_form_searches_recorded_by

      t.check_constraint "form_kind IN ('w4', 'w9')", name: :employee_form_searches_kind_check
      t.check_constraint "outcome IN ('not_found')", name: :employee_form_searches_outcome_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: :employee_form_searches_reason_check
    end

    add_foreign_key SETTINGS, :companies, on_delete: :restrict
    add_foreign_key SETTINGS, :users, column: :updated_by_id, on_delete: :restrict

    add_foreign_key BATCHES, :companies, on_delete: :restrict
    add_foreign_key BATCHES, :users, column: :started_by_id, on_delete: :restrict
    add_foreign_key BATCHES, :users, column: :cancelled_by_id, on_delete: :restrict

    add_foreign_key SENDS, :companies, on_delete: :restrict
    add_foreign_key SENDS, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_onboarding_form_sends_employee, on_delete: :restrict
    add_foreign_key SENDS, BATCHES, column: %i[onboarding_form_batch_id company_id], primary_key: %i[id company_id],
      name: :fk_onboarding_form_sends_batch, on_delete: :restrict
    add_foreign_key SENDS, :employee_account_links, column: %i[employee_account_link_id employee_id company_id],
      primary_key: %i[id employee_id company_id], name: :fk_onboarding_form_sends_link, on_delete: :restrict
    add_foreign_key SENDS, :users, column: :sent_by_id, on_delete: :restrict

    add_foreign_key SEARCHES, :companies, on_delete: :restrict
    add_foreign_key SEARCHES, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_employee_form_searches_employee, on_delete: :restrict
    add_foreign_key SEARCHES, :users, column: :recorded_by_id, on_delete: :restrict

    # The same block is in db/integrity.sql, which DatabaseIntegrity checks.
    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_employee_form_search_mutation()
      RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'employee_form_searches are append-only';
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_form_searches_append_only ON employee_form_searches;
      CREATE TRIGGER employee_form_searches_append_only
      BEFORE UPDATE OR DELETE ON employee_form_searches
      FOR EACH ROW EXECUTE FUNCTION prevent_employee_form_search_mutation();
      DROP TRIGGER IF EXISTS employee_form_searches_no_truncate ON employee_form_searches;
      CREATE TRIGGER employee_form_searches_no_truncate BEFORE TRUNCATE ON employee_form_searches
      FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_form_search_mutation();
    SQL

    install_rls_policies
  end

  # The migration's transaction holds these locks through the drops, so a
  # row written concurrently either commits before the check (and refuses the
  # rollback) or waits and fails when the table is gone; none is dropped
  # silently.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    TABLES.each do |table|
      next unless connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})")

      raise ActiveRecord::IrreversibleMigration, "#{table} has rows. Roll back application code instead."
    end

    drop_table SENDS
    drop_table BATCHES
    drop_table SEARCHES
    execute "DROP FUNCTION IF EXISTS prevent_employee_form_search_mutation()"
    drop_table SETTINGS
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end

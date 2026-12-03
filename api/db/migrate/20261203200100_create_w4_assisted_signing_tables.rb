# frozen_string_literal: true

class CreateW4AssistedSigningTables < ActiveRecord::Migration[8.1]
  ID_TYPES = %w[
    guam_driver_license
    guam_id
    us_passport
    passport_card
    military_id
    permanent_resident_card
    employment_authorization_card
    compact_passport_fsm_rmi_palau
    other_government_photo_id
  ].freeze
  END_REASONS = %w[
    cancelled
    signout_failed
    facilitator_session_not_revoked
    handoff_unacknowledged
    idle_timeout
    hard_timeout
    grant_expired
    replaced
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    expand_elections_receipt_method
    extend_w4_ceremony_versions
    extend_cable_connection_tickets
    create_assisted_sessions
    extend_w4_signatures
    install_assisted_session_protections
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Assisted W-4 signing evidence and session history must be retained"
  end

  private

  def expand_elections_receipt_method
    remove_check_constraint :employee_w4_elections, name: :employee_w4_elections_receipt_method_check
    add_check_constraint :employee_w4_elections,
      "receipt_method IS NULL OR receipt_method IN ('employee_esign', 'assisted_esign', 'paper', 'agency_letter', 'system')",
      name: :employee_w4_elections_receipt_method_check,
      validate: false
  end

  def extend_w4_ceremony_versions
    add_column :w4_ceremony_versions, :ceremony_kind, :string, null: false, default: "self_service"
    add_check_constraint :w4_ceremony_versions,
      "ceremony_kind IN ('self_service', 'assisted_in_person')",
      name: :w4_ceremony_kind_check,
      validate: false
    add_index :w4_ceremony_versions, %i[id company_id digest ceremony_kind],
      unique: true,
      name: :idx_w4_ceremony_versions_kind_key
  end

  def extend_cable_connection_tickets
    add_column :cable_connection_tickets, :session_ref_sha256, :string
    add_check_constraint :cable_connection_tickets,
      "session_ref_sha256 IS NULL OR session_ref_sha256 ~ '^[0-9a-f]{64}$'",
      name: :cable_connection_tickets_session_ref_check,
      validate: false
  end

  def create_assisted_sessions
    id_type_sql = ID_TYPES.map { |value| connection.quote(value) }.join(", ")
    end_reason_sql = END_REASONS.map { |value| connection.quote(value) }.join(", ")

    create_table :employee_w4_assisted_sessions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.string :form_kind, null: false, default: "w4"
      t.integer :form_year, null: false
      t.references :assisted_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :assisted_by_role, null: false
      t.string :launch_grant_digest, null: false
      t.datetime :launch_grant_expires_at, null: false
      t.datetime :redemption_attempted_at
      t.datetime :launch_grant_redeemed_at
      t.string :session_token_digest
      t.string :assisted_id_type, null: false
      t.datetime :assisted_id_attested_at, null: false
      t.datetime :manager_step_up_at, null: false
      t.string :manager_auth_level, null: false
      t.text :manager_clerk_session_id
      t.string :manager_session_ref_sha256, null: false
      t.inet :device_ip_address, null: false
      t.text :device_user_agent, null: false
      t.string :status, null: false, default: "pending_handoff"
      t.datetime :started_at, null: false
      t.datetime :handoff_locked_at
      t.datetime :acknowledged_at
      t.datetime :last_activity_at
      t.datetime :idle_expires_at
      t.datetime :expires_at, null: false
      t.datetime :revoked_at
      t.datetime :ended_at
      t.string :end_reason
      t.jsonb :visited_steps, null: false, default: {}
      t.string :reviewed_payload_sha256
      t.string :ssn_last4
      t.string :ssn_fingerprint
      t.integer :ssn_fingerprint_key_version
      t.datetime :ssn_checked_at
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[id company_id employee_id], unique: true, name: :idx_w4_assisted_sessions_same_worker_key
      t.index %i[company_id employee_id]
      t.index :launch_grant_digest, unique: true
      t.index :session_token_digest, unique: true, where: "session_token_digest IS NOT NULL"
      t.index %i[company_id employee_id], unique: true,
        where: "status IN ('pending_handoff', 'active')",
        name: :idx_w4_assisted_sessions_one_open
      t.index %i[assisted_by_user_id manager_session_ref_sha256],
        where: "redemption_attempted_at IS NOT NULL",
        name: :idx_w4_assisted_sessions_facilitator_fence
      t.index %i[assisted_by_user_id redemption_attempted_at],
        where: "redemption_attempted_at IS NOT NULL",
        name: :idx_w4_assisted_sessions_facilitator_fence_at

      t.check_constraint "form_kind = 'w4'", name: :w4_assisted_session_form_kind_check
      t.check_constraint "assisted_by_role IN ('client_manager', 'cornerstone_staff')",
        name: :w4_assisted_session_role_check
      t.check_constraint "assisted_id_type IN (#{id_type_sql})",
        name: :w4_assisted_session_id_type_check
      t.check_constraint "manager_auth_level IN ('second_factor', 'first_factor')",
        name: :w4_assisted_session_auth_level_check
      t.check_constraint <<~SQL.squish, name: :w4_assisted_session_digests_check
        launch_grant_digest ~ '^[0-9a-f]{64}$'
        AND manager_session_ref_sha256 ~ '^[0-9a-f]{64}$'
        AND (session_token_digest IS NULL OR session_token_digest ~ '^[0-9a-f]{64}$')
        AND (reviewed_payload_sha256 IS NULL OR reviewed_payload_sha256 ~ '^[0-9a-f]{64}$')
      SQL
      t.check_constraint <<~SQL.squish, name: :w4_assisted_session_status_check
        (
          status = 'pending_handoff'
          AND launch_grant_redeemed_at IS NULL
          AND session_token_digest IS NULL
          AND reviewed_payload_sha256 IS NULL
          AND handoff_locked_at IS NULL
          AND acknowledged_at IS NULL
          AND revoked_at IS NULL
          AND ended_at IS NULL
          AND end_reason IS NULL
        ) OR (
          status = 'active'
          AND launch_grant_redeemed_at IS NOT NULL
          AND session_token_digest IS NOT NULL
          AND handoff_locked_at IS NOT NULL
          AND (acknowledged_at IS NULL OR acknowledged_at >= handoff_locked_at)
          AND idle_expires_at IS NOT NULL
          AND revoked_at IS NULL
          AND ended_at IS NULL
          AND end_reason IS NULL
        ) OR (
          status = 'completed'
          AND launch_grant_redeemed_at IS NOT NULL
          AND session_token_digest IS NOT NULL
          AND reviewed_payload_sha256 IS NOT NULL
          AND handoff_locked_at IS NOT NULL
          AND acknowledged_at IS NOT NULL
          AND revoked_at IS NOT NULL
          AND ended_at IS NOT NULL
          AND end_reason IS NOT NULL
          AND end_reason = 'signed'
        ) OR (
          status IN ('cancelled', 'expired', 'replaced')
          AND revoked_at IS NOT NULL
          AND ended_at IS NOT NULL
          AND end_reason IS NOT NULL
          AND end_reason IN (#{end_reason_sql})
        )
      SQL
      t.check_constraint <<~SQL.squish, name: :w4_assisted_session_ssn_check
        jsonb_typeof(visited_steps) = 'object'
        AND (
          num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 0
          OR (
            num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 4
            AND ssn_last4 ~ '^[0-9]{4}$'
            AND ssn_fingerprint ~ '^[0-9a-f]{64}$'
            AND ssn_fingerprint_key_version > 0
          )
        )
      SQL
    end

    add_foreign_key :employee_w4_assisted_sessions, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_w4_assisted_sessions_employee, on_delete: :restrict, validate: false
  end

  def extend_w4_signatures
    id_type_sql = ID_TYPES.map { |value| connection.quote(value) }.join(", ")

    change_column_null :employee_w4_signatures, :employee_account_link_id, true
    change_column_null :employee_w4_signatures, :user_id, true
    change_column_null :employee_w4_signatures, :second_factor_verified_at, true

    add_column :employee_w4_signatures, :signing_mode, :string, null: false, default: "self_service"
    add_column :employee_w4_signatures, :assisted_session_id, :bigint
    add_column :employee_w4_signatures, :assisted_by_user_id, :bigint
    add_column :employee_w4_signatures, :assisted_by_role, :string
    add_column :employee_w4_signatures, :assisted_id_type, :string
    add_column :employee_w4_signatures, :assisted_id_attested_at, :datetime
    add_column :employee_w4_signatures, :assisted_handoff_at, :datetime

    add_index :employee_w4_signatures, :assisted_session_id,
      unique: true, where: "assisted_session_id IS NOT NULL",
      name: :idx_w4_signatures_assisted_session
    add_index :employee_w4_signatures, :assisted_by_user_id

    add_foreign_key :employee_w4_signatures, :employee_w4_assisted_sessions,
      column: %i[assisted_session_id company_id employee_id],
      primary_key: %i[id company_id employee_id],
      name: :fk_w4_signatures_assisted_session, on_delete: :restrict, validate: false
    add_foreign_key :employee_w4_signatures, :users,
      column: :assisted_by_user_id,
      name: :fk_w4_signatures_assisted_by_user, on_delete: :restrict, validate: false
    add_foreign_key :employee_w4_signatures, :w4_ceremony_versions,
      column: %i[ceremony_version_id company_id ceremony_digest signing_mode],
      primary_key: %i[id company_id digest ceremony_kind],
      name: :fk_w4_signatures_ceremony_kind, on_delete: :restrict, validate: false

    remove_check_constraint :employee_w4_signatures, name: :w4_signature_auth_check
    add_check_constraint :employee_w4_signatures, <<~SQL.squish, name: :w4_signature_auth_check, validate: false
      (
        signing_mode = 'self_service'
        AND auth_level = 'second_factor'
        AND employee_account_link_id IS NOT NULL
        AND user_id IS NOT NULL
        AND second_factor_verified_at IS NOT NULL
        AND second_factor_verified_at <= signed_at
        AND assisted_session_id IS NULL
        AND assisted_by_user_id IS NULL
        AND assisted_by_role IS NULL
        AND assisted_id_type IS NULL
        AND assisted_id_attested_at IS NULL
        AND assisted_handoff_at IS NULL
      ) OR (
        signing_mode = 'assisted_in_person'
        AND auth_level = 'assisted_in_person_id_check'
        AND employee_account_link_id IS NULL
        AND user_id IS NULL
        AND second_factor_verified_at IS NULL
        AND assisted_session_id IS NOT NULL
        AND assisted_by_user_id IS NOT NULL
        AND assisted_by_role IS NOT NULL
        AND assisted_by_role IN ('client_manager', 'cornerstone_staff')
        AND assisted_id_type IS NOT NULL
        AND assisted_id_type IN (#{id_type_sql})
        AND assisted_id_attested_at IS NOT NULL
        AND assisted_handoff_at IS NOT NULL
        AND assisted_id_attested_at <= assisted_handoff_at
        AND assisted_handoff_at <= signed_at
      )
    SQL
  end

  def install_assisted_session_protections
    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_employee_w4_assisted_session_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Assisted W-4 sessions are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.employee_id, NEW.form_kind, NEW.form_year,
            NEW.assisted_by_user_id, NEW.assisted_by_role, NEW.launch_grant_digest,
            NEW.launch_grant_expires_at, NEW.assisted_id_type, NEW.assisted_id_attested_at,
            NEW.manager_step_up_at, NEW.manager_auth_level, NEW.manager_session_ref_sha256,
            NEW.device_ip_address, NEW.device_user_agent, NEW.started_at, NEW.expires_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.employee_id, OLD.form_kind, OLD.form_year,
            OLD.assisted_by_user_id, OLD.assisted_by_role, OLD.launch_grant_digest,
            OLD.launch_grant_expires_at, OLD.assisted_id_type, OLD.assisted_id_attested_at,
            OLD.manager_step_up_at, OLD.manager_auth_level, OLD.manager_session_ref_sha256,
            OLD.device_ip_address, OLD.device_user_agent, OLD.started_at, OLD.expires_at, OLD.created_at) THEN
          RAISE EXCEPTION 'Assisted W-4 session launch and attestation facts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status IN ('completed', 'cancelled', 'expired', 'replaced') THEN
          RAISE EXCEPTION 'Completed or ended assisted W-4 sessions are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'active' AND (
          NEW.status = 'pending_handoff'
          OR NEW.launch_grant_redeemed_at IS DISTINCT FROM OLD.launch_grant_redeemed_at
          OR NEW.handoff_locked_at IS DISTINCT FROM OLD.handoff_locked_at
          OR NEW.session_token_digest IS DISTINCT FROM OLD.session_token_digest
          OR (OLD.acknowledged_at IS NOT NULL AND NEW.acknowledged_at IS DISTINCT FROM OLD.acknowledged_at)
        ) THEN
          RAISE EXCEPTION 'Active assisted W-4 session handoff credentials cannot revert or change'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_w4_assisted_sessions_lifecycle ON employee_w4_assisted_sessions;
      CREATE TRIGGER employee_w4_assisted_sessions_lifecycle
        BEFORE UPDATE OR DELETE ON employee_w4_assisted_sessions
        FOR EACH ROW EXECUTE FUNCTION protect_employee_w4_assisted_session_lifecycle();

      DROP TRIGGER IF EXISTS employee_w4_assisted_sessions_no_truncate ON employee_w4_assisted_sessions;
      CREATE TRIGGER employee_w4_assisted_sessions_no_truncate
        BEFORE TRUNCATE ON employee_w4_assisted_sessions
        FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_w4_assisted_session_lifecycle();

      CREATE OR REPLACE FUNCTION validate_w4_assisted_signature() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        sess employee_w4_assisted_sessions%ROWTYPE;
      BEGIN
        IF NEW.signing_mode <> 'assisted_in_person' THEN
          RETURN NEW;
        END IF;

        SELECT * INTO sess FROM employee_w4_assisted_sessions
        WHERE id = NEW.assisted_session_id
          AND company_id = NEW.company_id
          AND employee_id = NEW.employee_id;

        IF FOUND AND (
          sess.status IS DISTINCT FROM 'completed'
          OR sess.end_reason IS DISTINCT FROM 'signed'
          OR sess.form_year IS DISTINCT FROM NEW.form_year
          OR sess.assisted_by_user_id IS DISTINCT FROM NEW.assisted_by_user_id
          OR sess.assisted_by_role IS DISTINCT FROM NEW.assisted_by_role
          OR sess.assisted_id_type IS DISTINCT FROM NEW.assisted_id_type
          OR sess.assisted_id_attested_at IS DISTINCT FROM NEW.assisted_id_attested_at
          OR sess.handoff_locked_at IS DISTINCT FROM NEW.assisted_handoff_at
          OR sess.reviewed_payload_sha256 IS DISTINCT FROM NEW.payload_sha256
          OR sess.session_token_digest IS DISTINCT FROM NEW.session_ref_sha256
        ) THEN
          RAISE EXCEPTION 'Assisted W-4 signature does not match its completed session evidence'
            USING ERRCODE = '23514';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS w4_assisted_signature_matches_session ON employee_w4_signatures;
      CREATE TRIGGER w4_assisted_signature_matches_session
        BEFORE INSERT ON employee_w4_signatures
        FOR EACH ROW EXECUTE FUNCTION validate_w4_assisted_signature();
    SQL

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'employee_w4_assisted_sessions', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute "ALTER TABLE employee_w4_assisted_sessions ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE employee_w4_assisted_sessions FORCE ROW LEVEL SECURITY"
  end
end

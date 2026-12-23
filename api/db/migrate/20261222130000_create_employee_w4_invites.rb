# frozen_string_literal: true

# Login-free W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md).
# Additive: one new, empty company-scoped table under the standard company RLS
# policy (EXPECT_RLS 329 -> 330), and nullable columns on existing tables.
#
# - employee_w4_invites: a W-2 employee's one-time emailed W-4 link, the
#   W-9 link's twin (token, link session and code stored only as digests).
# - employee_w4_drafts: a draft belongs to an app link and its user, or to a
#   W-4 link. The two app columns become nullable; a check requires exactly
#   one owner, and every existing row is an app draft.
# - employee_w4_signatures: a self-service signature made on a W-4 link has
#   auth_level 'email_code' and names the link instead of an app link and
#   user. The auth check gains that third shape; existing rows keep theirs.
# - onboarding_form_sends: a send can name the W-4 link it issued (channel
#   'w4_link'). The channel check keeps 20261222120000's 'w9_link' (bulk W-9).
#   A send naming a W-4 link is a W-4 send on channel 'w4_link' with no app
#   link, and a 'w4_link' send never names an app link. Every clause spells
#   out IS NOT NULL, so a NULL channel can't pass by three-valued logic. The
#   column is new, so no existing row names a W-4 link or uses 'w4_link':
#   the check is added NOT VALID and validated below, and the validation
#   would refuse the migration if a row broke it.
# - onboarding_form_settings: the company's choice to send links to workers
#   who don't use the app (on by default).
#
# Constraints are added NOT VALID under a bounded lock timeout and validated
# in the same migration: the tables are small, and VALIDATE takes only a
# SHARE UPDATE EXCLUSIVE lock.
class CreateEmployeeW4Invites < ActiveRecord::Migration[8.1]
  INVITES = :employee_w4_invites
  REVOKE_REASONS = %w[
    reissued cancelled email_changed signed_elsewhere paper_received deactivated terminated reclassified
    recipient_reported app_route
  ].freeze
  DELIVERY_STATUSES = %w[unknown sent captured skipped failed delivered delayed bounced complained].freeze
  PRIOR_CHANNELS = "channel IS NULL OR channel IN ('invite', 'resend', 'app_request')"
  PRIOR_CHANNELS_W9 = "channel IS NULL OR channel IN ('invite', 'resend', 'app_request', 'w9_link')"
  SEND_CHANNELS = <<~SQL.squish
    (channel IS NULL OR channel IN ('invite', 'resend', 'app_request', 'w9_link', 'w4_link'))
    AND (employee_w4_invite_id IS NULL OR (form_kind IS NOT NULL AND form_kind = 'w4' AND channel IS NOT NULL
      AND channel = 'w4_link' AND employee_account_link_id IS NULL))
    AND (channel IS NULL OR channel <> 'w4_link' OR employee_account_link_id IS NULL)
  SQL
  ASSISTED_BLANK = "assisted_session_id IS NULL AND assisted_by_user_id IS NULL AND assisted_by_role IS NULL " \
    "AND assisted_id_type IS NULL AND assisted_id_attested_at IS NULL AND assisted_handoff_at IS NULL"
  ASSISTED_ID_TYPES = %w[
    guam_driver_license guam_id us_passport passport_card military_id permanent_resident_card
    employment_authorization_card compact_passport_fsm_rmi_palau other_government_photo_id
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_invites
    extend_drafts
    extend_signatures
    extend_sends
    add_column :onboarding_form_settings, :w4_link_delivery, :boolean, null: false, default: true
    install_rls_policies
  end

  # Fails while any W-4 link exists: the links are signing evidence.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{INVITES}, employee_w4_drafts, employee_w4_signatures, onboarding_form_sends IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{INVITES})")
      raise ActiveRecord::IrreversibleMigration, "W-4 links must be retained. Roll back the application code instead."
    end

    remove_column :onboarding_form_settings, :w4_link_delivery
    remove_check_constraint :onboarding_form_sends, name: :onboarding_form_sends_channel_check
    # Back to the check before this migration: 20261222120000's, which allows
    # the bulk W-9 channel, or the one before it when that is rolled back too.
    channels = column_exists?(:onboarding_form_sends, :employee_w9_invite_id) ? PRIOR_CHANNELS_W9 : PRIOR_CHANNELS
    add_check_constraint :onboarding_form_sends, channels, name: :onboarding_form_sends_channel_check
    remove_foreign_key :onboarding_form_sends, name: :fk_onboarding_form_sends_w4_invite
    remove_column :onboarding_form_sends, :employee_w4_invite_id

    remove_check_constraint :employee_w4_signatures, name: :w4_signature_auth_check
    add_check_constraint :employee_w4_signatures, "#{app_signature} OR #{assisted_signature}", name: :w4_signature_auth_check
    remove_foreign_key :employee_w4_signatures, name: :fk_w4_signatures_w4_invite
    remove_column :employee_w4_signatures, :employee_w4_invite_id

    remove_check_constraint :employee_w4_drafts, name: :w4_draft_owner_check
    remove_foreign_key :employee_w4_drafts, name: :fk_w4_drafts_w4_invite
    remove_column :employee_w4_drafts, :employee_w4_invite_id
    change_column_null :employee_w4_drafts, :employee_account_link_id, false
    change_column_null :employee_w4_drafts, :user_id, false

    drop_table INVITES
  end

  private

  def create_invites
    create_table INVITES do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :invited_by_id, null: false
      t.string :recipient_email, null: false
      t.string :token_digest, null: false
      t.string :exchange_session_digest
      t.datetime :exchange_session_expires_at
      t.string :otp_digest
      t.datetime :otp_sent_at
      t.datetime :otp_expires_at
      t.integer :otp_attempts, null: false, default: 0
      t.datetime :otp_verified_at
      t.string :otp_session_digest
      t.jsonb :access_events, null: false, default: []
      t.string :status, null: false, default: "pending"
      t.datetime :expires_at, null: false
      t.datetime :completed_at
      t.datetime :revoked_at
      t.string :revoke_reason
      t.bigint :revoked_by_id
      t.string :delivery_status, null: false, default: "unknown"
      t.datetime :delivery_status_at
      t.string :provider_message_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_w4_invites_tenant_key
      t.index %i[id company_id employee_id], unique: true, name: :idx_w4_invites_same_worker_key
      t.index :token_digest, unique: true, name: :idx_w4_invites_token
      t.index :exchange_session_digest, unique: true, where: "exchange_session_digest IS NOT NULL", name: :idx_w4_invites_exchange
      t.index :otp_session_digest, unique: true, where: "otp_session_digest IS NOT NULL", name: :idx_w4_invites_session
      t.index %i[company_id employee_id created_at], name: :idx_w4_invites_employee_created
      t.index :invited_by_id, name: :idx_w4_invites_invited_by
      t.index :revoked_by_id, where: "revoked_by_id IS NOT NULL", name: :idx_w4_invites_revoked_by
      t.index :provider_message_id, unique: true, where: "provider_message_id IS NOT NULL", name: :idx_w4_invites_provider_message

      t.check_constraint "status IN ('pending', 'completed', 'revoked', 'expired')", name: :w4_invites_status_check
      t.check_constraint "token_digest ~ '^[0-9a-f]{64}$'", name: :w4_invites_token_digest_check
      t.check_constraint "exchange_session_digest IS NULL OR exchange_session_digest ~ '^[0-9a-f]{64}$'",
        name: :w4_invites_exchange_digest_check
      t.check_constraint "(exchange_session_digest IS NULL) = (exchange_session_expires_at IS NULL)",
        name: :w4_invites_exchange_expiry_check
      t.check_constraint "otp_digest IS NULL OR otp_digest ~ '^[0-9a-f]{64}$'", name: :w4_invites_otp_digest_check
      t.check_constraint "otp_session_digest IS NULL OR otp_session_digest ~ '^[0-9a-f]{64}$'", name: :w4_invites_session_digest_check
      t.check_constraint "otp_attempts >= 0 AND otp_attempts <= 5", name: :w4_invites_otp_attempts_check
      t.check_constraint "jsonb_typeof(access_events) = 'array'", name: :w4_invites_access_events_check
      t.check_constraint "delivery_status IN (#{quoted(DELIVERY_STATUSES)})", name: :w4_invites_delivery_status_check
      t.check_constraint "(status = 'revoked') = (revoke_reason IS NOT NULL) AND (revoke_reason IS NULL OR revoke_reason IN (#{quoted(REVOKE_REASONS)}))",
        name: :w4_invites_revoke_reason_check
      t.check_constraint "(status = 'completed') = (completed_at IS NOT NULL)", name: :w4_invites_completed_check
    end
    add_foreign_key INVITES, :companies, on_delete: :restrict
    add_foreign_key INVITES, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_w4_invites_employee, on_delete: :restrict
    add_foreign_key INVITES, :users, column: :invited_by_id, on_delete: :restrict
    add_foreign_key INVITES, :users, column: :revoked_by_id, on_delete: :restrict
  end

  def extend_drafts
    add_column :employee_w4_drafts, :employee_w4_invite_id, :bigint
    change_column_null :employee_w4_drafts, :employee_account_link_id, true
    change_column_null :employee_w4_drafts, :user_id, true
    add_index :employee_w4_drafts, :employee_w4_invite_id, unique: true, where: "employee_w4_invite_id IS NOT NULL",
      name: :idx_w4_drafts_w4_invite
    add_foreign_key :employee_w4_drafts, INVITES, column: %i[employee_w4_invite_id company_id employee_id],
      primary_key: %i[id company_id employee_id], name: :fk_w4_drafts_w4_invite, on_delete: :cascade, validate: false
    validate_foreign_key :employee_w4_drafts, name: :fk_w4_drafts_w4_invite
    add_check_constraint :employee_w4_drafts, <<~SQL.squish, name: :w4_draft_owner_check, validate: false
      (employee_account_link_id IS NOT NULL AND user_id IS NOT NULL AND employee_w4_invite_id IS NULL)
      OR (employee_account_link_id IS NULL AND user_id IS NULL AND employee_w4_invite_id IS NOT NULL)
    SQL
    validate_check_constraint :employee_w4_drafts, name: :w4_draft_owner_check
  end

  def extend_signatures
    add_column :employee_w4_signatures, :employee_w4_invite_id, :bigint
    add_index :employee_w4_signatures, :employee_w4_invite_id, unique: true, where: "employee_w4_invite_id IS NOT NULL",
      name: :idx_w4_signatures_w4_invite
    add_foreign_key :employee_w4_signatures, INVITES, column: %i[employee_w4_invite_id company_id employee_id],
      primary_key: %i[id company_id employee_id], name: :fk_w4_signatures_w4_invite, on_delete: :restrict, validate: false
    validate_foreign_key :employee_w4_signatures, name: :fk_w4_signatures_w4_invite
    remove_check_constraint :employee_w4_signatures, name: :w4_signature_auth_check
    add_check_constraint :employee_w4_signatures,
      "(#{app_signature} AND employee_w4_invite_id IS NULL) OR #{link_signature} OR (#{assisted_signature} AND employee_w4_invite_id IS NULL)",
      name: :w4_signature_auth_check, validate: false
    validate_check_constraint :employee_w4_signatures, name: :w4_signature_auth_check
  end

  def extend_sends
    add_column :onboarding_form_sends, :employee_w4_invite_id, :bigint
    add_index :onboarding_form_sends, :employee_w4_invite_id, where: "employee_w4_invite_id IS NOT NULL",
      name: :idx_onboarding_form_sends_w4_invite
    add_foreign_key :onboarding_form_sends, INVITES, column: %i[employee_w4_invite_id company_id employee_id],
      primary_key: %i[id company_id employee_id], name: :fk_onboarding_form_sends_w4_invite, on_delete: :restrict, validate: false
    validate_foreign_key :onboarding_form_sends, name: :fk_onboarding_form_sends_w4_invite
    remove_check_constraint :onboarding_form_sends, name: :onboarding_form_sends_channel_check
    add_check_constraint :onboarding_form_sends, SEND_CHANNELS, name: :onboarding_form_sends_channel_check, validate: false
    validate_check_constraint :onboarding_form_sends, name: :onboarding_form_sends_channel_check
  end

  # The two shapes main already allows (20261203200100).
  def app_signature
    "(signing_mode = 'self_service' AND auth_level = 'second_factor' AND employee_account_link_id IS NOT NULL " \
      "AND user_id IS NOT NULL AND second_factor_verified_at IS NOT NULL AND second_factor_verified_at <= signed_at AND #{ASSISTED_BLANK})"
  end

  def assisted_signature
    "(signing_mode = 'assisted_in_person' AND auth_level = 'assisted_in_person_id_check' AND employee_account_link_id IS NULL " \
      "AND user_id IS NULL AND second_factor_verified_at IS NULL AND assisted_session_id IS NOT NULL AND assisted_by_user_id IS NOT NULL " \
      "AND assisted_by_role IS NOT NULL AND assisted_by_role IN ('client_manager', 'cornerstone_staff') " \
      "AND assisted_id_type IS NOT NULL AND assisted_id_type IN (#{quoted(ASSISTED_ID_TYPES)}) " \
      "AND assisted_id_attested_at IS NOT NULL AND assisted_handoff_at IS NOT NULL " \
      "AND assisted_id_attested_at <= assisted_handoff_at AND assisted_handoff_at <= signed_at)"
  end

  # Signed on a W-4 link: second_factor_verified_at is when the emailed code was verified.
  def link_signature
    "(signing_mode = 'self_service' AND auth_level = 'email_code' AND employee_account_link_id IS NULL AND user_id IS NULL " \
      "AND employee_w4_invite_id IS NOT NULL AND second_factor_verified_at IS NOT NULL AND second_factor_verified_at <= signed_at " \
      "AND #{ASSISTED_BLANK})"
  end

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{INVITES}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{INVITES} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{INVITES} FORCE ROW LEVEL SECURITY"
  end
end

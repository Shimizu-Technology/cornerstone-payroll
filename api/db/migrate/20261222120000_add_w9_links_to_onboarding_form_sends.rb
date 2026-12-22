# frozen_string_literal: true

# Bulk W-9 invites (forms tracker MVP-2). Additive: a W-9 send in a batch
# records the Form W-9 link it created, so a cancel can close exactly that
# link and the tracker can read it; and a keyed digest of the address the
# sender confirmed, so the job never emails an address that changed after the
# sender confirmed it. Neither holds an address or a token.
#
# - employee_w9_invite_id: same company and same worker as the send (a
#   composite key on employee_w9_invites' existing unique index).
# - recipient_email_digest: HMAC-SHA256 hex of the confirmed address.
# - channel 'w9_link' for a W-9 send. A W-4 send never names a W-9 link and
#   a W-9 send never names an app link.
#
# New constraints on the existing table are added NOT VALID, then validated,
# so the add takes only a brief lock and the scan runs under a weaker one.
class AddW9LinksToOnboardingFormSends < ActiveRecord::Migration[8.1]
  SENDS = :onboarding_form_sends
  OLD_CHANNELS = "channel IS NULL OR channel IN ('invite', 'resend', 'app_request')"
  NEW_CHANNELS = "channel IS NULL OR channel IN ('invite', 'resend', 'app_request', 'w9_link')"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column SENDS, :employee_w9_invite_id, :bigint
    add_column SENDS, :recipient_email_digest, :string
    add_index SENDS, :employee_w9_invite_id, where: "employee_w9_invite_id IS NOT NULL",
      name: :idx_onboarding_form_sends_w9_invite
    remove_check_constraint SENDS, OLD_CHANNELS, name: :onboarding_form_sends_channel_check
    add_check_constraint SENDS, NEW_CHANNELS, name: :onboarding_form_sends_channel_check, validate: false
    add_check_constraint SENDS,
      "(form_kind = 'w9' AND employee_account_link_id IS NULL AND (channel IS NULL OR channel = 'w9_link')) OR " \
      "(form_kind = 'w4' AND employee_w9_invite_id IS NULL AND recipient_email_digest IS NULL AND (channel IS NULL OR channel <> 'w9_link'))",
      name: :onboarding_form_sends_kind_link_check, validate: false
    add_check_constraint SENDS, "recipient_email_digest IS NULL OR recipient_email_digest ~ '^[0-9a-f]{64}$'",
      name: :onboarding_form_sends_email_digest_check, validate: false
    %i[onboarding_form_sends_channel_check onboarding_form_sends_kind_link_check onboarding_form_sends_email_digest_check].each do |name|
      validate_check_constraint SENDS, name: name
    end

    # The foreign key last: its validation takes a lock on employee_w9_invites
    # too, so it comes after this table's own checks are settled.
    add_foreign_key SENDS, :employee_w9_invites, column: %i[employee_w9_invite_id company_id employee_id],
      primary_key: %i[id company_id employee_id], name: :fk_onboarding_form_sends_w9_invite, on_delete: :restrict,
      validate: false
    validate_foreign_key SENDS, name: :fk_onboarding_form_sends_w9_invite
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE #{SENDS} IN ACCESS EXCLUSIVE MODE"
    # Under forced row-level security the check below would see no tenant's
    # rows and let the rollback through. The migration role reads them all.
    execute "SET LOCAL row_security = off"
    if select_value("SELECT EXISTS (SELECT 1 FROM #{SENDS} WHERE form_kind = 'w9' OR channel = 'w9_link')")
      raise ActiveRecord::IrreversibleMigration, "onboarding_form_sends has W-9 sends"
    end

    remove_check_constraint SENDS, name: :onboarding_form_sends_email_digest_check
    remove_check_constraint SENDS, name: :onboarding_form_sends_kind_link_check
    remove_check_constraint SENDS, name: :onboarding_form_sends_channel_check
    add_check_constraint SENDS, OLD_CHANNELS, name: :onboarding_form_sends_channel_check
    remove_foreign_key SENDS, name: :fk_onboarding_form_sends_w9_invite
    remove_index SENDS, name: :idx_onboarding_form_sends_w9_invite
    remove_column SENDS, :recipient_email_digest
    remove_column SENDS, :employee_w9_invite_id
  end
end

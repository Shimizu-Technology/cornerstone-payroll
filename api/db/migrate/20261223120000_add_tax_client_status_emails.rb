# frozen_string_literal: true

# Automatic client status emails (Tax Practice). A stage the firm marks
# notify_client emails the client when a return enters it. The notice is a
# tax_practice_notifications row (kind return_update, channel email) that
# waits until deliver_after, so a quick second move sends only the latest
# notice, and is then sent by TaxStageNoticeDeliveryJob.
#
# - tax_practice_notifications gains a skipped status with its reason,
#   deliver_after, a retry count and time, and a dedupe_key so one stage
#   entry is never emailed twice. A skipped email may have no address (the
#   client had none on file).
# - tax_returns gains client_emails_off: "Don't email this client" for one
#   return. The client-wide switch is tax_clients.notification_preference.
# - tax_practice_settings gains firm_hours, shown with the office phone when
#   the client has no portal to link to.
#
# No new table: every column sits on an existing RLS-protected Tax table.
class AddTaxClientStatusEmails < ActiveRecord::Migration[8.1]
  def up
    change_table :tax_practice_notifications, bulk: true do |t|
      t.timestamptz :deliver_after
      t.integer :attempts, null: false, default: 0
      t.timestamptz :next_attempt_at
      t.string :skip_reason
      t.timestamptz :skipped_at
      t.string :dedupe_key
    end
    remove_check_constraint :tax_practice_notifications, name: "tax_practice_notifications_status_check"
    add_check_constraint :tax_practice_notifications,
      "status IN ('pending', 'sent', 'failed', 'read', 'dismissed', 'skipped')", name: "tax_practice_notifications_status_check"
    remove_check_constraint :tax_practice_notifications, name: "tax_practice_notifications_email_recipient"
    add_check_constraint :tax_practice_notifications,
      "channel <> 'email' OR recipient_email IS NOT NULL OR status = 'skipped'", name: "tax_practice_notifications_email_recipient"
    add_check_constraint :tax_practice_notifications, "status <> 'skipped' OR (skipped_at IS NOT NULL AND skip_reason IS NOT NULL)",
      name: "tax_practice_notifications_skipped"
    add_check_constraint :tax_practice_notifications, "skip_reason IS NULL OR skip_reason ~ '^[a-z][a-z0-9_]{0,59}$'",
      name: "tax_practice_notifications_skip_reason_check"
    add_check_constraint :tax_practice_notifications, "attempts BETWEEN 0 AND 100",
      name: "tax_practice_notifications_attempts_check"
    add_check_constraint :tax_practice_notifications,
      "dedupe_key IS NULL OR char_length(dedupe_key) BETWEEN 1 AND 120", name: "tax_practice_notifications_dedupe_key_length"
    add_index :tax_practice_notifications, %i[organization_id dedupe_key], unique: true, where: "dedupe_key IS NOT NULL",
      name: "idx_tax_practice_notifications_dedupe"
    add_index :tax_practice_notifications, %i[deliver_after id], where: "status = 'pending' AND deliver_after IS NOT NULL",
      name: "idx_tax_practice_notifications_due"

    add_column :tax_returns, :client_emails_off, :boolean, null: false, default: false

    add_column :tax_practice_settings, :firm_hours, :string
    add_check_constraint :tax_practice_settings, "firm_hours IS NULL OR char_length(firm_hours) <= 200",
      name: "tax_practice_settings_firm_hours_length"
  end

  def down
    remove_check_constraint :tax_practice_settings, name: "tax_practice_settings_firm_hours_length"
    remove_column :tax_practice_settings, :firm_hours
    remove_column :tax_returns, :client_emails_off

    execute "DELETE FROM tax_practice_notifications WHERE status = 'skipped'"
    remove_index :tax_practice_notifications, name: "idx_tax_practice_notifications_due"
    remove_index :tax_practice_notifications, name: "idx_tax_practice_notifications_dedupe"
    %w[dedupe_key_length attempts_check skip_reason_check skipped email_recipient status_check].each do |suffix|
      remove_check_constraint :tax_practice_notifications, name: "tax_practice_notifications_#{suffix}"
    end
    add_check_constraint :tax_practice_notifications, "status IN ('pending', 'sent', 'failed', 'read', 'dismissed')",
      name: "tax_practice_notifications_status_check"
    add_check_constraint :tax_practice_notifications, "channel <> 'email' OR recipient_email IS NOT NULL",
      name: "tax_practice_notifications_email_recipient"
    change_table :tax_practice_notifications, bulk: true do |t|
      t.remove :deliver_after, :attempts, :next_attempt_at, :skip_reason, :skipped_at, :dedupe_key
    end
  end
end

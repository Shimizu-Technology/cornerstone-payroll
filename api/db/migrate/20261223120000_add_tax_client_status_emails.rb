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
# Each step takes its lock with a 5 second timeout; checks are added NOT
# VALID and validated separately, and indexes are built concurrently, so a
# busy table is never blocked for long. down refuses while any skipped
# notice exists rather than deleting that history.
class AddTaxClientStatusEmails < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  NOTICES = :tax_practice_notifications
  STATUS_CHECK = "tax_practice_notifications_status_check"
  RECIPIENT_CHECK = "tax_practice_notifications_email_recipient"
  WIDE_STATUSES = "status IN ('pending', 'sent', 'failed', 'read', 'dismissed', 'skipped')"
  NARROW_STATUSES = "status IN ('pending', 'sent', 'failed', 'read', 'dismissed')"
  WIDE_RECIPIENT = "channel <> 'email' OR recipient_email IS NOT NULL OR status = 'skipped'"
  NARROW_RECIPIENT = "channel <> 'email' OR recipient_email IS NOT NULL"
  NEW_CHECKS = {
    "tax_practice_notifications_skipped" => "status <> 'skipped' OR (skipped_at IS NOT NULL AND skip_reason IS NOT NULL)",
    "tax_practice_notifications_skip_reason_check" => "skip_reason IS NULL OR skip_reason ~ '^[a-z][a-z0-9_]{0,59}$'",
    "tax_practice_notifications_attempts_check" => "attempts BETWEEN 0 AND 100",
    "tax_practice_notifications_dedupe_key_length" => "dedupe_key IS NULL OR char_length(dedupe_key) BETWEEN 1 AND 120"
  }.freeze
  HOURS_CHECK = "tax_practice_settings_firm_hours_length"
  DEDUPE_INDEX = "idx_tax_practice_notifications_dedupe"
  DUE_INDEX = "idx_tax_practice_notifications_due"
  REFUSAL = "Cannot remove client status emails while skipped notices exist; they are the return's email history."

  def up
    in_tax_scope("Add client status emails (migration up)") do
      locked_step do
        add_column NOTICES, :deliver_after, :timestamptz unless column_exists?(NOTICES, :deliver_after)
        add_column NOTICES, :attempts, :integer, null: false, default: 0 unless column_exists?(NOTICES, :attempts)
        add_column NOTICES, :next_attempt_at, :timestamptz unless column_exists?(NOTICES, :next_attempt_at)
        add_column NOTICES, :skip_reason, :string unless column_exists?(NOTICES, :skip_reason)
        add_column NOTICES, :skipped_at, :timestamptz unless column_exists?(NOTICES, :skipped_at)
        add_column NOTICES, :dedupe_key, :string unless column_exists?(NOTICES, :dedupe_key)
      end
      replace_check(NOTICES, STATUS_CHECK, WIDE_STATUSES, includes: "skipped")
      replace_check(NOTICES, RECIPIENT_CHECK, WIDE_RECIPIENT, includes: "skipped")
      NEW_CHECKS.each do |name, expression|
        locked_step { add_check_constraint NOTICES, expression, name: name, validate: false unless check_exists?(NOTICES, name) }
        locked_step { validate_check_constraint NOTICES, name: name unless validated?(NOTICES, name) }
      end
      drop_invalid_index(DEDUPE_INDEX)
      add_index NOTICES, %i[organization_id dedupe_key], unique: true, where: "dedupe_key IS NOT NULL",
        name: DEDUPE_INDEX, algorithm: :concurrently, if_not_exists: true
      drop_invalid_index(DUE_INDEX)
      add_index NOTICES, %i[deliver_after id], where: "status = 'pending' AND deliver_after IS NOT NULL",
        name: DUE_INDEX, algorithm: :concurrently, if_not_exists: true

      # One table per step, so no step ever holds both locks.
      locked_step do
        add_column :tax_returns, :client_emails_off, :boolean, null: false, default: false unless column_exists?(:tax_returns, :client_emails_off)
      end
      locked_step { add_column :tax_practice_settings, :firm_hours, :string unless column_exists?(:tax_practice_settings, :firm_hours) }
      locked_step do
        unless check_exists?(:tax_practice_settings, HOURS_CHECK)
          add_check_constraint :tax_practice_settings, "firm_hours IS NULL OR char_length(firm_hours) <= 200",
            name: HOURS_CHECK, validate: false
        end
      end
      locked_step { validate_check_constraint :tax_practice_settings, name: HOURS_CHECK unless validated?(:tax_practice_settings, HOURS_CHECK) }
    end
  end

  # Notifications first: the locked skipped-notice check and the narrowed
  # checks come before anything is dropped, so a refusal leaves the whole
  # feature in place. Then one table per step.
  def down
    in_tax_scope("Remove client status emails (migration down)") do
      refuse_while_skipped_notices_exist!
      tax_rows_step do
        # Under the table lock, so no skipped notice can appear between the check and the narrowing.
        execute "LOCK TABLE #{NOTICES} IN SHARE ROW EXCLUSIVE MODE"
        raise ActiveRecord::IrreversibleMigration, REFUSAL if any_skipped_notices?

        NEW_CHECKS.each_key { |name| remove_check_constraint NOTICES, name: name if check_exists?(NOTICES, name) }
        [ [ STATUS_CHECK, NARROW_STATUSES ], [ RECIPIENT_CHECK, NARROW_RECIPIENT ] ].each do |name, expression|
          next unless check_definition(NOTICES, name).nil? || check_definition(NOTICES, name).include?("skipped")

          remove_check_constraint NOTICES, name: name if check_exists?(NOTICES, name)
          add_check_constraint NOTICES, expression, name: name, validate: false
        end
      end
      # Validation scans every row, so it runs in the Tax system scope too.
      tax_rows_step do
        [ STATUS_CHECK, RECIPIENT_CHECK ].each { |name| validate_check_constraint NOTICES, name: name unless validated?(NOTICES, name) }
      end
      remove_index NOTICES, name: DUE_INDEX, algorithm: :concurrently, if_exists: true
      remove_index NOTICES, name: DEDUPE_INDEX, algorithm: :concurrently, if_exists: true
      locked_step do
        %i[deliver_after attempts next_attempt_at skip_reason skipped_at dedupe_key].each do |column|
          remove_column NOTICES, column if column_exists?(NOTICES, column)
        end
      end
      locked_step do
        remove_check_constraint :tax_practice_settings, name: HOURS_CHECK if check_exists?(:tax_practice_settings, HOURS_CHECK)
        remove_column :tax_practice_settings, :firm_hours if column_exists?(:tax_practice_settings, :firm_hours)
      end
      locked_step { remove_column :tax_returns, :client_emails_off if column_exists?(:tax_returns, :client_emails_off) }
    end
  end

  private

  # DDL steps read no rows, so row security is off for them. A step that
  # reads rows sets the Tax system scope for its own transaction, because
  # the Tax tables force row-level security and Payroll's system mode does
  # not open them.
  def locked_step(tax_rows: false)
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      # Set either way, so a step never inherits the setting of the one before.
      execute "SET LOCAL row_security = #{tax_rows ? 'on' : 'off'}"
      if tax_rows
        execute "SELECT set_config('app.rls_mode', 'tax_system', true), set_config('app.tax_scope', 'system', true)"
      end
      yield
    end
  end

  # Swaps a check for a wider one, NOT VALID first, then validates it.
  def replace_check(table, name, expression, includes:)
    locked_step do
      unless check_definition(table, name)&.include?(includes)
        remove_check_constraint table, name: name if check_exists?(table, name)
        add_check_constraint table, expression, name: name, validate: false
      end
    end
    locked_step { validate_check_constraint table, name: name unless validated?(table, name) }
  end

  # With the RLS context guard on, every statement on a Tax table (DDL
  # included) must run in a Tax scope, so the whole migration runs in one
  # audited Tax system scope. Its settings are session-level, so the
  # concurrent index steps still run outside a transaction. With the guard
  # off (db:safe_prepare) there is no scope, and tax_rows_step sets the Tax
  # system settings for its own transaction instead.
  def in_tax_scope(reason, &)
    return yield unless RlsContextGuard.enabled?

    TenantScope.as_tax_system(reason: reason, actor: self.class.name, action: "migration_#{version}", &)
  end

  # A step that reads Tax rows (the table forces row-level security).
  def tax_rows_step(&)
    locked_step(tax_rows: true, &)
  end

  def refuse_while_skipped_notices_exist!
    found = tax_rows_step { any_skipped_notices? }
    raise ActiveRecord::IrreversibleMigration, REFUSAL if found
  end

  def any_skipped_notices?
    column_exists?(NOTICES, :skip_reason) &&
      connection.select_value("SELECT EXISTS (SELECT 1 FROM #{NOTICES} WHERE status = 'skipped')") == true
  end

  # A concurrent build that was interrupted leaves an invalid index behind;
  # drop it so the rerun builds it again.
  def drop_invalid_index(name)
    invalid = connection.select_value(<<~SQL.squish)
      SELECT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname = #{connection.quote(name)} AND NOT i.indisvalid)
    SQL
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{connection.quote_table_name(name)}" if invalid
  end

  def check_exists?(table, name)
    !check_definition(table, name).nil?
  end

  def check_definition(table, name)
    connection.select_value(<<~SQL.squish)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = '#{table}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end

  def validated?(table, name)
    connection.select_value(<<~SQL.squish) == true
      SELECT convalidated FROM pg_constraint WHERE conrelid = '#{table}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end
end

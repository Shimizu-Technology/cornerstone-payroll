# frozen_string_literal: true

# The written confirmation owed to an employee who withdraws an electronic
# delivery consent (26 CFR 31.6051-1(j)(3)(v)(B); the final W-2GU consent
# promises it by email). Tracked on the consent row itself: the withdrawal
# sets status "pending" and snapshots the verified recipient in its own
# transaction, so a queue outage can't lose the email, and a consent is
# withdrawn only once, so one row is one email. A consent replaced by a
# newer disclosure keeps status NULL (no email).
#
# delivery_consents already holds rows, so the checks are added NOT VALID
# and validated separately, and the index is built concurrently. That runs
# outside a transaction, so every step can be repeated after an interruption.
class AddWithdrawalConfirmationToDeliveryConsents < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = "5s"
  STATUSES = %w[pending sent skipped failed].freeze
  STATUS_CHECK = "delivery_consents_withdrawal_confirmation_status_check"
  ATTEMPTS_CHECK = "delivery_consents_withdrawal_confirmation_attempts_check"
  UNSENT_INDEX = "idx_delivery_consents_withdrawal_confirmation_unsent"
  COLUMNS = [
    [ :withdrawal_confirmation_status, :string, { limit: 20 } ],
    [ :withdrawal_confirmation_skip_reason, :string, { limit: 40 } ],
    [ :withdrawal_confirmation_recipient_email, :string, {} ],
    [ :withdrawal_confirmation_attempts, :integer, { null: false, default: 0 } ],
    [ :withdrawal_confirmation_sent_at, :datetime, {} ]
  ].freeze

  def up
    with_session_lock_timeout do
      COLUMNS.each { |name, type, options| add_column :delivery_consents, name, type, **options, if_not_exists: true }
      add_validated_check_constraint STATUS_CHECK,
        "withdrawal_confirmation_status IS NULL OR withdrawal_confirmation_status IN (#{STATUSES.map { |status| "'#{status}'" }.join(', ')})"
      add_validated_check_constraint ATTEMPTS_CHECK, "withdrawal_confirmation_attempts >= 0"

      # An interrupted concurrent build leaves an invalid index; rebuild it.
      remove_index :delivery_consents, name: UNSENT_INDEX, algorithm: :concurrently, if_exists: true if invalid_index?(UNSENT_INDEX)
      add_index :delivery_consents, %i[withdrawal_confirmation_status updated_at],
        where: "withdrawal_confirmation_status IN ('pending', 'failed')", name: UNSENT_INDEX,
        algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    with_session_lock_timeout do
      remove_index :delivery_consents, name: UNSENT_INDEX, algorithm: :concurrently, if_exists: true
      remove_check_constraint :delivery_consents, name: ATTEMPTS_CHECK, if_exists: true
      remove_check_constraint :delivery_consents, name: STATUS_CHECK, if_exists: true
      COLUMNS.reverse_each { |name, _type, _options| remove_column :delivery_consents, name, if_exists: true }
    end
  end

  private

  # CONCURRENTLY runs outside a transaction, so SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  # Adds the check NOT VALID, then validates it, skipping whichever step a
  # rerun after a partial failure already did. The lookup is by name only:
  # check_constraint_exists?(validate: false) misses a validated constraint,
  # so `if_not_exists: true` would re-add it and raise PG::DuplicateObject.
  def add_validated_check_constraint(name, expression)
    unless check_constraint_exists?(:delivery_consents, name: name)
      add_check_constraint :delivery_consents, expression, name: name, validate: false
    end
    validate_check_constraint :delivery_consents, name: name unless check_constraint_validated?(name)
  end

  def check_constraint_validated?(name)
    select_value(<<~SQL) == true
      SELECT convalidated
      FROM pg_constraint
      WHERE conrelid = 'delivery_consents'::regclass AND conname = #{connection.quote(name)}
    SQL
  end

  def invalid_index?(name)
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(name.to_s)}
        AND NOT i.indisvalid
    SQL
  end
end

# frozen_string_literal: true

# #1420, slice 1a. An opened W-9 link trades its token for a short link
# session, and a closed link records why it closed. revoke_reason is optional
# here: the email-change path writes it in slice 1b, which also adds the
# constraint that requires it on every revoked invite.
class AddLinkSessionsToEmployeeW9Invites < ActiveRecord::Migration[8.1]
  TABLE = :employee_w9_invites
  REASONS = %w[
    reissued cancelled email_changed signed_elsewhere paper_received
    deactivated terminated reclassified recipient_reported
  ].freeze
  CHECKS = {
    w9_invites_exchange_digest_check: "exchange_session_digest IS NULL OR exchange_session_digest ~ '^[0-9a-f]{64}$'",
    w9_invites_exchange_expiry_check: "(exchange_session_digest IS NULL) = (exchange_session_expires_at IS NULL)",
    w9_invites_revoke_reason_check:
      "revoke_reason IS NULL OR (status = 'revoked' AND revoke_reason IN (#{REASONS.map { |reason| "'#{reason}'" }.join(', ')}))"
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    change_table TABLE, bulk: true do |t|
      t.string :exchange_session_digest
      t.datetime :exchange_session_expires_at
      t.string :revoke_reason
      t.bigint :revoked_by_id
    end
    add_index TABLE, :exchange_session_digest, unique: true, where: "exchange_session_digest IS NOT NULL"
    add_index TABLE, :revoked_by_id
    CHECKS.each do |name, sql|
      add_check_constraint TABLE, sql, name: name, validate: false
      validate_check_constraint TABLE, name: name
    end
    # Last, because adding it blocks writes to users until this commits.
    add_foreign_key TABLE, :users, column: :revoked_by_id, on_delete: :restrict, validate: false
    validate_foreign_key TABLE, column: :revoked_by_id
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    CHECKS.each_key { |name| remove_check_constraint TABLE, name: name }
    remove_foreign_key TABLE, column: :revoked_by_id
    change_table TABLE, bulk: true do |t|
      t.remove :exchange_session_digest, :exchange_session_expires_at, :revoke_reason, :revoked_by_id
    end
  end
end

# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# PIN-only lookup (p1.08 B2, spec 6.2 and 8.1 M2a). The PIN verifier is salted
# scrypt, so sign-in finds a PIN by its keyed HMAC digest instead; the key
# version lets old and new PINs work side by side during a key rotation.
class AddPinLookupDigestToKioskCredentials < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_worker_credentials

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column TABLE, :pin_lookup_digest, :string
    add_column TABLE, :pin_lookup_key_version, :integer, limit: 2

    # Explicit IS NOT NULLs: a NULL comparison would let a malformed digest or
    # a version without a digest (or the reverse) pass the check.
    add_check_constraint TABLE, <<~SQL.squish, name: :tk_kiosk_creds_lookup_digest_check
      pin_lookup_digest IS NULL OR (pin_lookup_digest IS NOT NULL AND pin_lookup_digest ~ '^[0-9a-f]{64}$')
    SQL
    add_check_constraint TABLE, <<~SQL.squish, name: :tk_kiosk_creds_lookup_version_check
      (pin_lookup_digest IS NULL AND pin_lookup_key_version IS NULL) OR
      (pin_lookup_digest IS NOT NULL AND pin_lookup_key_version IS NOT NULL)
    SQL
    add_check_constraint TABLE, <<~SQL.squish, name: :tk_kiosk_creds_lookup_version_min_check
      pin_lookup_key_version IS NULL OR (pin_lookup_key_version IS NOT NULL AND pin_lookup_key_version >= 1)
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    remove_check_constraint TABLE, name: :tk_kiosk_creds_lookup_version_min_check
    remove_check_constraint TABLE, name: :tk_kiosk_creds_lookup_version_check
    remove_check_constraint TABLE, name: :tk_kiosk_creds_lookup_digest_check
    remove_column TABLE, :pin_lookup_key_version
    remove_column TABLE, :pin_lookup_digest
  end
end

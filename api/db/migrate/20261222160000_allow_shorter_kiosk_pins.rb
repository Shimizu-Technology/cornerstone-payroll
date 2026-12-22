# frozen_string_literal: true

# Kiosk PINs from 4 digits (Leon, Dec 22). timekeeping_kiosk_settings.pin_length
# becomes the company's shortest allowed PIN-only PIN: 4, 5 or 6 (default 6,
# so no company changes). Each credential records how many digits its PIN-only
# PIN has, so the time clock knows whether every PIN is exactly 6 and staff
# see how many PINs are shorter than the company's minimum. A null pin_digits
# with a lookup digest means a 6-digit PIN from before this column: until now
# every PIN-only PIN was 6 digits (KioskPinLookup).
#
# The CHECKs are added NOT VALID and then validated, so each takes only a brief
# lock. Down puts every company back to 6 before restoring the old CHECK:
# shorter PINs already handed out keep their verifiers, but the code before
# this migration only accepts 6 digits in PIN only.
class AllowShorterKioskPins < ActiveRecord::Migration[8.1]
  SETTINGS = :timekeeping_kiosk_settings
  CREDENTIALS = :timekeeping_kiosk_worker_credentials
  LENGTH_CHECK = "tk_kiosk_settings_pin_length_check"
  DIGITS_CHECK = "tk_kiosk_credentials_pin_digits_check"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    remove_check_constraint SETTINGS, name: LENGTH_CHECK
    add_check_constraint SETTINGS, "pin_length BETWEEN 4 AND 6", name: LENGTH_CHECK, validate: false
    validate_check_constraint SETTINGS, name: LENGTH_CHECK

    add_column CREDENTIALS, :pin_digits, :integer, limit: 2
    add_check_constraint CREDENTIALS, "pin_digits IS NULL OR pin_digits BETWEEN 4 AND 8", name: DIGITS_CHECK, validate: false
    validate_check_constraint CREDENTIALS, name: DIGITS_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"

    remove_check_constraint CREDENTIALS, name: DIGITS_CHECK
    remove_column CREDENTIALS, :pin_digits

    remove_check_constraint SETTINGS, name: LENGTH_CHECK
    execute "UPDATE timekeeping_kiosk_settings SET pin_length = 6 WHERE pin_length <> 6"
    add_check_constraint SETTINGS, "pin_length = 6", name: LENGTH_CHECK
  end
end

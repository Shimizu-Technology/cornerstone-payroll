# AIRE kiosk PIN carry-over

Leon decided on Dec 22, 2026 that AIRE workers keep their kiosk PINs when AIRE moves to Payroll's time clock. This runbook covers the one-time export from AIRE, the import into Payroll, the migration window, and the cleanup afterwards.

Code: `api/app/services/timekeeping/kiosk_legacy_pins.rb`, the sign-in path in `Timekeeping::Kiosk#start_worker_session!`, the table `timekeeping_kiosk_legacy_pins`, and `api/lib/tasks/kiosk_legacy_pins.rake`.

## How it works

AIRE stores each worker's PIN twice:

- `users.kiosk_pin_digest`: bcrypt (`has_secure_password :kiosk_pin`).
- `users.kiosk_pin_lookup_hash`: `OpenSSL::HMAC.hexdigest("SHA256", secret_key_base, pin)`, with no company prefix.

Payroll stores a copy of both per company and worker, with an expiry. When a typed PIN matches no Payroll credential, Payroll computes the AIRE lookup hash with AIRE's key, finds the row, and checks the bcrypt digest. If it matches, the worker is signed in. In the same transaction, the same PIN becomes a normal Payroll credential (scrypt plus Payroll's own lookup) and the AIRE row is deleted. Later sign-ins use the Payroll credential only.

- **Lockout:** Payroll's lockout applies to every attempt, AIRE or not: the short wait after 3 misses, the device and company budgets. While the keypad takes 4 to 8 digits, the budgets are tighter because a 4-digit PIN is easier to guess: a tablet pauses after 10 misses in an hour (instead of 20) and needs a manager after 30 in a day (instead of 60); the company pauses after 20 in an hour (instead of 40) and needs a manager after 30 in a day (instead of 100). Every pause emails the kiosk admins, not only company and manager-only ones.
- **Length:** AIRE PINs are 4 to 8 digits. While any AIRE PIN can still sign in, or an active worker still uses a carried-over PIN that isn't 6 digits, the PIN-only keypad accepts 4 to 8 digits and waits for Continue or Enter. Otherwise it stays at 6. A 6-digit AIRE PIN moves like any other but doesn't hold the keypad open. New Payroll PINs are still 6 digits.
- **Who it covers:** a worker can use their AIRE PIN only if they are active, assigned to the time clock's site, and have no Payroll PIN yet. A disabled credential stays disabled. Giving the worker a Payroll PIN in any way (staff, supervisor, employee app, Give PINs) deletes their AIRE row. Give PINs leaves out workers whose AIRE PIN is waiting.
- **PIN only:** the AIRE path works in PIN-only mode only. Worker number + PIN mode ignores the rows.
- **Seats:** a waiting AIRE PIN holds its worker's PIN-only seat.

## The key

The key is AIRE's `secret_key_base`. Payroll reads it only from the environment variable `AIRE_LEGACY_PIN_LOOKUP_KEY`, in one place: `Timekeeping::KioskLegacyPins.raw_key` (`api/app/services/timekeeping/kiosk_legacy_pins.rb`). It is used for nothing except computing the AIRE lookup hash. It is never logged, returned, or stored.

If the variable is unset, shorter than 32 characters, or has spaces or a newline around it, every AIRE path is inert: no AIRE lookup, no 4-to-8-digit keypad, no collision check against AIRE PINs. The rows stay stored until someone expires them.

Set it on the Payroll API service (Render) as a secret environment variable. Never put it in chat, a ticket, a file in the repo, or a shell history. Leon approved giving Payroll this key for this migration only.

## Steps

### 1. Export from AIRE (read only)

Run this as a read-only query against AIRE's production database, with a read-only role or in a `BEGIN READ ONLY` transaction. Write the result straight to a file on an encrypted disk. Don't paste it anywhere. Set `umask 077` in the shell first, so the file is readable only by you:

```bash
umask 077
```

```sql
BEGIN TRANSACTION READ ONLY;
\copy (
  SELECT id AS aire_user_id, kiosk_pin_digest, kiosk_pin_lookup_hash
  FROM users
  WHERE is_active
    AND kiosk_enabled
    AND time_tracking_enabled
    AND kiosk_pin_digest IS NOT NULL
    AND kiosk_pin_lookup_hash IS NOT NULL
  ORDER BY id
) TO 'aire_kiosk_pins.csv' WITH (FORMAT csv, HEADER true);
COMMIT;
```

Check the row count only (`wc -l`, minus the header). Expect about 30. Don't open or print the file.

### 2. Confirm the mappings

Each AIRE user must already map to a Payroll employee in `time_tracking_employee_mappings` under the company's AIRE source. The import matches only through those mappings and reports counts for unmapped, inactive, and already-moved workers.

### 3. Set the key

Set `AIRE_LEGACY_PIN_LOOKUP_KEY` on the Payroll API service and restart it. Confirm with `kiosk_legacy_pins:status`, which prints `key_configured`.

### 4. Import

A dry run comes first. It prints counts and line numbers only.

```bash
COMPANY_ID=<aire company id> FILE=/secure/path/aire_kiosk_pins.csv ACTOR_USER_ID=<admin user id> \
  EXPIRES_AT=2027-02-15T00:00:00+10:00 bin/rails kiosk_legacy_pins:import
```

If the counts look right, run it again with `APPLY=true`. `EXPIRES_AT` must be in the future and at most 120 days out. Pass `SOURCE_ID` if the company has two AIRE sources. `ACTOR_USER_ID` must be an active user who can access the company; the import and every moved credential are recorded under them. A second import replaces the stored rows. Workers who already have a Payroll PIN are skipped.

When the import says workers already have a Payroll PIN, see Collisions below.

Then delete the export file securely.

### 5. During the window

Site kiosks → Workers shows "AIRE PINs not yet moved: N", each waiting worker's status, how many workers still sign in with a moved PIN that isn't 6 digits, and, in red, any worker whose AIRE PIN was turned off by a collision (see Collisions). Workers who never use the time clock can set a PIN in the employee app, or staff can give them one. Either way, their AIRE row is deleted.

`bin/rails kiosk_legacy_pins:status COMPANY_ID=<id>` prints the same counts (`waiting_count`, `stored_count`, `short_pin_count`, `conflict_employee_ids`).

### 6. After the window

1. In Site kiosks → Workers, choose **Expire AIRE PINs** (Cornerstone staff only; client managers don't see it), or run `bin/rails kiosk_legacy_pins:expire COMPANY_ID=<id> ACTOR_USER_ID=<id>`. Either one deletes every stored AIRE row for the company.
2. Remove `AIRE_LEGACY_PIN_LOOKUP_KEY` from Payroll's environment and restart. Moved PINs keep working without it, because they are Payroll credentials now. A moved PIN that isn't 6 digits still needs this code: the keypad stays at 4 to 8 digits only because the code counts those workers.
3. As soon as AIRE's kiosk is retired and the variable is gone from Payroll, rotate AIRE's own `secret_key_base`, even if AIRE stays online for other work. It was shared with Payroll for this migration. Rotating it signs AIRE users out; plan it with whoever still uses AIRE.
4. Rotate the remaining short PINs: give every worker counted in "still sign in with an AIRE PIN that isn't 6 digits" (`short_pin_count`) a 6-digit Payroll PIN (Give PINs, a staff PIN, or the employee app). When the count is 0, the keypad goes back to 6 digits.
5. Only after steps 1 to 4 (`stored_count` and `short_pin_count` both 0 in every AIRE company) can a later PR remove the table, the `legacy_pin_carried_over` column, the `bcrypt` gem, and this code. Removing it sooner would lock out workers whose PIN isn't 6 digits.

## Collisions

- **A new Payroll PIN against an unmoved AIRE PIN:** generated, typed, and self-chosen Payroll PINs are refused when they match an unmoved AIRE PIN in the same company, the same way a PIN already in use is refused.
- **An AIRE PIN against an existing Payroll PIN:** the import can't see this, because neither side stores the PIN. If a typed PIN matches both a Payroll credential and an AIRE row for a different worker:
  - If the AIRE worker couldn't sign in anyway (inactive, terminated, a disabled credential, or already a Payroll PIN), Payroll deletes the AIRE row, writes `timekeeping_kiosk#legacy_pin_retired`, and signs the Payroll worker in. No miss is counted.
  - Otherwise nobody can tell who typed it. Payroll refuses that sign-in, deletes the AIRE row, and writes `timekeeping_kiosk#legacy_pin_conflict` naming the AIRE worker's employee id. The Payroll worker's next try works. The AIRE worker is named in red on Site kiosks → Workers until staff give them a Payroll PIN.
  - To avoid this entirely, import before handing out Payroll PINs in the AIRE company.
- **Import skips:** workers with a disabled kiosk credential count as `ineligible`, like inactive or terminated ones.

## Audit events

- `timekeeping_kiosk#legacy_pins_imported`: counts, expiry, and source id.
- `timekeeping_kiosk#legacy_pin_moved`: one per worker, with the credential and employee ids.
- `timekeeping_kiosk#legacy_pin_conflict` and `timekeeping_kiosk#legacy_pin_retired`: see Collisions.
- `timekeeping_kiosk#legacy_pins_expired`: the deleted count.

None of these records a PIN, a digest, a hash, or the key.

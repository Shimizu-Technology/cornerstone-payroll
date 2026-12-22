# AIRE kiosk PIN carry-over

Leon decided on Dec 22, 2026 that AIRE workers keep their kiosk PINs when AIRE moves to Payroll's time clock. This runbook covers the one-time export from AIRE, the import into Payroll, the migration window, and the cleanup afterwards.

Code: `api/app/services/timekeeping/kiosk_legacy_pins.rb`, the sign-in path in `Timekeeping::Kiosk#start_worker_session!`, the table `timekeeping_kiosk_legacy_pins`, and `api/lib/tasks/kiosk_legacy_pins.rake`.

## How it works

AIRE stores each worker's PIN twice:

- `users.kiosk_pin_digest`: bcrypt (`has_secure_password :kiosk_pin`).
- `users.kiosk_pin_lookup_hash`: `OpenSSL::HMAC.hexdigest("SHA256", secret_key_base, pin)`, with no company prefix.

Payroll stores a copy of both per company and worker, with an expiry. When a typed PIN matches no Payroll credential, Payroll computes the AIRE lookup hash with AIRE's key, finds the row, and checks the bcrypt digest. If it matches, the worker is signed in. In the same transaction, the same PIN becomes a normal Payroll credential (scrypt plus Payroll's own lookup) and the AIRE row is deleted. Later sign-ins use the Payroll credential only.

- **Lockout:** Payroll's lockout applies to every attempt, AIRE or not: the short wait after 3 misses, the device and company budgets. Whenever a PIN-only PIN can be shorter than 6 digits (the company minimum is below 6, a PIN in use is shorter, or an AIRE PIN is still waiting), the budgets are tighter because a short PIN is easier to guess: a tablet pauses after 10 misses in an hour (instead of 20) and needs a manager after 30 in a day (instead of 60); the company pauses after 20 in an hour (instead of 40) and needs a manager after 30 in a day (instead of 100). Every pause emails the kiosk admins, not only company and manager-only ones.
- **Length:** Payroll's own PIN rules cover this permanently (`Timekeeping::KioskPinLength`). Each company chooses its shortest PIN-only PIN (4, 5 or 6 digits, default 6); PINs may be up to 8. AIRE PINs are 4 to 8 digits. The keypad submits by itself at 6 only when the minimum is 6, every PIN in use is exactly 6 and no AIRE PIN is waiting; otherwise it takes 4 to 8 digits and waits for Continue or Enter. Moved AIRE PINs are marked carried over: they skip the weak-PIN check (workers didn't choose them here) and the Workers tab counts them as ones to replace.
- **Who it covers:** a worker can use their AIRE PIN only if they are active, assigned to the time clock's site, and have no Payroll PIN yet. A disabled credential stays disabled. Giving the worker a Payroll PIN in any way (staff, supervisor, Give PINs, or the employee app once staff chose "Let them set it") deletes their AIRE row. Give PINs leaves out workers whose AIRE PIN is waiting, except one whose AIRE PIN is also a Payroll worker's (see Collisions): Give PINs gives that worker a Payroll PIN.
- **PIN only:** the AIRE path works in PIN-only mode only. Worker number + PIN mode ignores the rows.
- **Seats:** a waiting AIRE PIN holds its worker's PIN-only seat, but only while that worker could use it (active, not terminated, no disabled credential or Payroll PIN). Rows nobody can use don't hold seats or widen the keypad and lockout. The import refuses a file that would take the company past the PIN-only limit (100), before replacing any row.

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

Each AIRE user must already map to a Payroll employee in `time_tracking_employee_mappings` under the company's AIRE source. The import matches only through those mappings and reports counts for unmapped, inactive, and already-moved workers. It reads the mappings under the kiosk lock.

A mapping corrected after the import (a different Payroll employee for the AIRE identity, or the mapping removed) deletes that identity's waiting AIRE row, in the same transaction and under the same lock, and writes `timekeeping_kiosk#legacy_pin_mapping_changed` (`trigger: "mapping_change"`). Sign-in also checks the current mapping before it uses or moves an AIRE row. If the mapping changed, the PIN fails like a wrong PIN (the same one scrypt check), the row is deleted, and the same audit event is written (`trigger: "sign_in"`). Give the right worker a Payroll PIN, or import again.

### At switch time: the PIN minimum (needs Leon's OK)

Plan for a minimum of 4 digits for AIRE, so AIRE workers can keep 4-digit PINs and choose new ones that short. Don't set it ahead of time. At switch time, with Leon's OK, a Cornerstone admin sets Site kiosks → Sign-in settings → **Shortest PIN allowed: 4 digits** for the AIRE company only, and saves. The change is audited (`timekeeping_kiosk#settings_updated`, `pin_length_from` and `pin_length_to`). Moved AIRE PINs work at any minimum, so this step only decides how short new PINs may be.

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

Site kiosks → Workers shows "AIRE PINs not yet moved: N", each waiting worker's status, how many workers should get a new PIN (shorter than the company minimum, or carried over from AIRE), and, in red, any AIRE worker whose PIN is also a Payroll worker's (see Collisions). Staff can give a waiting worker a PIN, or choose "Let them set it" so the worker sets one in the employee app (the employee app can only change a PIN once the worker has a time clock login). Either way, their AIRE row is deleted.

`bin/rails kiosk_legacy_pins:status COMPANY_ID=<id>` prints the same counts (`waiting_count`, `stored_count`, `conflict_employee_ids`). The Workers tab also counts PINs to replace.

### 6. After the window

1. In Site kiosks → Workers, choose **Expire AIRE PINs** (Cornerstone staff only; client managers don't see it), or run `bin/rails kiosk_legacy_pins:expire COMPANY_ID=<id> ACTOR_USER_ID=<id>`. Either one deletes every stored AIRE row for the company.
2. Remove `AIRE_LEGACY_PIN_LOOKUP_KEY` from Payroll's environment and restart. Moved PINs keep working without it, because they are Payroll credentials now, whatever their length.
3. As soon as AIRE's kiosk is retired and the variable is gone from Payroll, rotate AIRE's own `secret_key_base`, even if AIRE stays online for other work. It was shared with Payroll for this migration. Rotating it signs AIRE users out; plan it with whoever still uses AIRE.
4. Optionally replace carried-over PINs: Site kiosks → Workers shows "N workers should get a new PIN" (PINs shorter than the company minimum, or carried over from AIRE). They keep signing in until replaced, so this is for security, not to keep anyone working.
5. After steps 1 to 3 (`stored_count` 0 in every AIRE company), a later PR can remove the AIRE table, the `bcrypt` gem and the AIRE code. Moved PINs of any length stay: the 4-to-8-digit rules are Payroll's own now, not part of the AIRE code.

## Rolling back

Before this PR, Payroll and the tablet accepted only 6-digit PINs. A PIN of 4, 5, 7 or 8 digits (an AIRE PIN moved over, or any PIN set after the company minimum was lowered) stops working if the API or the tablet app is rolled back to that version.

1. **Before reverting,** replace every PIN that isn't 6 digits. Set the company minimum to 6, then run Give PINs with rotation (Site kiosks → Workers, Give PINs, the option to replace valid PINs too, confirmed with `ROTATE <n>`) in every company. A rotate count of 0 alone doesn't prove it: a worker may have picked a 7- or 8-digit PIN. Rotation gives every worker a 6-digit PIN. It can run 2 times an hour and 3 times a day, so plan one run per company. Check with `SELECT company_id, count(*) FROM timekeeping_kiosk_worker_credentials WHERE status = 'active' AND pin_digits IS NOT NULL AND pin_digits <> 6 GROUP BY 1` (read only): it should return no rows.
2. **Keep the AIRE table** (`timekeeping_kiosk_legacy_pins`) and `AIRE_LEGACY_PIN_LOOKUP_KEY` until every waiting AIRE PIN has moved or been expired. A rollback that drops the table loses the workers who haven't signed in yet. Revert the code only, never the migrations, until then.
3. If the code is reverted anyway, workers with an unmoved AIRE PIN can't sign in until staff give them a PIN.

## Collisions

- **A new Payroll PIN against an unmoved AIRE PIN:** generated, typed, and self-chosen Payroll PINs are refused when they match an unmoved AIRE PIN in the same company, the same way a PIN already in use is refused.
- **An AIRE PIN against an existing Payroll PIN:** the import can't see this, because neither side stores the PIN. If a typed PIN matches both a Payroll credential and an AIRE row for a different worker:
  - Either way, the AIRE worker knows the Payroll worker's PIN. From the first match, the Payroll worker's PIN is refused in PIN only until staff replace it, even after the AIRE row is gone. At a site where the Payroll worker is assigned, the tablet says to see a manager. Anywhere else it fails like a wrong PIN.
  - If the AIRE worker couldn't sign in anyway (inactive, terminated, a disabled credential, or already a Payroll PIN), Payroll deletes the AIRE row and writes `timekeeping_kiosk#legacy_pin_retired`. It also writes `timekeeping_kiosk#legacy_pin_conflict` against the Payroll credential and emails the kiosk admins.
  - Otherwise nobody can tell who typed it, so the PIN is refused for **both** workers, on every try, and the AIRE row stays (deleting it would let the AIRE worker's next try open the Payroll worker's session). The tablet says "You can't use this time clock right now. Nothing was saved. Ask your manager." (code `shared_pin_needs_manager`). Each refusal counts as a strike, so the PIN can't be tried without limit. The first refusal writes `timekeeping_kiosk#legacy_pin_conflict` (the AIRE worker's employee id and the row id) and emails the kiosk admins once ("Two workers share a time clock PIN", naming no worker). The AIRE worker is named in red on Site kiosks → Workers.
  - **To fix it:** give **both** workers a new PIN. Give PINs does both: the AIRE worker gets a Payroll PIN, which deletes their AIRE row, and the Payroll worker's PIN is re-issued. A staff or supervisor PIN for each also works. For the AIRE worker, so does "Let them set it", after which the worker chooses a PIN in the employee app. The red name goes away once the AIRE row is gone. The Payroll worker signs in again once their PIN is replaced: every new PIN moves the credential's `configured_at` past the conflict row. `rake kiosk_legacy_pins:status` lists these workers as `replace_pin_employee_ids`. Disabling or terminating the AIRE worker, or expiring the AIRE PINs, settles the AIRE side, but the Payroll worker still needs a new PIN.
  - To avoid this entirely, import before handing out Payroll PINs in the AIRE company.
- **Import skips:** workers with a disabled kiosk credential count as `ineligible`, like inactive or terminated ones.

## Audit events

- `timekeeping_kiosk#legacy_pins_imported`: counts, expiry, and source id.
- `timekeeping_kiosk#legacy_pin_moved`: one per worker, with the credential and employee ids.
- `timekeeping_kiosk#legacy_pin_conflict` and `timekeeping_kiosk#legacy_pin_retired`: see Collisions.
- `timekeeping_kiosk#legacy_pin_mapping_changed`: a waiting row deleted because its AIRE mapping changed (see step 2).
- `timekeeping_kiosk#legacy_pins_expired`: the deleted count.

None of these records a PIN, a digest, a hash, or the key.

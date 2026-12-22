# AIRE clock switchover: old clock vs Payroll, screen by screen

Written Dec 22, 2026. Goal: when AIRE moves from its own time clock (the AIRE Services app) to Payroll's phone clock and shared time clock (target **Jan 16, 2027**, fallback **Feb 1, 2027**), clocking in and out should feel familiar, and nobody should be confused.

**Sources.** The AIRE Services app's code (`backend/app/services/time_clock_service.rb`, `aire_kiosk_service.rb`, `models/user.rb`, `models/setting.rb`, `models/settings_catalog.rb`, `db/seeds.rb`; `frontend/src/pages/aire/AireKiosk.tsx`, `components/time-tracking/ClockInOutCard.tsx`, `components/myhours/ShiftForm.tsx`, `components/approvals/*`), read at its `main` (`70748782`). Payroll at `origin/main` `60d84f68c`: `web/src/employee/clock.tsx`, `web/src/employee/kiosk/*`, `web/src/pages/TimekeepingTeam.tsx`, `web/src/pages/TimekeepingShiftReview.tsx`, and `api/app/services/timekeeping/*`. The W-G walkthrough findings of Dec 21.

**Not checked.** No production database on either side. AIRE's live settings (location enforcement, radius, auto-approval, managers approving their own time) are known only as code defaults; section 5 asks AIRE to confirm them, and the read-only cutover check before Step 3 of the cutover runbook reads them.

**Who's who.** 32 workers: CFI 11, Maintenance 12, Administration 6. Office and maintenance staff use one shared kiosk tablet with a PIN and usually pick one work category. CFIs use their phones and lately log their hours by hand after flying. Approvers by department: the **CFI approver** for CFIs, the **operations approver** for everyone else. AIRE's payroll admin sets up workers and categories.

## 1. Summary

| Area | Same? | Confusion risk | Fix | Payroll already has a matching setting? |
|---|---|---|---|---|
| PIN on the kiosk | Different: AIRE 4 to 8 digits, Payroll 6 | **High** | New 6-digit PIN slip for every kiosk worker, handed out the week before | No 4-digit PIN-only mode. Intentional (security floor) |
| Carry over old PINs | Not possible safely | n/a | Don't import. See 2.1 | n/a |
| Category names | Same names | Low | Keep AIRE's names exactly | Yes (categories are per company) |
| Category order | Same (A to Z) | Low | None | Both sort by name |
| Kiosk: one category | Payroll picks the last job for you | Low | Brief only | Yes |
| Breaks and lunch | Different: AIRE has one unpaid "break"; Payroll has Lunch | **Medium** | Lunch-only default; brief workers that a lunch under 30 minutes is paid | Yes (break types per company; lunch-only is the default) |
| Location check (phone) | Similar; Payroll's allowance for weak GPS is smaller | Medium | Set the site radius to AIRE's radius + 150 m | Yes (per site, 25 to 3,000 m; off / flag / require) |
| Auto-approve ordinary shifts | Same idea, same exclusions | Low | Copy AIRE's live on/off and longest-shift hours | Yes (Clock rules) |
| Kiosk 5-second wait and Undo | New in Payroll | **Medium** | Brief workers: "wait for the count, or tap Save now" | Fixed behavior, no setting |
| Kiosk clock-out confirm | AIRE asks "Clock out at 3:05 PM?"; Payroll counts down 5 seconds | Low | Brief only | n/a |
| One minute before switching work | Same on both | Low | None | Same rule |
| Switching work | Same idea: switch in place, stay clocked in | Low | Brief only | Yes |
| CFI after-the-fact entry | Same idea: "Log time" becomes "Log completed work" | Medium | Wording in the guide; walk CFIs through once | Yes |
| Supervisor approval, bulk approve | Close match; no "approve all for this person" button | Low | Filter to the person, select all, Approve | Yes |
| Approving your own time | **Different**: AIRE lets managers approve their own time by default; Payroll never does | **High** for the two approvers | The two approvers approve each other's time | No, intentional |
| Worker sees "waiting for approval" | Now matches (fixed Dec 21, #1509) | Low | None | n/a |
| Lunch / Short break names | Fixed for workers and Review shifts (#1509, #1510); Team page and record forms fixed in the wording PR | Low | See section 4 | n/a |
| Kiosk timeouts | Payroll waits longer | Low | None | Fixed |

## 2. Step by step

### 2.1 Kiosk sign-in and PINs

| Step | AIRE today | Payroll |
|---|---|---|
| Unlock the tablet | A manager unlocks the kiosk once with a manager PIN ("Unlock kiosk") | The tablet is paired once with a pairing code (Payroll › Time-clock kiosks). Supervisors don't unlock it each day |
| Enter PIN | Keypad, 4 to 8 digits, then **Verify PIN** | Keypad, exactly 6 digits in PIN-only mode, then **Continue** |
| Wrong PIN | "That PIN didn't match. Try again." 5 wrong tries lock that worker for 15 minutes | Wrong-PIN message. After 3 free tries, a short wait (5 to 15 seconds). Many wrong PINs in an hour pause the tablet for 15 minutes; a third pause in a day waits for a supervisor to unlock it on Time › Kiosks |
| Forgot PIN | A manager resets it on the person's Access tab | A supervisor opens **PIN help**, then **New PIN**; the new PIN shows once on a slip |

**PIN length.** AIRE allows 4 to 8 digits, chosen by the worker or an admin, and checks they're unique. Payroll has two modes. PIN-only mode (the default for companies with up to 100 kiosk workers, so AIRE's) uses a **6-digit PIN that Payroll generates**; it refuses self-chosen PINs there, because "that PIN is taken" would reveal someone else's PIN. Worker-number-plus-PIN mode allows chosen 4 to 8 digit PINs but adds a step: the worker types their worker number first. A 6-digit floor is a deliberate security choice recorded in the cutover runbook.

**Can existing AIRE PINs carry over? No, not safely.** How each side stores a PIN:

- AIRE keeps a bcrypt digest (`has_secure_password :kiosk_pin`) plus a lookup hash, HMAC-SHA256 of the PIN keyed with AIRE's own `secret_key_base` (`User.kiosk_pin_lookup_hash_for`). The plain PIN is never stored.
- Payroll keeps an scrypt verifier (`KioskPinVerifier.hash_pin`) plus a lookup digest, HMAC-SHA256 of `kiosk-pin:<company id>:<PIN>` keyed with Payroll's own credential (`KioskLookupKey`).

To import, Payroll would need either the plain PINs (never stored, and they must not travel) or AIRE's `secret_key_base` (AIRE's master secret, which must never leave AIRE). Without one of those, Payroll can't find a worker by PIN in PIN-only mode. Also, some AIRE PINs are 4, 5, 7 or 8 digits, which PIN-only mode doesn't accept.

The only safe import path, described here and not built: switch AIRE to worker-number-plus-PIN mode, teach `KioskPinVerifier` to accept a bcrypt digest as a legacy verifier, copy each worker's bcrypt digest across once, and rehash to scrypt on that worker's first successful sign-in. It works because the worker number, not the PIN, finds the person. It costs more than it saves: every kiosk worker learns a new worker-number step, which is a bigger change than learning a new PIN, it needs a one-time read of PIN digests from AIRE's production database, and it adds a second verifier format to security-sensitive code during the cutover freeze.

**Recommendation.** Stay in PIN-only mode. In the week before the switch, generate a 6-digit PIN for each of the 18 office and maintenance workers and hand each one a slip in person. Tell them: "New clock, new 6-digit PIN. Your old PIN won't work on the new tablet." CFIs who use only their phones need no PIN.

### 2.2 Clocking in

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk: pick work | "Pick what you're working on", then a work type, then **Clock in** | Job tiles; the last job used is already picked. Tap **Clock in** |
| Kiosk: save | Saves at once; success screen clears after 8 seconds | **5-second countdown** ("Saves in 5 seconds"), with **Cancel** and a button to save now. Then a success screen with **Undo** for about 10 seconds |
| Phone: pick work | "Work Category" drop-down, "Select a category", then **Clock In** | Site and Work category tiles (or a list past six); last job picked. Tap **Clock in** |
| Phone: location | If AIRE turns the check on: share location, within the radius of the pin plus the phone's accuracy (up to 250 m extra). Kiosk not checked | Per-site pin and radius. Off, flag, or require. Accuracy adds up to 100 m; a reading worse than 500 m counts as unavailable. Kiosk not checked. If blocked, **Record the time I worked** sends the time for review |
| Too early for a schedule | Only if schedules are required (off by default) | Only if clock rules require a schedule (off by default) |

**Category names and order.** Use AIRE's six names exactly: Admin Duties, Aircraft Maintenance, Flight Hours, Ground Instruction, Other, Solo. Both apps sort a worker's categories A to Z by name (AIRE `available_categories_for` orders by name; Payroll `Assignments` sorts by lower-cased name), so the order matches as long as the names match. Each worker sees only the categories assigned to them on both sides. AIRE's `db/seeds.rb` still lists older demo names (Flight Instruction, Ground School, Office / Admin, Dispatch / Ops, Training); production uses the six names above, so seeds aren't a guide.

**Kiosk with one category.** Most kiosk workers pick one category every time. Payroll picks their last job for them, so most days they just tap **Clock in**. Brief: "Your usual job is already picked."

**5-second wait (new).** Every kiosk tap in Payroll waits 5 seconds before saving, so a wrong tap can be cancelled. Walking away during the count still saves. AIRE has no countdown, but it does ask "Clock out at 3:05 PM?" before clocking out. Risk: workers think the tap didn't work and tap again, or walk off early. The second tap is safe (nothing is saved twice), and walking away saves. **Fix:** brief only: "After you tap, the screen counts to 5, then saves. Tap Cancel if you tapped the wrong thing. You can walk away; it still saves."

**Undo (new).** After saving, the kiosk offers **Undo** for about 10 seconds (the server accepts it for 15). The phone offers Undo only for a break started by mistake or a very short lunch; every phone clock-out asks first ("Clock out now?"). **Fix:** brief only.

**Location radius.** AIRE's code default is a 1,000 m radius around one pin, enforcement off by default, plus up to 250 m for the phone's reported accuracy. Payroll allows up to 100 m. To accept the same phones, set AIRE's Payroll site radius to **AIRE's live radius + 150 m** (1,150 m if AIRE uses the default). If AIRE has the check on, use **require**, with "location unavailable" set to **block**, which is what AIRE does today. Payroll's **Record the time I worked** gives a blocked worker a way to send their time for review. If AIRE has the check off, use **off**. Payroll has every setting needed (Time › Location rules).

### 2.3 While working: breaks and lunch

| Step | AIRE today | Payroll |
|---|---|---|
| Start | One button: **Start break** | **Lunch** only by default. Short break and On-duty meal exist but stay off unless turned on |
| End | **End break** | Phone: **Clock back in**. Kiosk: **Back to work**, or **Go home** to end lunch and clock out together |
| Pay | Every break is unpaid, whatever its length | A lunch of 30 minutes or more is unpaid. A shorter lunch is paid. Short breaks are always paid |
| Question after lunch | None | None by default (the off-duty question is off) |
| Worked through lunch | Ask a manager to fix it | Phone: **I worked during lunch**. Kiosk: **Worked during lunch? Tell your manager**. The shift goes back to the supervisor with the lunch marked paid |
| Long break | No special rule | A break past its limit stays paid and goes to the supervisor to check |

**Risk: medium.** The buttons are close ("Start break" becomes "Lunch"). The pay rule is the real change: a 20-minute break that AIRE deducted is paid in Payroll, because federal and Guam rules treat a break under 30 minutes as work time. Workers won't mind; supervisors might notice that hours look slightly higher. **Fix:** keep the lunch-only default (Payroll already has it). Brief workers: "Tap Lunch when you stop to eat. Tap Clock back in (phone) or Back to work (kiosk) when you're back." Brief supervisors on the 30-minute rule. If AIRE wants a paid short break button too, turn on Short break in break settings. Ask (section 5, question 3).

### 2.4 Switching work

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk | Choose a work type, tap **Switch work**, confirm "Switch work to X?" | **Switch work**, tap the job, confirm "Switch to X?", **Switch**. "You're now working on X. You are still clocked in." |
| Phone | "Switch category..." drop-down | **Switch work category**, pick the job, confirm "Switch to X?" |
| One-minute minimum | "That was less than a minute, so no shift was saved... wait a minute before clocking out or switching work." | "A job change needs at least one minute of work first." with a seconds countdown |

**Same rule on both.** AIRE ends the old entry and starts a new one; Payroll keeps one shift with switches inside it. The worker does the same thing. **Fix:** none. Brief: "Switch work in place. Don't clock out and back in."

### 2.5 Clocking out

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk | **Clock out**, then "Clock out at 3:05 PM?" with **Clock out** or **Keep working**. "Stopped earlier" lets the worker pick the time and sends a fix | **Clock out**, 5-second count, Undo. **I stopped earlier** lets the worker set the time; the supervisor checks it |
| Phone | **Clock Out** opens a sheet with an optional note | "Clock out now?" with **Clock out now**, **I stopped earlier** or **Keep working**. Extra warning under 1 hour or over 12 hours |

**Risk: low.** **Fix:** brief only.

### 2.6 CFIs logging hours after flying

| Step | AIRE today | Payroll |
|---|---|---|
| Open | My Hours › **Log time** | Clock › **Log completed work** |
| Fill in | Day, start, end, breaks, work type, note ("Student, aircraft or lesson") | Date, start, end (can end the next day), site and work category, breaks, optional note |
| Send | **Add time for approval**, then "Sent for approval" | **Send for approval**. Recent shifts shows "Waiting for approval", then "Approved" |
| Fix later | **Ask for a fix** | **Request change** (before approval), or **Withdraw** an entry you logged yourself |
| Limits | Overlapping shifts refused | Up to 24 hours, can't end in the future, overlapping shifts refused |
| Approval | The CFI approver | The CFI approver. Never auto-approved |

**Risk: medium.** The steps match but the button names change. **Fix:** in the worker guide, map the old words to the new ones ("Log time" is now "Log completed work"). Walk the 11 CFIs through one entry at the first CFI meeting after the switch. Payroll has everything needed.

### 2.7 Supervisor approval

| Step | AIRE today | Payroll |
|---|---|---|
| Where | Approvals | Time › **Review shifts** (Today lists what needs you) |
| Approve one | **Approve** | **Approve**. **Undo** stays open 15 minutes |
| Approve many | Select shifts, then "Approve N ordinary shifts?", or **Approve N shifts for** one person | Select up to 100 (a header box selects every eligible shift on the page), then **Approve selected**. All or nothing: if one can't save, none do |
| Send back | **Deny shift** with a reason | **Needs a fix** or **Deny** in the shift's drawer, or **Send back for a fix** for selected shifts, with a reason |
| Who sees what | Approval groups: CFI, Ops / Maintenance | Review groups: CFI, Maintenance, Administration. The approvers are client managers, so they see all three |

**Bulk approve.** Payroll has no "approve all for this person" button. Filter Review shifts to the person (search by name), tick the header box, then **Approve selected**. **Risk: low.** Brief only.

**Auto-approval of ordinary shifts.** Both apps have it, off by default, and both apply it only at the worker's own phone or kiosk clock-out, with nothing edited, no overtime or hours alert, under a longest-shift limit (AIRE default 12 hours, counted from first clock-in to last clock-out). Hand-entered or recovered time is never auto-approved on either side. One difference: AIRE skips scheduled shifts; Payroll checks them against attendance rules instead. Payroll's setting is under Clock rules (**Auto-approve ordinary shifts**, **Longest shift**) and needs the company's clock-rules switch on. **Fix:** copy AIRE's live on/off and hours exactly (section 5, question 5). If AIRE has it on and Payroll doesn't, the approvers suddenly see every shift waiting, which is the most likely "why is my list so long" surprise.

### 2.8 Approving your own time

AIRE: **Managers can approve their own time** is on by default. A manager's own clocked time still waits in the list, but they may approve it. Payroll: nobody reviews, corrects or undoes a decision on their own shift ("A worker cannot review or correct their own shift."). There's no setting; it's deliberate separation of duties.

The CFI approver is also a CFI and logs flight time. Under Payroll the operations approver approves it, and the CFI approver approves the operations approver's time if that person clocks time. **Risk: high for those two people**, because their own shift will show as blocked for them. **Fix:** brief both: "You can't approve your own time. Approve each other's." Decide who covers when one is away (section 5, question 7). The cutover runbook names only these two as reviewers.

### 2.9 What workers see after a shift

| | AIRE today | Payroll |
|---|---|---|
| Phone list | My Hours with each entry's status | **Recent shifts**: Waiting for approval, Approved, Needs correction, Not approved |
| Kiosk | Name, status and time since clock-in | Status and hours, plus "N shifts waiting for approval" when there are any |

Both of the brief's first two wording bugs were fixed on Dec 21 in #1509: the phone shows "Waiting for approval" instead of "Saved" for a pending shift (it falls back to "Saved" only for an older server response without a status), and the kiosk shows the waiting count after the PIN.

### 2.10 Kiosk timing

AIRE: after 30 seconds without a tap, a 10-second warning, then the name clears; a session ends after 5 minutes; success screens clear after 8 seconds. Payroll: "Still here?" after 45 seconds, 20 seconds to answer; success screens stay 10 to 15 seconds. Payroll waits longer, so nobody gets cut off. **Risk: low.** No change.

## 3. Changes to make before the switch (settings, no code)

1. Kiosk: PIN-only mode, new 6-digit PINs for the 18 kiosk workers, slips handed out in person the week before.
2. Categories: AIRE's six names exactly, each worker assigned the same categories as in AIRE.
3. Breaks: lunch only, no off-duty question (the default).
4. Location: one site at AIRE's pin, radius = AIRE's live radius + 150 m; require/block if AIRE enforces today, off if not.
5. Clock rules: auto-approve ordinary shifts and longest shift copied from AIRE's live values.
6. Review groups: CFI, Maintenance, Administration; the two approvers as client managers.

## 4. Wording fixes

| Bug | Status |
|---|---|
| Phone shows "Saved" for a shift waiting for approval | Fixed Dec 21 (#1509) |
| Kiosk never shows how many shifts are waiting | Fixed Dec 21 (#1509) |
| Workers see "Lunch / Short break", supervisors see "Meal / Rest" | Workers and Review shifts / Today fixed Dec 21 (#1509, #1510). The Team page's break messages and break names, the Record work break list, and the Fix drawer's "Unpaid meal (minutes)" still said Meal / Rest. Fixed in the separate wording PR, #1522 |

None of these needs a frozen file. Left as is: the payroll hours worksheet ("Paid rest", "Unpaid meal"), which is a payroll-staff view next to frozen pay files, and the break settings card, where the legal explanation uses "rest break" and "meal" on purpose.

## 5. Questions only AIRE can answer

For the operations approver and the CFI approver:

1. Do any office or maintenance workers clock in on their phones instead of the tablet? Do any CFIs use the tablet?
2. Is one tablet enough, or should we set up a second one as a backup?
3. Do people take short paid breaks during the day, or only lunch? Should the clock have a "Short break" button too, or just Lunch?
4. Is the location check on for phone clock-ins today? If yes, how far from the office can someone be (the radius)?
5. Are ordinary shifts approved automatically today? If yes, what's the longest shift that gets approved on its own?
6. Does anyone besides the two of you approve time today?
7. You can't approve your own time in the new system, so you'll approve each other's. When one of you is away, who should approve the other's time?
8. Do the CFIs log flights the same day, or in a batch later in the week? Does anyone log more than one day at a time?
9. Is there any worker whose usual category isn't one of these six: Admin Duties, Aircraft Maintenance, Flight Hours, Ground Instruction, Other, Solo?
10. What's the best time the week before the switch to hand out the new 6-digit PIN slips and show the CFIs the phone app?
11. Does anyone work overnight across midnight, so their shift would run through the switch at midnight?

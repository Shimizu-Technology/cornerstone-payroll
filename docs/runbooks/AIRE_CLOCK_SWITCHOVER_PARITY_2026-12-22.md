# AIRE clock switchover: old clock vs Payroll, screen by screen

> **Changed December 26, 2026:** every finished lunch is unpaid, however short. Short breaks stay paid, and a worked lunch is marked paid by the supervisor. Where this page says a lunch under 30 minutes is paid, that is the older rule.

Written Dec 22, 2026. Goal: when AIRE moves from its own time clock (the AIRE Services app) to Payroll's phone clock and shared time clock, clocking in and out should feel familiar, and nobody should be confused.

**Start date: not fixed yet.** The product owner's target is **Jan 16, 2027**, with **Feb 1, 2027** as the fallback. The W-F design (`docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md`, Summary and section 8) depends on it: AIRE's phone clock can't turn on until W-F's PR 5 is deployed (section 5.4), the frozen payment files can't merge before Jan 16, and the Jan 16 pay period will already have started when W-F can merge. That design names **Feb 1 as the first realistic start**, to be confirmed at the **Dec 29 go/no-go**. Until then, the guides tell workers that their supervisor will confirm the date, and give no fixed date.

**Sources.** The AIRE Services app's code (`backend/app/services/time_clock_service.rb`, `aire_kiosk_service.rb`, `models/user.rb`, `models/setting.rb`, `models/settings_catalog.rb`, `db/seeds.rb`; `frontend/src/pages/aire/AireKiosk.tsx`, `components/time-tracking/ClockInOutCard.tsx`, `components/myhours/ShiftForm.tsx`, `components/approvals/*`), read at its `main` (`70748782`). Payroll at `origin/main` `60d84f68c`: `web/src/employee/clock.tsx`, `web/src/employee/kiosk/*`, `web/src/pages/TimekeepingTeam.tsx`, `web/src/pages/TimekeepingShiftReview.tsx`, and `api/app/services/timekeeping/*`. The W-G walkthrough findings of Dec 21.

**Production facts.** The product owner confirmed the settings in this doc on Dec 22, backed by a read-only production check run separately. This doc gives no coordinates; the location pin is "the office pin from AIRE's settings".

**Who's who.** 33 active workers, and **all of them have a login**. Each worker can still choose the phone or the tablet; it doesn't depend on role or department. There is **one** shared tablet, and **AIRE's own kiosk hasn't been used since July**, so most workers clock in on their phones today. Workers create and edit many of their own entries: **615 entries created and 195 edits in the last 90 days**. Edits now needing approval is the main habit change (2.7). AIRE's review groups are CFI, Maintenance and Administration; **3 active workers have no group yet** (section 5, question 12). CFIs log their hours by hand after flying, the same day or later. Approvers by department: the **CFI approver** for CFIs, the **operations approver** for everyone else; one of the two hasn't logged time. AIRE's payroll admin sets up workers and categories.

## 1. Summary

| Area | Same? | Confusion risk | Fix | Payroll already has a matching setting? |
|---|---|---|---|---|
| PIN on the kiosk | Same for workers: **workers keep their current PINs** (4 to 8 digits) | Low | Each old PIN carries over on that worker's first kiosk use. A worker who never uses the kiosk can set a PIN in the app (2.1) | Needs the PIN carry-over and 4-to-8-digit support for AIRE (separate work) |
| Category names | Same names | Low | Keep AIRE's names exactly | Yes (categories are per company) |
| Category order | Same (A to Z) | Low | None | Both sort by name |
| Kiosk: picking a job | One job: a single **Clock in** button. Two or more: job tiles, and tapping a tile clocks in | Low | Brief only | Yes (follows each worker's assigned categories) |
| Breaks and lunch | Different: AIRE deducts every break; Payroll has Lunch and pays any lunch under 30 minutes | **Medium**, and a **compliance issue** in AIRE today | **Lunch only** (AIRE doesn't track short breaks); brief workers and supervisors that a lunch under 30 minutes is paid | Yes (lunch-only is the default) |
| Location check (phone) | On at AIRE today, phone clock-ins only; the kiosk is exempt on both | Low | Office pin from AIRE's settings ("AIRE Services Guam"), **75 m** radius, GPS slack up to **250 m** (2.2) | Pin, radius and mode: yes. The 250 m GPS slack setting is being built (Payroll allows 100 m today) |
| Auto-approve ordinary shifts | **Change**: AIRE auto-approves nothing today. Payroll will approve non-overtime kiosk and app clock-ins on its own; overtime, hand-entered hours and worker edits wait | **Medium** (worker edits now wait) | Turn it on; weekly alert 40 so only overtime trips it; brief workers that edits need approval (2.7) | Yes (**Ordinary-shift auto-approval** in clock rules) |
| Kiosk Undo | New in Payroll: every tap saves at once, then **Undo** shows for a few seconds | Low | Brief workers: "Tapped the wrong thing? Tap **Undo** right away." | Fixed behavior, no setting |
| Kiosk clock-out confirm | AIRE asks "Clock out at 3:05 PM?"; Payroll saves at once and offers **Undo** | Low | Brief only | n/a |
| One minute before switching work | Same on both | Low | None | Same rule |
| Switching work | Same idea: switch in place, stay clocked in. Payroll's phone confirms only when there's one other job | Low | Brief only | Yes |
| CFI after-the-fact entry | Same idea: "Log time" becomes "Log completed work" | Medium | Wording in the guide; walk CFIs through once | Yes |
| Supervisor approval, bulk approve | Close match; no "approve all for this person" button | Low | Search for the person, tick the header box, **Approve selected** | Yes |
| Approving your own time | AIRE lets managers approve their own time; Payroll blocks it on main | Medium until the setting ships | **Self-approval on for both approvers** (being built, on before launch): optional, and every self-approval is audited (2.8) | No. Self-approval setting is being built (optional, audited) |
| Worker sees "waiting for approval" | Now matches (fixed Dec 21, #1509) | Low | None | n/a |
| Lunch / Short break names | Fixed for workers and Review shifts (#1509, #1510); Who's working page, Record work and the Fix drawer pending in #1522 | Low | See section 4 | n/a |
| Kiosk timeouts | Payroll waits longer | Low | None | Fixed |

## 2. Step by step

### 2.1 Kiosk sign-in and PINs

| Step | AIRE today | Payroll |
|---|---|---|
| Unlock the tablet | A manager unlocks the kiosk once with a manager PIN ("Unlock kiosk") | The tablet is paired once with a pairing code (Payroll › Time-clock kiosks). Supervisors don't unlock it each day |
| Enter PIN | Keypad, 4 to 8 digits, then **Verify PIN** | Keypad, then **Continue**. On main, PIN-only mode takes exactly 6 digits and an existing Payroll PIN. For AIRE (being built before launch): the worker's current 4 to 8 digit PIN, carried over on first use |
| Wrong PIN | "That PIN didn't match. Try again." 5 wrong tries lock that worker for 15 minutes | Wrong-PIN message. After 3 free tries, a short wait (5 to 15 seconds). Many wrong PINs in an hour pause the tablet for 15 minutes; a third pause in a day waits for a supervisor to unlock it (Time › Time-clock kiosks, **Time clocks** tab) |
| Forgot PIN | A manager resets it on the person's Access tab | A supervisor opens Time › Time-clock kiosks › **Time clock PINs**, then **New PIN**: generate one (shown once on a slip), type a custom PIN, or let the worker set their own in the app |

**PIN length.** AIRE allows 4 to 8 digits, chosen by the worker or an admin, and checks they're unique. Payroll has two modes. PIN-only mode (the default for companies with up to 100 kiosk workers, so AIRE's) uses **exactly 6 digits**. The PIN can be generated by Payroll, typed in by staff or a supervisor as a custom PIN (refused if another worker already has it), or set by the worker in the phone app (`KioskPinHelp`: `generate`, `custom`, `worker_self_set`). Worker-number-plus-PIN mode allows chosen 4 to 8 digit PINs but adds a step: the worker types their worker number first. A 6-digit length is a deliberate security choice recorded in the cutover runbook; accepting AIRE's 4 to 8 digit PINs in PIN-only mode is part of the carry-over work below.

**Why a carry-over needs new work.** How each side stores a PIN:

- AIRE keeps a bcrypt digest (`has_secure_password :kiosk_pin`) plus a lookup hash, HMAC-SHA256 of the PIN keyed with AIRE's own `secret_key_base` (`User.kiosk_pin_lookup_hash_for`). The plain PIN is never stored.
- Payroll keeps an scrypt verifier (`KioskPinVerifier.hash_pin`) plus a lookup digest, HMAC-SHA256 of `kiosk-pin:<company id>:<PIN>` keyed with Payroll's own credential (`KioskLookupKey`).

To import, Payroll would need either the plain PINs (never stored, and they must not travel) or AIRE's `secret_key_base` (AIRE's master secret, which must never leave AIRE). Without one of those, Payroll can't find a worker by PIN in PIN-only mode. Also, some AIRE PINs are 4, 5, 7 or 8 digits, which PIN-only mode doesn't accept.

**Decision (Dec 22): workers keep their current PINs. Being built before launch; not on main.** Each old PIN carries over the first time that worker uses it on the Payroll kiosk, and 4 to 8 digits are accepted for AIRE. A worker who never uses the kiosk can set a PIN in the app (also part of this work; on main, setting a PIN in the app needs an existing kiosk credential). No PIN slips are handed out. The carry-over itself is separate work; it must never move plain PINs or AIRE's `secret_key_base` between systems, and it must not change PIN behavior for other companies.

### 2.2 Clocking in

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk: pick work | "Pick what you're working on", then a work type, then **Clock in** | One assigned job: a single **Clock in** button. Two or more: "Tap your job to clock in", and tapping a job tile starts the clock-in |
| Kiosk: save | Saves at once; success screen clears after 8 seconds | Saves at once. The success screen offers **Undo** until 12 seconds after the tap (fewer on a slow save) and stays 10 to 15 seconds |
| Phone: pick work | "Work Category" drop-down, "Select a category", then **Clock In** | Site and Work category tiles (or a list past six); last job picked. Tap **Clock in** |
| Phone: location | If AIRE turns the check on: share location, within the radius of the pin plus the phone's accuracy (up to 250 m extra). Kiosk not checked | Per-site pin and radius. Off, flag, or require. Accuracy adds up to 100 m (250 m for AIRE once that setting ships); a reading worse than 500 m counts as unavailable. Kiosk not checked. If blocked, **Record the time I worked** sends the time for review |
| Too early for a schedule | Only if schedules are required (off by default) | A worker scheduled that day can clock in up to the early clock-in window before their start: **5 minutes** for AIRE. **Require a scheduled shift** (off by default) only blocks workers with no schedule that day |

**Category names and order.** Use AIRE's six names exactly: Admin Duties, Aircraft Maintenance, Flight Hours, Ground Instruction, Other, Solo. Both apps sort a worker's categories A to Z by name (AIRE `available_categories_for` orders by name; Payroll `Assignments` sorts by lower-cased name), so the order matches as long as the names match. Each worker sees only the categories assigned to them on both sides. AIRE's `db/seeds.rb` still lists older demo names (Flight Instruction, Ground School, Office / Admin, Dispatch / Ops, Training); production uses the six names above, so seeds aren't a guide.

**Kiosk jobs.** Tablet users usually pick one category. If a worker is assigned only that one, the kiosk shows a single **Clock in** button. A worker assigned two or more sees job tiles, and tapping a tile clocks them in (there's no separate Clock in button and no pre-picked job). Brief: "Tap Clock in, or tap your job." Assigning each kiosk worker only the categories they really use keeps it to one tap.

**Saves at once (same as AIRE).** AIRE's kiosk hasn't been used since July, so few workers have a kiosk habit to unlearn. Like AIRE, every kiosk tap in Payroll saves at once; there is no countdown and no Cancel. AIRE asks "Clock out at 3:05 PM?" before clocking out; Payroll doesn't ask, and offers **Undo** instead. A second tap is safe (nothing is saved twice), and walking away after the tap keeps the save. **Fix:** brief only: "Your tap saves right away. Tapped the wrong thing? Tap Undo."

**Undo (new).** After saving, the kiosk offers **Undo** until 12 seconds after the tap (the server accepts it for 15), so on a slow save it can show for only a few seconds. The phone offers Undo only for a break started by mistake or a very short lunch; every phone clock-out asks first ("Clock out now?"). **Fix:** brief only.

**Location (Dec 22).** The check is **on for phone clock-ins only**; the kiosk is exempt, as it is in AIRE today. One site at the office pin from AIRE's settings ("AIRE Services Guam"), with a **75 m** radius and GPS slack up to **250 m** for the phone's reported accuracy, matching AIRE. Payroll allows 100 m of slack today; the 250 m setting is being built. Payroll's **Record the time I worked** gives a blocked worker a way to send their time for review. Payroll has the pin, radius and mode settings: client managers use **Time › Location rules**; time supervisors use the supervisor workspace › **Location rules**.

### 2.3 While working: breaks and lunch

| Step | AIRE today | Payroll |
|---|---|---|
| Start | One button: **Start break** | **Lunch** only by default. Short break and On-duty meal exist but stay off unless turned on |
| End | **End break** | Phone: **Clock back in**. Kiosk: **Back to work**, or **Go home** to end lunch and clock out together |
| Pay | Every break is unpaid, whatever its length | A lunch of 30 minutes or more is unpaid. A shorter lunch is paid. Short breaks are always paid |
| Question after lunch | None | None by default (the off-duty question is off) |
| Worked through lunch | Ask a manager to fix it | Phone: **I worked during lunch**. Kiosk: **Worked during lunch? Tell your manager**. This files a report only: the shift goes back to waiting (even if it was approved) with a **Worked during lunch** badge, and the lunch stays unpaid until the supervisor taps **Mark lunch paid (worked)** in Review shifts (`Timekeeping::WorkedDuringMeal`) |
| Long break | No special rule | A break past its limit stays paid and goes to the supervisor to check |

**Risk: medium.** The buttons are close ("Start break" becomes "Lunch"). The pay rule is the real change, and it's a legal one, not just a UX difference:

- **Federal (29 CFR 785.18):** rest breaks of about 5 to 20 minutes are paid work time.
- **Federal (29 CFR 785.19):** a bona fide meal period is unpaid only if the worker is completely relieved of duty, and it is ordinarily 30 minutes or more.
- **Guam (22 GCA § 3107(c)):** no work period of more than 5 hours without a meal period of at least 30 minutes (waivable by mutual consent only when 6 hours or less completes the day). The meal period isn't time worked unless the work keeps the employee from being relieved of duty. Guam has no separate rest-break rule; the federal rule above covers short breaks.

Sources: `docs/GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md`, items 11 and 13. **AIRE deducting every break, whatever its length, is an FLSA compliance issue for short breaks.** Payroll's rule (a lunch under 30 minutes stays paid; short breaks are always paid) is the compliant one. Converted AIRE history keeps AIRE's recorded deductions (`docs/EXTERNAL_WORKFORCE_CONVERSION.md`); flag past short deductions to Cornerstone's payroll lead as a separate question.

Workers won't mind; supervisors may notice slightly higher hours. **Fix:** keep the lunch-only default (Payroll already has it). Brief workers: "Tap Lunch when you stop to eat. Tap Clock back in (phone) or Back to work (kiosk) when you're back." Brief supervisors on the 30-minute rule and on **Mark lunch paid (worked)**. AIRE tracks lunch only (section 5, question 3), so Short break and On-duty meal stay off.

### 2.4 Switching work

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk | Choose a work type, tap **Switch work**, confirm "Switch work to X?" | One other job: **Switch to X**, then confirm "Switch to X?" with **Switch** (or Cancel). Two or more: **Switch work**, then tap the job tile, which saves right away (no confirmation). Then "You're now working on X. You are still clocked in." (`WorkerScreen.tsx`, `SwitchWorkScreen.tsx`) |
| Phone | "Switch category..." drop-down | One other job: **Switch to X**, then confirm "Switch to X?". Two or more: pick the job under **Switch work category**, then tap **Switch work** (no confirmation) |
| One-minute minimum | "That was less than a minute, so no shift was saved... wait a minute before clocking out or switching work." | Phone: "A job change needs at least one minute of work first." with a seconds countdown. Kiosk: the choices wait with a countdown ("You can switch in a moment") |

**Same rule on both.** AIRE ends the old entry and starts a new one; Payroll keeps one shift with switches inside it. The worker does the same thing. **Fix:** none. Brief: "Switch work in place. Don't clock out and back in."

### 2.5 Clocking out

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk | **Clock out**, then "Clock out at 3:05 PM?" with **Clock out** or **Keep working**. "Stopped earlier" lets the worker pick the time and sends a fix | **Clock out** saves at once, then Undo. **I stopped earlier** lets the worker set the time; the supervisor checks it |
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
| Approval | The CFI approver | The CFI approver. Review shifts labels it **Worker entry**. Never auto-approved |

**Risk: medium.** The steps match but the button names change. Workers created 615 entries and made 195 edits in the last 90 days, so this screen gets heavy use, and every entry and edit waits for approval (2.7). **Fix:** in the worker guide, map the old words to the new ones ("Log time" is now "Log completed work"). Walk the CFIs who use the app through one entry at the first CFI meeting after the switch. Payroll has everything needed.

### 2.7 Supervisor approval

| Step | AIRE today | Payroll |
|---|---|---|
| Where | Approvals | Time › **Review shifts** (Time › **Who's working** has Record work and live fixes). **Today & Who's Working** is staff-only for client managers, so AIRE's approvers don't see it |
| Approve one | **Approve** | **Approve**. **Undo** stays open 15 minutes |
| Approve many | Select shifts, then "Approve N ordinary shifts?", or **Approve N shifts for** one person | Select up to 100 (a header box selects every eligible shift on the page), then **Approve selected**. All or nothing only when review batches are on (the page then says "all or nothing"); otherwise shifts that can't be saved are skipped |
| Send back | **Deny shift** with a reason | **Needs a fix** or **Deny** in the shift's drawer, or **Send back for a fix** for selected shifts, with a reason |
| Who sees what | Approval groups: CFI, Ops / Maintenance | Review groups: CFI, Maintenance, Administration. The approvers are client managers, so they see all three, from **Review shifts** and **Who's working** |

**Gap: changing a finished shift's category.** The Fix drawer (`ShiftFixDrawer.tsx`, `ShiftReview#correct_shift!`) edits times and breaks only. **Record switch** on Who's working records a switch inside a shift at a given time, but nothing changes an existing shift's work category, and a worker's **Request change** carries times and breaks only (`EmployeeEntryChanges`). Workaround: for a worker entry, the worker withdraws it and logs it again before approval; for a clocked shift there is none today. Raise with the product owner if AIRE approvers recategorize often.

**Bulk approve.** Payroll has no "approve all for this person" button. Filter Review shifts to the person (search by name), tick the header box, then **Approve selected**. **Risk: low.** Brief only.

**Auto-approval (Dec 22): a change from AIRE today.** AIRE auto-approves nothing now; every shift waits for an approver. In Payroll, non-overtime kiosk and app clock-ins are approved automatically. Overtime, hand-entered hours and any edit a worker makes to their own hours need approval. Payroll's auto-approval runs only at the worker's own phone or tablet clock-out, and never for hand-entered or recovered time, a corrected or edited shift, or overtime. Settings are under **Clock rules & hours alerts**, section **Ordinary-shift auto-approval**: **Automatically approve ordinary shifts** and **Maximum shift length (hours)**, which is required when auto-approval is on. It measures elapsed clock-in to clock-out time, **breaks and lunch included**, so an 8-hour maximum would hold every normal 8-hour shift with a lunch. Set it to **12 hours**, matching AIRE's maximum shift and the 12-hour auto-close. The settings need the company's clock-rules switch on. Shifts left open more than **12 hours** auto-close and wait for review (pending), never auto-approved.

Payroll also holds a clock-in when an **hours alert** fires or the clock-in is **location-flagged**. **Fix:** leave the **daily** hours alert blank and set the **weekly** alert to 40 hours, so only overtime trips it. An outside clock-in is refused, but a refused or unavailable location reading is a separate setting, **unavailable location** (`unavailable_action`): **block** refuses the clock-in, **flag** lets it through flagged, and a flagged shift waits for approval. Recommendation: **flag**, so a worker with bad GPS can still clock in; those few shifts then wait for an approver. AIRE decides (section 5, question 13).

**The main habit change is edits.** Workers made 195 edits to their own entries in 90 days, and each one now waits for approval. Brief workers: "A normal clock-in and clock-out approves itself. If you change your hours, your supervisor approves the change." Brief approvers that their list will hold mostly overtime, worker entries and change requests.

### 2.8 Approving your own time

AIRE: managers may approve their own time. Payroll blocks it by default ("A worker cannot review or correct their own shift."). **Decision (Dec 22): self-approval is on for both approvers. Being built, on before launch; on main it's blocked** (`Timekeeping::ShiftReview` raises `self_review_forbidden`, and `AutoApproval#needs_different_reviewer?` holds a reviewer's own shift). It will be an optional company setting, and every self-approval is recorded in the audit trail. Only the two approvers review time; one of them hasn't logged time. **Risk: medium until it ships** (each approver's own shift shows as blocked for them). **Fix:** when it ships, turn the setting on for the two approvers and tell them each self-approval is audited. Until then they approve each other's time.

### 2.9 What workers see after a shift

| | AIRE today | Payroll |
|---|---|---|
| Phone list | My Hours with each entry's status | **Recent shifts**: Waiting for approval, Approved, Needs correction, Not approved |
| Kiosk | Name, status and time since clock-in | Status and hours, plus "N shifts waiting for approval" when there are any |

Both of the brief's first two wording bugs were fixed on Dec 21 in #1509: the phone shows "Waiting for approval" instead of "Saved" for a pending shift (it falls back to "Saved" only for an older server response without a status), and the kiosk shows the waiting count after the PIN.

### 2.10 Kiosk timing

AIRE: after 30 seconds without a tap, a 10-second warning, then the name clears; a session ends after 5 minutes; success screens clear after 8 seconds. Payroll: "Still here?" after 45 seconds, 20 seconds to answer; success screens stay 10 to 15 seconds. Payroll waits longer, so nobody gets cut off. **Risk: low.** No change.

## 3. Changes to make before the switch (settings, plus items being built)

1. Tablet: one paired tablet. Workers keep their current PINs (4 to 8 digits), carried over on first kiosk use; workers who never use the kiosk set one in the app (**being built before launch**; on main, PIN-only mode is exactly 6 digits). Assign each tablet user only the categories they use.
2. Categories: AIRE's six names exactly, each worker assigned the same categories as in AIRE. AIRE can edit them later (rename, add, archive) in Payroll.
3. Breaks: lunch only (AIRE doesn't track short breaks), no off-duty question (the default).
4. Location: on for phone clock-ins only (kiosk exempt). One site at the office pin from AIRE's settings, **require**, 75 m radius, GPS slack up to 250 m (setting being built). **Unavailable location:** flag (recommended) or block, AIRE to decide (question 13).
5. Clock rules: auto-approve ordinary shifts on (non-overtime kiosk and app clock-ins), **Maximum shift length 12 hours** (breaks count toward it); daily alert blank, weekly alert 40 hours; shifts open more than 12 hours auto-close to pending; early clock-in window 5 minutes for anyone scheduled that day.
6. Self-approval: on for both approvers (optional, audited; **being built, on before launch**).
7. Review groups: CFI, Maintenance, Administration; the two approvers as client managers.
8. Split workweek: either start date falls mid-week, so old-clock hours count toward the 40-hour overtime threshold for the new-clock days of that week (Sun Jan 10 – Sat Jan 16 for a Jan 16 start; Sun Jan 31 – Sat Feb 6 for a Feb 1 start). Confirm the old-clock hours are final before approving that payroll.

## 4. Wording fixes

| Bug | Status |
|---|---|
| Phone shows "Saved" for a shift waiting for approval | Fixed Dec 21 (#1509) |
| Kiosk never shows how many shifts are waiting | Fixed Dec 21 (#1509) |
| Workers see "Lunch / Short break", supervisors see "Meal / Rest" | Workers and Review shifts / Today fixed Dec 21 (#1509, #1510). The **Who's working** page's break messages and break names, the Record work break list, and the Fix drawer's "Unpaid meal (minutes)" still say Meal / Rest on main. Pending in #1522 |

None of these needs a frozen file. Left as is: the payroll hours worksheet ("Paid rest", "Unpaid meal"), which is a payroll-staff view next to frozen pay files, and the break settings card, where the legal explanation uses "rest break" and "meal" on purpose.

## 5. Questions only AIRE can answer

Answered Dec 22 by the product owner, backed by a read-only production check, unless marked open.

1. ~~Phone or tablet by department?~~ **Answered:** each worker chooses; it doesn't depend on role. All 33 active workers have a login.
2. ~~One tablet or a backup?~~ **Answered:** one tablet.
3. ~~Short breaks or only lunch?~~ **Answered:** lunch only; short breaks aren't tracked.
4. ~~Location check on? Radius?~~ **Answered:** on for phone clock-ins only; office pin from AIRE's settings, 75 m radius, GPS slack up to 250 m.
5. ~~Auto-approval?~~ **Answered:** non-overtime kiosk and app clock-ins auto-approve; overtime, hand-entered hours and worker edits need approval. Shifts open more than 12 hours auto-close to pending. Early clock-in buffer 5 minutes.
6. ~~Anyone else approving?~~ **Answered:** only the two approvers.
7. ~~Who approves an approver's own time?~~ **Answered:** self-approval on for both (optional, audited), being built for launch; until then they approve each other's.
8. ~~When do CFIs log flights?~~ **Answered:** the same day or later.
9. ~~Other categories?~~ **Answered:** the six, and AIRE can edit them.
10. PIN slips and briefing the week before. **PIN-slip half answered:** no slips; workers keep their current PINs. **Open:** when, the week before, to brief workers and walk CFIs through the app.
11. ~~Overnight shifts?~~ **Answered:** none at AIRE.
12. **Open:** 3 of the 33 active workers aren't in the CFI, Maintenance or Administration group. Which group should each one be in, or do they not clock time?
13. **Open:** unavailable location: **flag** (recommended, so a worker with bad GPS can still clock in, and the shift waits for approval) or **block**?

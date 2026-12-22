# AIRE clock switchover: old clock vs Payroll, screen by screen

Written Dec 22, 2026. Goal: when AIRE moves from its own time clock (the AIRE Services app) to Payroll's phone clock and shared time clock, clocking in and out should feel familiar, and nobody should be confused.

**Start date: not fixed yet.** The product owner's target is **Jan 16, 2027**, with **Feb 1, 2027** as the fallback. The W-F design (`docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md`, Summary and section 8) depends on it: AIRE's phone clock can't turn on until W-F's PR 5 is deployed (section 5.4), the frozen payment files can't merge before Jan 16, and the Jan 16 pay period will already have started when W-F can merge. That design names **Feb 1 as the first realistic start**, to be confirmed at the **Dec 29 go/no-go**. Until then, the guides tell workers that their supervisor will confirm the date, and give no fixed date.

**Sources.** The AIRE Services app's code (`backend/app/services/time_clock_service.rb`, `aire_kiosk_service.rb`, `models/user.rb`, `models/setting.rb`, `models/settings_catalog.rb`, `db/seeds.rb`; `frontend/src/pages/aire/AireKiosk.tsx`, `components/time-tracking/ClockInOutCard.tsx`, `components/myhours/ShiftForm.tsx`, `components/approvals/*`), read at its `main` (`70748782`). Payroll at `origin/main` `60d84f68c`: `web/src/employee/clock.tsx`, `web/src/employee/kiosk/*`, `web/src/pages/TimekeepingTeam.tsx`, `web/src/pages/TimekeepingShiftReview.tsx`, and `api/app/services/timekeeping/*`. The W-G walkthrough findings of Dec 21.

**Not checked.** No production database on either side. The product owner answered AIRE's questions on Dec 22 (section 5), so this doc uses those answers. The exact location pin, radius and longest auto-approved shift still come from a read-only production check before Step 3 of the cutover runbook; until then they show as placeholders.

**Who's who.** 32 active workers in Payroll: 25 hourly, 6 hourly contractors and 1 salaried (from the Dec 17 confirmation pack). AIRE's review groups hold 29 of them: CFI 11, Maintenance 12, Administration 6; the other 3 have no group yet (section 5, question 12). **Phone or tablet is each worker's own choice, not their role or department.** Some workers sign in to the app or site and can also use the tablet. Others have no login and use only the tablet; these are often less tech-savvy, so the tablet path must be complete on its own. There is **one** shared tablet. CFIs log their hours by hand after flying, the same day or later. Approvers by department: the **CFI approver** for CFIs, the **operations approver** for everyone else. AIRE's payroll admin sets up workers and categories.

## 1. Summary

| Area | Same? | Confusion risk | Fix | Payroll already has a matching setting? |
|---|---|---|---|---|
| PIN on the kiosk | Different: AIRE 4 to 8 digits, Payroll's PIN-only mode 6 | **High** | **Pending: AIRE wants old PINs carried over**, and a safe carry-over is being designed (2.1). Fallback: new 6-digit PIN slips, handed out in person the week before | No. A carry-over needs new code |
| Carry over old PINs | Wanted by AIRE; being designed | n/a | Plan "your PIN stays the same (pending)"; slips if it can't ship. Constraints in 2.1 | n/a |
| Category names | Same names | Low | Keep AIRE's names exactly | Yes (categories are per company) |
| Category order | Same (A to Z) | Low | None | Both sort by name |
| Kiosk: picking a job | One job: a single **Clock in** button. Two or more: job tiles, and tapping a tile clocks in | Low | Brief only | Yes (follows each worker's assigned categories) |
| Breaks and lunch | Different: AIRE deducts every break; Payroll has Lunch and pays any lunch under 30 minutes | **Medium**, and a **compliance issue** in AIRE today | **Lunch only** (AIRE doesn't track short breaks); brief workers and supervisors that a lunch under 30 minutes is paid | Yes (lunch-only is the default) |
| Location check (phone) | On at AIRE today. Payroll's allowance for weak GPS is smaller | Medium | **require**, radius = AIRE's live radius + 150 m (placeholder until the read-only check) | Yes (per site, 25 to 3,000 m; off / flag / require) |
| Auto-approve ordinary shifts | AIRE: tablet and app clock-ins approve themselves unless there's overtime | **Medium** | Turn it on; set hours alerts so only overtime trips them (2.7) | Yes (**Ordinary-shift auto-approval** in clock rules) |
| Kiosk 5-second wait and Undo | New in Payroll | **Medium** | Brief workers: "wait for the count, or tap Save now" | Fixed behavior, no setting |
| Kiosk clock-out confirm | AIRE asks "Clock out at 3:05 PM?"; Payroll counts down 5 seconds | Low | Brief only | n/a |
| One minute before switching work | Same on both | Low | None | Same rule |
| Switching work | Same idea: switch in place, stay clocked in. Payroll's phone confirms only when there's one other job | Low | Brief only | Yes |
| CFI after-the-fact entry | Same idea: "Log time" becomes "Log completed work" | Medium | Wording in the guide; walk CFIs through once | Yes |
| Supervisor approval, bulk approve | Close match; no "approve all for this person" button | Low | Search for the person, tick the header box, **Approve selected** | Yes |
| Approving your own time | **Different**: AIRE lets managers approve their own time; Payroll doesn't, today | **High** for the two approvers | The two approvers approve each other's time. An optional self-approval setting is **planned** (being built); don't promise it | Not yet (planned) |
| Worker sees "waiting for approval" | Now matches (fixed Dec 21, #1509) | Low | None | n/a |
| Lunch / Short break names | Fixed for workers and Review shifts (#1509, #1510); Team page and record forms fixed in the wording PR | Low | See section 4 | n/a |
| Kiosk timeouts | Payroll waits longer | Low | None | Fixed |

## 2. Step by step

### 2.1 Kiosk sign-in and PINs

| Step | AIRE today | Payroll |
|---|---|---|
| Unlock the tablet | A manager unlocks the kiosk once with a manager PIN ("Unlock kiosk") | The tablet is paired once with a pairing code (Payroll › Time-clock kiosks). Supervisors don't unlock it each day |
| Enter PIN | Keypad, 4 to 8 digits, then **Verify PIN** | Keypad, exactly 6 digits in PIN-only mode, then **Continue** |
| Wrong PIN | "That PIN didn't match. Try again." 5 wrong tries lock that worker for 15 minutes | Wrong-PIN message. After 3 free tries, a short wait (5 to 15 seconds). Many wrong PINs in an hour pause the tablet for 15 minutes; a third pause in a day waits for a supervisor to unlock it (Time › Time-clock kiosks, **Devices** tab) |
| Forgot PIN | A manager resets it on the person's Access tab | A supervisor opens Time › Time-clock kiosks › **Time clock PINs**, then **New PIN**: generate one (shown once on a slip), type a custom 6-digit PIN, or let the worker set their own in the phone app |

**PIN length.** AIRE allows 4 to 8 digits, chosen by the worker or an admin, and checks they're unique. Payroll has two modes. PIN-only mode (the default for companies with up to 100 kiosk workers, so AIRE's) uses **exactly 6 digits**. The PIN can be generated by Payroll, typed in by staff or a supervisor as a custom PIN (refused if another worker already has it), or set by the worker in the phone app (`KioskPinHelp`: `generate`, `custom`, `worker_self_set`). Worker-number-plus-PIN mode allows chosen 4 to 8 digit PINs but adds a step: the worker types their worker number first. A 6-digit length is a deliberate security choice recorded in the cutover runbook.

**Can existing AIRE PINs carry over with what's stored today? Not directly.** How each side stores a PIN:

- AIRE keeps a bcrypt digest (`has_secure_password :kiosk_pin`) plus a lookup hash, HMAC-SHA256 of the PIN keyed with AIRE's own `secret_key_base` (`User.kiosk_pin_lookup_hash_for`). The plain PIN is never stored.
- Payroll keeps an scrypt verifier (`KioskPinVerifier.hash_pin`) plus a lookup digest, HMAC-SHA256 of `kiosk-pin:<company id>:<PIN>` keyed with Payroll's own credential (`KioskLookupKey`).

To import, Payroll would need either the plain PINs (never stored, and they must not travel) or AIRE's `secret_key_base` (AIRE's master secret, which must never leave AIRE). Without one of those, Payroll can't find a worker by PIN in PIN-only mode. Also, some AIRE PINs are 4, 5, 7 or 8 digits, which PIN-only mode doesn't accept.

**AIRE's decision (Dec 22): carry the old PINs over.** A safe carry-over is being designed separately; nothing here builds it. The plan for workers is **"your PIN stays the same (pending)"**, with new PIN slips as the fallback if the carry-over doesn't ship in time. Constraints for that design, from the code above:

- Never move plain PINs or AIRE's `secret_key_base` between systems.
- PIN-only mode requires exactly 6 digits; AIRE PINs can be 4 to 8, so a carry-over must handle other lengths (or keep those workers on slips).
- Payroll's PIN-only lookup is keyed by Payroll's own credential over the plain PIN, so a lookup for an imported PIN can't be computed from AIRE's stored data alone.
- Any legacy verifier format must be rehashed to scrypt on first use and must not change behavior for other companies.

One path that meets these, as an input to that design: switch AIRE to worker-number-plus-PIN mode, teach `KioskPinVerifier` to accept a bcrypt digest as a legacy verifier, copy each worker's bcrypt digest across once, and rehash to scrypt on that worker's first successful sign-in. It works because the worker number, not the PIN, finds the person. It costs more than it saves: every kiosk worker learns a new worker-number step, which is a bigger change than learning a new PIN, it needs a one-time read of PIN digests from AIRE's production database, and it adds a second verifier format to security-sensitive code during the cutover freeze.

**Fallback if the carry-over doesn't ship.** Stay in PIN-only mode and give each tablet user a 6-digit PIN in person the week before, as a generated slip. A worker with an app login may set their own instead; a tablet-only worker never needs one. A worker whose old PIN happens to be 6 digits may choose the same digits again; that is their own choice, not an import. CFIs and others who use only their phones need no PIN.

### 2.2 Clocking in

| Step | AIRE today | Payroll |
|---|---|---|
| Kiosk: pick work | "Pick what you're working on", then a work type, then **Clock in** | One assigned job: a single **Clock in** button. Two or more: "Tap your job to clock in", and tapping a job tile starts the clock-in |
| Kiosk: save | Saves at once; success screen clears after 8 seconds | **5-second countdown** ("Saves in 5 seconds"), with **Cancel** and a button to save now. Then a success screen with **Undo** for about 10 seconds |
| Phone: pick work | "Work Category" drop-down, "Select a category", then **Clock In** | Site and Work category tiles (or a list past six); last job picked. Tap **Clock in** |
| Phone: location | If AIRE turns the check on: share location, within the radius of the pin plus the phone's accuracy (up to 250 m extra). Kiosk not checked | Per-site pin and radius. Off, flag, or require. Accuracy adds up to 100 m; a reading worse than 500 m counts as unavailable. Kiosk not checked. If blocked, **Record the time I worked** sends the time for review |
| Too early for a schedule | Only if schedules are required (off by default) | Only if clock rules require a schedule (off by default) |

**Category names and order.** Use AIRE's six names exactly: Admin Duties, Aircraft Maintenance, Flight Hours, Ground Instruction, Other, Solo. Both apps sort a worker's categories A to Z by name (AIRE `available_categories_for` orders by name; Payroll `Assignments` sorts by lower-cased name), so the order matches as long as the names match. Each worker sees only the categories assigned to them on both sides. AIRE's `db/seeds.rb` still lists older demo names (Flight Instruction, Ground School, Office / Admin, Dispatch / Ops, Training); production uses the six names above, so seeds aren't a guide.

**Kiosk jobs.** Tablet users usually pick one category. If a worker is assigned only that one, the kiosk shows a single **Clock in** button. A worker assigned two or more sees job tiles, and tapping a tile clocks them in (there's no separate Clock in button and no pre-picked job). Brief: "Tap Clock in, or tap your job." Assigning each kiosk worker only the categories they really use keeps it to one tap.

**5-second wait (new).** Every kiosk tap in Payroll waits 5 seconds before saving, so a wrong tap can be cancelled. Walking away during the count still saves. AIRE has no countdown, but it does ask "Clock out at 3:05 PM?" before clocking out. Risk: workers think the tap didn't work and tap again, or walk off early. The second tap is safe (nothing is saved twice), and walking away saves. **Fix:** brief only: "After you tap, the screen counts to 5, then saves. Tap Cancel if you tapped the wrong thing. You can walk away; it still saves."

**Undo (new).** After saving, the kiosk offers **Undo** for about 10 seconds (the server accepts it for 15). The phone offers Undo only for a break started by mistake or a very short lunch; every phone clock-out asks first ("Clock out now?"). **Fix:** brief only.

**Location radius.** AIRE has the check **on** today (Dec 22 answer). Its code default is a 1,000 m radius around one pin, plus up to 250 m for the phone's reported accuracy; Payroll allows up to 100 m. Set Payroll's site to **require**, with "location unavailable" set to **block**, which is what AIRE does, and radius = **AIRE's live radius + 150 m**. **Placeholder:** pin `[from read-only check]`, AIRE radius `[from read-only check]` m, so Payroll radius `[AIRE radius + 150]` m. Payroll's **Record the time I worked** gives a blocked worker a way to send their time for review. The tablet is never location-checked. Payroll has every setting needed (Time › Location rules).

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
| Kiosk | Choose a work type, tap **Switch work**, confirm "Switch work to X?" | **Switch work**, tap the job, confirm "Switch to X?", **Switch**. "You're now working on X. You are still clocked in." |
| Phone | "Switch category..." drop-down | One other job: **Switch to X**, then confirm "Switch to X?". Two or more: pick the job under **Switch work category**, then tap **Switch work** (no confirmation) |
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
| Approval | The CFI approver | The CFI approver. Review shifts labels it **Worker entry**. Never auto-approved |

**Risk: medium.** The steps match but the button names change. **Fix:** in the worker guide, map the old words to the new ones ("Log time" is now "Log completed work"). Walk the CFIs who use the app through one entry at the first CFI meeting after the switch. Payroll has everything needed.

### 2.7 Supervisor approval

| Step | AIRE today | Payroll |
|---|---|---|
| Where | Approvals | Time › **Review shifts** (Time › **Today & Who's Working** lists what needs you; Time › **Who's working** has Record work and live fixes) |
| Approve one | **Approve** | **Approve**. **Undo** stays open 15 minutes |
| Approve many | Select shifts, then "Approve N ordinary shifts?", or **Approve N shifts for** one person | Select up to 100 (a header box selects every eligible shift on the page), then **Approve selected**. All or nothing only when review batches are on (the page then says "all or nothing"); otherwise shifts that can't be saved are skipped |
| Send back | **Deny shift** with a reason | **Needs a fix** or **Deny** in the shift's drawer, or **Send back for a fix** for selected shifts, with a reason |
| Who sees what | Approval groups: CFI, Ops / Maintenance | Review groups: CFI, Maintenance, Administration. The approvers are client managers, so they see all three |

**Bulk approve.** Payroll has no "approve all for this person" button. Filter Review shifts to the person (search by name), tick the header box, then **Approve selected**. **Risk: low.** Brief only.

**Auto-approval (AIRE's rule, Dec 22):** tablet and app clock-ins are approved automatically unless there's overtime. Overtime and hand-entered hours need approval, and so does any edit a worker makes to their own hours. Payroll's auto-approval covers the same ground: it runs only at the worker's own phone or tablet clock-out, and never for hand-entered or recovered time, a corrected or edited shift, or overtime. Payroll's settings are under clock rules, section **Ordinary-shift auto-approval**: **Automatically approve ordinary shifts** and **Maximum shift length (hours)**. They need the company's clock-rules switch on.

Two Payroll extras would hold more shifts than AIRE does: any **hours alert** that fires, and a **location-flagged** clock-in. **Fix:** turn auto-approval on; leave the **daily** hours alert blank and set the **weekly** alert to 40 hours, so only overtime trips it; with location on **require** (2.2), nothing gets flagged, because an outside clock-in is refused. Set **Maximum shift length** to AIRE's live value (placeholder `[from read-only check]`, AIRE's default is 12 hours). Otherwise approvers suddenly see ordinary shifts waiting, the most likely "why is my list so long" surprise. A worker's **Request change** or **I stopped earlier** always goes to the approver, matching AIRE.

### 2.8 Approving your own time

AIRE: managers may approve their own time. Payroll today: nobody reviews, corrects or undoes a decision on their own shift ("A worker cannot review or correct their own shift."). An **optional self-approval setting is planned** and being built; until it ships, don't tell the approvers they can approve their own time.

AIRE confirmed only the two approvers review time. The CFI approver is also a CFI and logs flight time. Until the planned setting ships, the operations approver approves it, and the CFI approver approves the operations approver's time if that person clocks time. **Risk: high for those two people**, because their own shift will show as blocked for them. **Fix:** brief both: "For now, you can't approve your own time. Approve each other's." Decide who covers when one is away (section 5, question 7).

### 2.9 What workers see after a shift

| | AIRE today | Payroll |
|---|---|---|
| Phone list | My Hours with each entry's status | **Recent shifts**: Waiting for approval, Approved, Needs correction, Not approved |
| Kiosk | Name, status and time since clock-in | Status and hours, plus "N shifts waiting for approval" when there are any |

Both of the brief's first two wording bugs were fixed on Dec 21 in #1509: the phone shows "Waiting for approval" instead of "Saved" for a pending shift (it falls back to "Saved" only for an older server response without a status), and the kiosk shows the waiting count after the PIN.

### 2.10 Kiosk timing

AIRE: after 30 seconds without a tap, a 10-second warning, then the name clears; a session ends after 5 minutes; success screens clear after 8 seconds. Payroll: "Still here?" after 45 seconds, 20 seconds to answer; success screens stay 10 to 15 seconds. Payroll waits longer, so nobody gets cut off. **Risk: low.** No change.

## 3. Changes to make before the switch (settings, no code)

1. Tablet: one paired tablet, PIN-only mode. PINs: carry-over **pending**; fallback 6-digit slips handed out in person the week before. Assign each tablet user only the categories they use.
2. Categories: AIRE's six names exactly, each worker assigned the same categories as in AIRE. AIRE can edit them later (rename, add, archive) in Payroll.
3. Breaks: lunch only (AIRE doesn't track short breaks), no off-duty question (the default).
4. Location: on. One site at AIRE's pin, **require** with "unavailable" set to **block**, radius = AIRE's live radius + 150 m (placeholders until the read-only check).
5. Clock rules: auto-approve ordinary shifts on; Maximum shift length from AIRE's live value; daily alert blank, weekly alert 40 hours.
6. Review groups: CFI, Maintenance, Administration; the two approvers as client managers.
7. Split workweek: either start date falls mid-week, so old-clock hours count toward the 40-hour overtime threshold for the new-clock days of that week (Sun Jan 10 – Sat Jan 16 for a Jan 16 start; Sun Jan 31 – Sat Feb 6 for a Feb 1 start). Confirm the old-clock hours are final before approving that payroll.

## 4. Wording fixes

| Bug | Status |
|---|---|
| Phone shows "Saved" for a shift waiting for approval | Fixed Dec 21 (#1509) |
| Kiosk never shows how many shifts are waiting | Fixed Dec 21 (#1509) |
| Workers see "Lunch / Short break", supervisors see "Meal / Rest" | Workers and Review shifts / Today fixed Dec 21 (#1509, #1510). The Team page's break messages and break names, the Record work break list, and the Fix drawer's "Unpaid meal (minutes)" still said Meal / Rest. Fixed in the separate wording PR, #1522 |

None of these needs a frozen file. Left as is: the payroll hours worksheet ("Paid rest", "Unpaid meal"), which is a payroll-staff view next to frozen pay files, and the break settings card, where the legal explanation uses "rest break" and "meal" on purpose.

## 5. Questions only AIRE can answer

Answered Dec 22 by the product owner unless marked open.

1. ~~Phone or tablet by department?~~ **Answered:** each worker chooses; it doesn't depend on role. Some use the app or site and can also use the tablet; others have no login and use only the tablet.
2. ~~One tablet or a backup?~~ **Answered:** one tablet.
3. ~~Short breaks or only lunch?~~ **Answered:** lunch only; short breaks aren't tracked.
4. ~~Location check on? Radius?~~ **Answered:** on. Exact pin and radius: **open**, from the read-only production check.
5. ~~Auto-approval?~~ **Answered:** tablet and app clock-ins are auto-approved unless there's overtime; overtime, hand-entered hours and a worker's own edits need approval. Longest auto-approved shift: **open**, from the read-only check.
6. ~~Anyone else approving?~~ **Answered:** only the two approvers.
7. **Open:** when one approver is away, who approves the other's time? (Self-approval is planned as an optional setting, not available yet.)
8. ~~When do CFIs log flights?~~ **Answered:** the same day or later.
9. ~~Other categories?~~ **Answered:** the six, and AIRE can edit them.
10. **Open:** best time the week before the switch to brief tablet users (and hand out PIN slips, if the carry-over doesn't ship) and show app users the phone clock.
11. ~~Overnight shifts?~~ **Answered:** none at AIRE.
12. **Open:** three of the 32 workers aren't in the CFI, Maintenance or Administration group. Which group should each one be in, or do they not clock time?
13. ~~Carry over old PINs?~~ **Answered:** yes, wanted; a safe carry-over is being designed. Fallback: new 6-digit slips.

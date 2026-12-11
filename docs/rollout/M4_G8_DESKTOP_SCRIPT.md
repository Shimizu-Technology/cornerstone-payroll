# Gate G8 desktop acceptance script (Cornerstone preparer and checker)

**Gate:** G8a — Independent Cornerstone desktop acceptance before inviting any real client user (`MILESTONE_PLAN_FULL.md` § M4; [M4_GO_LIVE_RUNBOOK.md](M4_GO_LIVE_RUNBOOK.md)).
**Companion phone script:** [M4_G8_PHONE_SCRIPT.md](M4_G8_PHONE_SCRIPT.md) (run separately on real iPhone and Android phones).
**Full reference script (including M5 / lifecycle sections F–G):** [M4_ACCEPTANCE_SCRIPT.md](M4_ACCEPTANCE_SCRIPT.md).
**Date updated:** December 6, 2026 (`origin/main` `3f963cc08`).

**Rules before you begin:**
- The Cornerstone preparer and the Cornerstone checker each run this script **independently** and fill out **separate copies** in private evidence storage (never commit completed sheets, emails, codes, tokens, or backup codes to this public repo).
- Use the **isolated demo companies only**: **Harbor Finch Kitchen** (company ID **14**, `https://harborfinch.shimizu-technology.com`) and **Harbor Finch Catering** (company ID **15**, `https://harborfinch-catering.shimizu-technology.com`). Never invite anyone at MoSa's during G8a.
- Only one reviewer uses a demo persona at a time. Sign out at the end of each section.
- Every login requires **two-step sign-in** (live since December 5, 2026: SMS text code by default + backup codes, optional passkey once SMS/authenticator is set up, optional authenticator app).
- **Time screens on the demo:** Harbor Finch Kitchen (ID 14) also has the time clock switched on, because it doubles as the time-tracking demo. Ignore the time screens (time clock, timesheets, hours approval) during this run. The MoSa's pilot covers the client portal and the employee app only, without time tracking.
- On any **Fail**, write what you saw and the Guam time (ChST) in **Notes** and raise an issue. Stop immediately on any row marked **Stop on fail**.

---

## Run details

| Field | Value |
|---|---|
| Reviewer (Cornerstone preparer or checker) | |
| Date & start/end time (ChST) | |
| Desktop OS & browser | |
| Deployed SHAs (Payroll web / employee API / employee site) | |
| RLS status (`enforced`; enforced tables match `rls:status` EXPECT_RLS at the deployed SHA, for example 251/251 Payroll + 22 isolated Tax = 273 as of December 11, 2026) & MFA (`REQUIRE_MFA=true`) confirmed | ☐ Yes ☐ No |
| Demo persona vault sheet ready | ☐ Yes |

---

## 1. First sign-in with two-step setup, new device, and two-step reset

| # | Who / Site | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| D1.1 | Own Cornerstone staff login · Payroll | Sign in to Payroll on desktop with your own staff login. If not yet enrolled in two-step sign-in, complete SMS text-code setup and save your backup codes offline (optionally add a passkey afterward). | Sign-in succeeds only after completing the second step. Dashboard opens cleanly. | ☐ Pass ☐ Fail | |
| D1.2 | Demo Client Manager · Payroll | Open the **Client Manager** invite (or sign in to an unenrolled demo login) in a clean browser profile. Complete two-step setup (SMS text code + save backup codes in the persona vault). | Clerk walks through two-step setup before Payroll loads. **Dashboard** shows **Harbor Finch Kitchen** only; nothing says "demo" or "practice". | ☐ Pass ☐ Fail | |
| D1.3 | Demo Client Manager · Payroll | Sign out, then sign back in using a **backup code** ("Use another method"). Afterward, open **Account & security** and regenerate backup codes (save new set in vault). | Backup-code sign-in succeeds, consumes that code, and regeneration works. | ☐ Pass ☐ Fail | |
| D1.4 | Employee 01 · Kitchen host (new browser profile) | After Employee 01 is active (from Phone script P1 or section 5 below), open a **brand-new browser profile or private window** on desktop and sign in at `https://harborfinch.shimizu-technology.com`. | Clerk challenges the new device/session and requires the second step (SMS code, passkey with SMS enrolled, or authenticator code) before showing pay. | ☐ Pass ☐ Fail | |
| D1.5 | `org_admin` or `super_admin` · Payroll | Open **Users** → pick a disposable demo login → **Reset two-step sign-in**. Check the live setup readout, pick an out-of-band identity verification method, tick "not only by email or text", keep **Sign them out everywhere** ticked, and confirm with your own fresh second factor. *(If your staff role is not `org_admin`/`super_admin`, verify the button is hidden/refused and mark the reset execution for the owner or the Cornerstone CPA / Qualified Individual.)* | Reset completes cleanly, reports each factor and sign-out result, writes paired security audit events, and forces the target demo login to re-enroll two-step at next sign-in. | ☐ Pass ☐ Fail | |

---

## 2. Paper fallback, payroll run, QuickBooks originals, and W-2GU posting (Staff)

Sign in with your Cornerstone staff login and select **Harbor Finch Kitchen** (ID 14).

| # | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|
| D2.1 | Open **Pay Periods** → open the draft period → enter hours (include Employee 02's tips) → **Calculate** → **Approve** → **Commit**. | Period commits cleanly. Paper-check employees get check numbers. Nothing marks the run as "demo" or "draft" where a client could see it. | ☐ Pass ☐ Fail | |
| D2.2 | Open Employee 01's and Employee 02's **staff pay stubs** from the committed period and save/note exact gross, taxes, deductions, net pay, and YTD. | SSN shows last 4 digits only. Every earning line shows hours × rate (tips on their own line for Employee 02). Used to verify cent-for-cent match against the employee app and paper fallback. | ☐ Pass ☐ Fail | |
| D2.3 | **Paper fallback — plain-paper check print:** Run **Print checks** for the period's paper checks on **plain paper** and mark printed/delivered. *(Preprinted bank stock is refused.)* | Check PDF aligns with check-stock template; payment status updates; nothing transmits to any bank. Paper pay stubs remain available as usual. | ☐ Pass ☐ Fail | |
| D2.4 | Issue a small **corrective paycheck** for Employee 08 on a committed period. | Correction commits; original stub is preserved as replaced and a new **Corrected** stub appears. | ☐ Pass ☐ Fail | |
| D2.5 | Open **Data Migration → Original QuickBooks stubs** and upload the sample PDF (`demo:quickbooks_sample`). Inspect the wrong-match page and duplicate page, then post **Employee 02's** matched page only. Re-upload the same page once. | Wrong-match and duplicate pages are blocked from posting with clear messages. Employee 02's page posts; re-upload says `"Already posted. Skip this page."` | ☐ Pass ☐ Fail | |
| D2.6 | Open **Year-End Filing** for Kitchen (ID 14). Download the W-2GU review copy and W-3SS PDF; try an EFW2/SWICA transmission; mark 2026 W-2GU ready; have the lead post 2026 copies (delivery `mailed`) and withdraw **Employee 08's** copy. | Review PDFs open with truncated SSNs on employee copies. Electronic filing is refused with neutral `"not available"` wording (zero transmission). Posted copies appear for employees; Employee 08's shows withdrawn. | ☐ Pass ☐ Fail | |

---

## 3. Invites, printed sign-up codes, old/replaced/expired invites, and lockout (Staff)

| # | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|
| D3.1 | Open **Employee app → Employee app rollout** on Kitchen (ID 14). | Shows counts (**Ready to invite by email**, **Invited**, **Active**, **Need contact details**, **Locked**, **Former**) and **To do** card. | ☐ Pass ☐ Fail | |
| D3.2 | Invite **Employee 01** by **Email**; invite **Employee 05**, **Employee 08**, and **Employee 09** (leave Employee 09 unused) by **Email**; invite **Employee 06** by **Email** at **both** Kitchen (ID 14) and Catering (ID 15). Try inviting terminated **Employee 04**. | Active invites send to allow-listed aliases only; each email says it works once and expires in 14 days. Employee 04 is refused (`"Only active employees can be invited"`). | ☐ Pass ☐ Fail | |
| D3.3 | **Old/replaced invite:** Before Employee 01 signs up, click **Resend invite** on Employee 01. Save both the old and new email links. | New invite arrives. Opening the **old** link fails with the generic error; the **new** link works. | ☐ Pass ☐ Fail | |
| D3.4 | **Expired invite (check if 14+ days old, else Pending):** Open Employee 09's unused invite after 14 days. | Refused with generic error; rollout page lists Employee 09 under **Expiring or expired invites**; **Resend invite** issues a working link. | ☐ Pass ☐ Fail | |
| D3.5 | **Printed sign-up codes (staff only):** On **Employee app rollout → Invite a group → Printed code**, select **Employee 07** and **Employee 03** → **Create printed codes**. Test closing without printing first, then print/save privately. | Print dialog shows one sheet per person with the Harbor Finch URL and a 10-letter code (`"You can only see these codes now."`). Closing without printing asks for confirmation. | ☐ Pass ☐ Fail | |
| D3.6 | **Lockout & unlock [Stop on fail]:** After Employee 07 triggers lockout with 5 wrong DOB/SSN tries (Phone script P3.2), open Employee 07's record on desktop and click **Unlock sign-up**. | Status shows **Locked** with Guam unlock time and appears under **Locked sign-ups**. Clicking **Unlock sign-up** shows `"Sign-up unlocked."` and lets Employee 07 finish sign-up. | ☐ Pass ☐ Fail | |

---

## 4. Client roles, Contact Details, address approval, and dual-role self-approval block

Sign in to Payroll as **Client Manager** (`client_access_level: "manager"` on ID 14) with two-step sign-in.

| # | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|
| D4.1 | Open **Contact Details** → filter **Needs contact details** → edit a phone number (7 digits) → test entering another employee's email → test entering a placeholder or Client User's login email. | Guam `+1 671` formatting saves; duplicate email shows a warning (not a block); placeholder or login email is blocked. | ☐ Pass ☐ Fail | |
| D4.2 | Open **Employee app rollout** as Client Manager. Send one **Email** invite; check whether **Printed code**, **Unlock sign-up**, **Revoke access**, or **Reset sign-up** are offered (try direct API if checking). | Email invite and **Resend invite** work. **Printed sign-up codes are staff-only** (not offered; API returns 403). Unlock, Revoke, and Reset sign-up are hidden/refused (`"Ask Cornerstone..."`). | ☐ Pass ☐ Fail | |
| D4.3 | Open **Employee app settings**: update accent color, upload a square PNG logo under 1 MB (verify >1 MB is refused), edit **Help contacts** and save. | Preview updates before saving; `"Saved. Employees see the new look the next time they open the app."`; Help contacts save and appear in order on the employee app. | ☐ Pass ☐ Fail | |
| D4.4 | **Address change approval & rejection:** Open **Change Requests → Employee changes**. Click **Approve address** on Employee 01's request (from Phone script P8.2). Click **Reject request** with a note on a second employee's request. | Readable before/after diff; approved address updates employee record (`"Address approved and updated on the employee record."`); rejected request keeps the old address. | ☐ Pass ☐ Fail | |
| D4.5 | **Dual-role self-approval block [Stop on fail]:** Have Cornerstone staff invite **Employee 10** (ticking same-person login confirmation). As Client Manager, claim Employee 10 and submit an address change request. Return to **Change Requests → Employee changes** as Client Manager and open your own request. | **No Approve button** appears: `"Another administrator or Cornerstone must review this request."` Approve it as a second manager or Cornerstone staff instead. | ☐ Pass ☐ Fail | |
| D4.6 | **Client Viewer (read-only) & cross-company isolation [Stop on fail]:** Sign in as **Client User** set to `client_access_level: "viewer"` on ID 14. Check Employees, Contact Details, Employee app, and Change Requests. Also change the URL company ID to **15** (Catering) or a live client ID. | All pages load read-only with write buttons hidden (API writes return 403 `client_view_only`). Changing company ID returns Not Found with zero data from Catering or any live client. | ☐ Pass ☐ Fail | |
| D4.7 | **Changes to confirm (Staff):** Sign back in as Cornerstone staff → open **Pay Periods** → click **Changes to confirm** → confirm one change, then **Confirm all**. | Banner counts unconfirmed changes without blocking a pay run; confirming drops the count to 0. | ☐ Pass ☐ Fail | |

---

## 5. Desktop employee view: stubs, W-2GU, dual employers, and wrong-company checks

| # | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|
| D5.1 | Sign in as **Employee 01** on desktop at `https://harborfinch.shimizu-technology.com` (with two-step sign-in). Open **Home**, **Pay**, and **Download PDF**. | Top navigation bar, two-column Home, split-pane Pay list + stub with **Previous**/**Next**. Every figure matches the staff stub from D2.2 **to the cent**. PDF shows SSN last 4 only and `"Direct deposit"` or `"Check #…"`. | ☐ Pass ☐ Fail | |
| D5.2 | As **Employee 02** on desktop, open **Pay → All pay stubs** → scroll to **From QuickBooks records** → open the check posted in D2.5 → click **View original stub (PDF)**. Then check as **Employee 01**. | Employee 02's QuickBooks original PDF opens. Employee 01 cannot see Employee 02's check or PDF (direct ID returns 404). | ☐ Pass ☐ Fail | |
| D5.3 | **W-2GU download (desktop):** As **Employee 01**, open **Tax forms** → **Download W-2GU (PDF)**. Check **Employee 08** (withdrawn in D2.6). | Copy B & C PDF opens with truncated SSN; screen notes `"Your paper copy is mailed to your home address."` Employee 08 sees `"A corrected form is being prepared."` with no PDF. | ☐ Pass ☐ Fail | |
| D5.4 | **Dual employers (Employee 06) [Stop on fail]:** Sign in as **Employee 06** on `https://harborfinch.shimizu-technology.com`, then on `https://harborfinch-catering.shimizu-technology.com`. | Kitchen host shows **only** Kitchen pay/branding; Catering host shows **only** Catering pay/branding. | ☐ Pass ☐ Fail | |
| D5.5 | **Wrong company & role separation [Stop on fail]:** (a) Sign in as Kitchen-only **Employee 01** on `https://harborfinch-catering.shimizu-technology.com`. (b) Open **Employee 11's** Catering invite link with the host swapped to `harborfinch.shimizu-technology.com`. (c) Sign in as **Employee 01** on the main staff/client Payroll site. | (a) Shows `"The employee app isn't available right now"` or `"Your access has ended"` — never Kitchen pay. (b) Generic refusal, zero Catering data. (c) Zero staff or client pages. | ☐ Pass ☐ Fail | |

---

## 6. Former employee, rehire, and revoke (Staff + Desktop)

| # | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|
| D6.1 | **Former access [Stop on fail]:** As staff, open **Employee 03** (active from printed code) → **Terminate employee** with today's date. Sign in as Employee 03 on desktop at `https://harborfinch.shimizu-technology.com`. | Staff panel shows **Former**. Employee 03 sees `"You're viewing your past pay"`, read-only stubs and Tax forms (`"Your paper copy is mailed to your last address on file."`), no **Next payday**, and cannot edit phone/email/address. | ☐ Pass ☐ Fail | |
| D6.2 | **Rehire:** As staff, **Reactivate employee** on Employee 03, then issue a new **Printed code**. Redeem as Employee 03. | Reactivation shows **Not invited** (nothing auto-sent). Redeeming the new code shows **Welcome back** / **Turn my account back on** on the same login; old + new pay appears in one list; pre-termination sessions stay refused. | ☐ Pass ☐ Fail | |
| D6.3 | **Revoke [Stop on fail]:** While **Employee 07** is signed in, as staff open Employee 07 → **Revoke access** with a reason. Click any tab as Employee 07. | Immediate **`"Your access has ended"`** screen; signing in again shows no pay. | ☐ Pass ☐ Fail | |

---

## 7. View-only "Sign in as", Stop path, and post-run checks

| # | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|
| D7.1 | **View-only Sign in as [Stop on fail]:** *(Run by `super_admin` with `view_as_allowed`.)* Open **Sign in as** on Kitchen (ID 14) → start a view-only session for **Client Manager** and one for **Employee 01** (each with fresh second factor + reason). Try saving a contact or approving a change. Click **End**. Check **Support access** as Client Manager. | Persistent **"View only"** banner; every write is refused (zero DB/email side effects); staff users are never listed as targets; both sessions appear in **Support access** without internal reasons. | ☐ Pass ☐ Fail | |
| D7.2 | **Stop path [Stop on fail]:** *(Run by `org_admin` or `super_admin`.)* Open Settings → **Employee app switch** for Kitchen (ID 14) → turn **`employee_portal_enabled` OFF** with a reason (confirm no step-up required to turn off). Wait ~1 minute and reload a signed-in Employee 01 session. Then turn it back **ON** (fresh second factor + reason) and reload. | When OFF: desktop/phone shows **`"The employee app isn't available right now"`** and **`"Your pay stubs still come the usual way."`** Rollout page notes app is off. When ON: access returns immediately with no new invite or sign-up. | ☐ Pass ☐ Fail | |
| D7.3 | **Post-run isolation & cleanup:** Confirm with the lead that (a) live firm client counts, KPIs, profitability, and billing are unchanged; (b) outbound email/Clerk logs contain only allow-listed demo aliases; (c) filing, AIRE, and Cornerstone Tax logs show zero demo activity; (d) employee API logs show zero 5xx and zero RLS guard errors; and (e) disposable demo activations are revoked for the next run. | All five checks clean. MoSa's (company 6) **Invited** and **Active** remain `0 / 0`. | ☐ Pass ☐ Fail | |

---

## Sign-off

| Field | Value |
|---|---|
| Desktop rows passed / failed / pending | |
| Issues raised (IDs) | |
| Reviewer verdict (`Accept` / `Accept with issues` / `Reject`) | |
| Reviewer signature (Cornerstone preparer or checker) & date (ChST) | |
| Cornerstone CPA / Qualified Individual G8a internal review signature & date (ChST) | |

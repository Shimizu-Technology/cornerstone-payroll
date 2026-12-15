# Gate G8 phone acceptance script (Cornerstone preparer and checker)

**Gate:** G8a — Independent Cornerstone real-phone acceptance before inviting any real client user (`MILESTONE_PLAN_FULL.md` § M4; [M4_GO_LIVE_RUNBOOK.md](M4_GO_LIVE_RUNBOOK.md)).
**Companion desktop script:** [M4_G8_DESKTOP_SCRIPT.md](M4_G8_DESKTOP_SCRIPT.md) (handles staff setup, payroll run, printed-code creation, unlocks, approvals, and switch toggles).
**Date updated:** December 6, 2026 (`origin/main` `3f963cc08`).

**Rules before you begin:**
- Run on a **real phone** in its normal browser — **one iPhone (Safari) and one Android (Chrome)** across the Cornerstone preparer and checker. Resizing a desktop browser does **not** count as phone acceptance.
- The Cornerstone preparer and checker each fill out **their own copy** in private evidence storage (never commit completed sheets, persona emails, codes, tokens, or backup codes to this public repository).
- Use the **isolated demo companies only**:
  - **Harbor Finch Kitchen** (company ID **14**): `https://harborfinch.shimizu-technology.com`
  - **Harbor Finch Catering** (company ID **15**): `https://harborfinch-catering.shimizu-technology.com`
- Every login requires **two-step sign-in** (live since December 5, 2026: SMS text-message code by default + backup codes, optional Face ID/Touch ID/fingerprint passkey after SMS is set up, optional authenticator app). Note: the printable one-page handout ([EMPLOYEE_APP_HOW_TO_SIGN_UP.md](EMPLOYEE_APP_HOW_TO_SIGN_UP.md)) should also be checked against these steps before Wave 1.
- **Time screens on the demo:** Harbor Finch Kitchen (ID 14) also has the time clock switched on, because it doubles as the time-tracking demo. Ignore any time screens (time clock, timesheets, hours) during this run. The MoSa's pilot covers the client portal and the employee app only, without time tracking.
- On any **Fail**, record what you saw and the Guam time (ChST) in **Notes** and raise an issue. Stop on any row marked **Stop on fail**.

---

## Run details

| Field | Value |
|---|---|
| Reviewer (Cornerstone preparer or checker) | |
| Date & start/end time (ChST) | |
| Phone model, OS version, & browser (`iPhone / Safari` or `Android / Chrome`) | |
| Deployed SHAs (employee API / employee site) | |
| RLS status (`enforced`; enforced tables match `rls:status` EXPECT_RLS at the deployed SHA, for example 251/251 Payroll + 22 isolated Tax = 273 as of December 11, 2026) & MFA (`REQUIRE_MFA=true`) confirmed | ☐ Yes ☐ No |

---

## 1. First sign-in with two-step setup and new device

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P1.1 | Employee 01 | Open the **new** invite email (from Desktop D3.3) on your phone and tap the link. | Harbor Finch Kitchen sign-in page opens with its name, logo, and colors. Shows **Set up your account**, **Step 1 of 2**. No sideways scroll. | ☐ Pass ☐ Fail | |
| P1.2 | Employee 01 | Enter Employee 01's date of birth and SSN last 4 (`api/app/services/demo_company/roster.rb`). Tap **Continue**. | Opens **Step 2 of 2**, **Your email**. | ☐ Pass ☐ Fail | |
| P1.3 | Employee 01 | Enter Employee 01's allow-listed persona email, leave pay-stub notices ticked, tick the **Terms and Privacy** checkbox if shown, tap **Create account**. Complete password + emailed verification code. | Clerk prompts to **set up two-step sign-in** (required for every user since Dec 5). | ☐ Pass ☐ Fail | |
| P1.4 | Employee 01 | Complete **two-step sign-in setup** on the phone: enroll **SMS text code** (or optional authenticator app), save the **backup codes** in the persona vault (never on the phone's unencrypted notes), and optionally add a device **passkey** (Face ID / Touch ID / fingerprint) *after* SMS is enrolled. | Employee 01 lands on **Home** with **Latest pay**. *(If a pre-enrollment session shows **Complete two-step sign-in**, sign out and back in with the new code/passkey.)* | ☐ Pass ☐ Fail | |
| P1.5 | Employee 01 | **New device / fresh session:** Open the phone's **other browser** or a **Private/Incognito tab** (or a second phone) and sign in at `https://harborfinch.shimizu-technology.com`. | Clerk checks the new device and requires your **second factor** (SMS code, passkey with SMS enrolled, or backup code) before showing pay. | ☐ Pass ☐ Fail | |

---

## 2. Phone install (Home Screen) and offline privacy

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P2.1 | Employee 01 | **Install on phone:** On **iPhone Safari**, tap Share → **Add to Home Screen**. On **Android Chrome**, tap ⋮ menu → **Add to Home screen** / **Install app**. | Home Screen icon uses Harbor Finch Kitchen's logo/monogram and name (never a generic browser icon or wrong company). | ☐ Pass ☐ Fail | |
| P2.2 | Employee 01 | Close the browser and launch the app from the **Home Screen icon**. Check all tabs (**Home**, **Pay**, **Taxes**, **My info**, **Help**). | Opens cleanly in standalone view with safe-area padding (no overlap with notch/home bar and no horizontal scroll). | ☐ Pass ☐ Fail | |
| P2.3 | Employee 01 | Turn on **Airplane Mode** and tap **Pay** or **Download PDF**. Turn Airplane Mode back off. | Shows **`"No internet connection"`** / **`"For your privacy, your pay isn't saved on this phone. Connect to Wi-Fi or data to see it."`** Zero pay figures or PDFs cached offline (`web/src/employee/StateScreens.tsx:90-96`). | ☐ Pass ☐ Fail | |

---

## 3. Printed sign-up codes and lockout recovery

Uses the staff-issued printed sheets from Desktop D3.5.

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P3.1 | Employee 07 | On the phone, open the address printed on Employee 07's sheet (`https://harborfinch.shimizu-technology.com`) and tap **Set up your account**. | Shows **Sign-up code** input (`"The 10-letter code on the sheet from your manager."`). | ☐ Pass ☐ Fail | |
| P3.2 | Employee 07 | **Lockout [Stop on fail]:** Enter Employee 07's 10-letter code with a **wrong** date of birth **5 times in a row**. | Every attempt shows the exact same generic message (never revealing whether the code, DOB, or SSN-4 was wrong). After attempt 5, sign-up pauses for 24 hours. | ☐ Pass ☐ Fail | |
| P3.3 | Employee 07 | After staff unlocks Employee 07 on desktop (D3.6), enter the right 10-letter code, DOB, and SSN-4. Finish sign-up with persona email + emailed code (instead of password) + two-step setup. | Lands on **Home** with Employee 07's pay. | ☐ Pass ☐ Fail | |
| P3.4 | Employee 03 | Sign up Employee 03 with Employee 03's printed code + two-step setup. Then try entering Employee 03's **same** printed code a second time in a private tab. | First sign-up succeeds and lands on **Home**. Reusing the used code is refused with the generic error. | ☐ Pass ☐ Fail | |

---

## 4. Old, replaced, and expired invites

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P4.1 | Employee 01 | **Replaced invite [Stop on fail]:** Tap the **old** invite link from before Resend (Desktop D3.3) on the phone. | Refused with the generic error (never states whether an account exists). | ☐ Pass ☐ Fail | |
| P4.2 | Employee 09 | **Expired invite [Stop on fail]:** If Employee 09's unused invite is 14+ days old, tap it on the phone (otherwise mark `Pending` with date issued). | Refused with the generic error. After staff clicks **Resend invite**, the replacement link works. | ☐ Pass ☐ Fail | |

---

## 5. Wrong company and wrong person negative checks

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P5.1 | Employee 11 (Catering) | **Wrong company link [Stop on fail]:** Take Employee 11's Catering invite link, replace the host with `harborfinch.shimizu-technology.com`, and open it on the phone. | Generic failure message. Zero Catering data appears on the Kitchen host. | ☐ Pass ☐ Fail | |
| P5.2 | Employee 01 (Kitchen) | **Wrong company sign-in [Stop on fail]:** Open `https://harborfinch-catering.shimizu-technology.com` and sign in as Kitchen-only **Employee 01**. | Shows **`"The employee app isn't available right now"`** or **`"Your access has ended"`** — never Employee 01's Kitchen pay. | ☐ Pass ☐ Fail | |
| P5.3 | Employee 06 / 07 | **Wrong person [Stop on fail]:** Try Employee 07's printed code with Employee 01's DOB/SSN-4, OR open Employee 01's invite link and enter Employee 06's DOB/SSN-4. | Same generic refusal message both times. | ☐ Pass ☐ Fail | |

---

## 6. Dual roles and two employers

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P6.1 | Client Manager / Employee 10 | **Dual role claim [Stop on fail]:** Open Employee 10's email invite on the phone → tap **Already have an account? Sign in** → sign in with **Client Manager's** login and two-step code → enter DOB + SSN-4 → complete fresh second-factor check → **Add access**. | Lands on Employee 10's **Home**. Client Manager's desktop Payroll portal login still works with the same two-step enrollment. | ☐ Pass ☐ Fail | |
| P6.2 | Client Manager / Employee 10 | Open **My info → Home address → Request a change** and submit a new address. | Request shows pending. On desktop (D4.5), Client Manager cannot self-approve it. | ☐ Pass ☐ Fail | |
| P6.3 | Employee 06 | **Two employers [Stop on fail]:** Sign up from Employee 06's Kitchen invite, then open Employee 06's Catering invite and claim with the same login. Open `harborfinch.shimizu-technology.com`, then open `harborfinch-catering.shimizu-technology.com`. | One login works on both hosts. Kitchen host shows **only** Kitchen pay/branding; Catering host shows **only** Catering pay/branding. | ☐ Pass ☐ Fail | |

---

## 7. Pay stubs, QuickBooks history, and W-2GU download

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P7.1 | Employee 01 | On **Home**, check **Latest pay** and **Hide amounts** → reload page → tap **Show amounts**. | Take-home pay hides cleanly and stays hidden across reload until **Show amounts** is tapped. | ☐ Pass ☐ Fail | |
| P7.2 | Employee 01 & Employee 02 | Open **Pay** → open latest check → compare every line against the printed/staff stub from Desktop D2.2. Tap **Download PDF** on the phone. | Earnings (hours × rate, tips separate on Employee 02), taxes (never labeled "Federal"), deductions, net pay, and YTD match **to the cent**. PDF opens cleanly on the phone with SSN last 4 only. | ☐ Pass ☐ Fail | |
| P7.3 | Employee 08 & Employee 05 | As **Employee 08**, open the corrected check (D2.4). As **Employee 05**, open **Pay → All pay stubs**. | Employee 08's new stub is marked **Corrected** and the original shows replaced. Employee 05 sees pay from before and after rehire in one list. | ☐ Pass ☐ Fail | |
| P7.4 | Employee 02 | Open **Pay → All pay stubs** → scroll to **From QuickBooks records** → open the check posted in D2.5 → tap **View original stub (PDF)**. | Original QuickBooks PDF opens on the phone; other QB checks show no "View original" link. | ☐ Pass ☐ Fail | |
| P7.5 | Employee 01 & Employee 08 | **W-2GU download [Stop on fail]:** Open **Taxes** as Employee 01 → tap **Download W-2GU (PDF)**. Repeat as Employee 08 (withdrawn in D2.6). Check Employee 01's inbox for the W-2 notice. | Employee 01 gets Copy B & C PDF with truncated SSN and sees `"Your paper copy is mailed to your home address."` Employee 08 sees `"A corrected form is being prepared."` with no PDF. Notice email subject is **`IMPORTANT TAX RETURN DOCUMENT AVAILABLE`** with zero amounts/SSN. | ☐ Pass ☐ Fail | |

---

## 8. Contact updates (second-factor step-up), address change, and Help

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P8.1 | Employee 01 | Wait >10 minutes after sign-in (or re-open session). Open **My info → Change mobile phone**, enter a new test number, tap **Save phone**. Test canceling once, then complete with a fresh second factor. | Prompts for a **fresh second factor** (SMS code, passkey with SMS enrolled, or authenticator — never password alone). Canceling leaves number unchanged; completing saves `"Phone number saved."` | ☐ Pass ☐ Fail | |
| P8.2 | Employee 01 | **My info → Home address → Request a change** → submit a new address → tap **Edit request** and adjust ZIP → save. Verify you cannot submit a second pending request, and cannot edit **Legal name** or **SSN**. | Current and requested addresses show side by side; edit updates the pending request; Legal name and SSN direct employee to `"Contact Cornerstone"`. | ☐ Pass ☐ Fail | |
| P8.3 | Employee 01 | After Client Manager approves the request on desktop (D4.4), reload **My info** on the phone. Also add and remove an **Emergency contact**. | Shows `"Your new address was approved."`, updated address, and `"Your W-2 will be mailed here."` Emergency contact add/remove works cleanly. | ☐ Pass ☐ Fail | |
| P8.4 | Employee 01 | Open **Help** on the phone. Sign out and tap **Can't sign in?** on the sign-in screen. | Signed-in **Help** shows Harbor Finch Kitchen's Help contacts with tap-to-call/email, Common questions, and Terms/Privacy links. Signed-out **Can't sign in?** shows generic `"ask your manager"` wording with **no** named personal contacts. | ☐ Pass ☐ Fail | |

---

## 9. Former access, rehire, and revoke

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P9.1 | Employee 03 | **Former access [Stop on fail]:** After staff terminates Employee 03 (D6.1), sign in on the phone. Check **Home**, **Pay**, **Taxes**, and **My info**. | Shows **`"You're viewing your past pay"`**. Stubs and W-2GU are read-only; **Next payday** never shows; **Taxes** notes paper copy goes to last address on file; phone/email/address edits are blocked/not offered. | ☐ Pass ☐ Fail | |
| P9.2 | Employee 03 | **Rehire:** After staff reactivates Employee 03 and prints a new code (D6.2), open the code on the phone and sign in fresh. | Shows **Welcome back** / **Turn my account back on** using the same login; old and new stubs appear in one list; pre-termination sessions no longer work. | ☐ Pass ☐ Fail | |
| P9.3 | Employee 07 | **Revoke [Stop on fail]:** Stay signed in on the phone while staff clicks **Revoke access** on desktop (D6.3). Tap **Pay** or **Home**. | Immediate **`"Your access has ended"`** screen. Signing in again shows no pay. | ☐ Pass ☐ Fail | |

---

## 10. Paper fallback and the stop path on phone

| # | Persona | Step | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| P10.1 | Employee 01 | **Paper fallback check:** Confirm that (a) **Taxes** states paper W-2GU is mailed as usual, (b) `delivery_consent` stays off for live clients (no forced paperless switch), and (c) paper check/stub from Desktop D2.3 matches the phone stub to the cent. | Paper remains active and identical to the app; employee is never forced off paper. | ☐ Pass ☐ Fail | |
| P10.2 | Employee 01 | **Stop path [Stop on fail]:** Stay signed in on the phone while `org_admin`/`super_admin` turns **`employee_portal_enabled` OFF** on desktop (D7.2). Wait ~1 minute and reload the phone app. | Phone shows **`"The employee app isn't available right now"`** and **`"Your pay stubs still come the usual way."`** (with `"Ask your manager at Harbor Finch Kitchen"`). | ☐ Pass ☐ Fail | |
| P10.3 | Employee 01 | After desktop turns `employee_portal_enabled` back **ON** (D7.2), tap **Try again** / reload on the phone. | Pay screens return normally with **no** new invite and **no** re-sign-up. | ☐ Pass ☐ Fail | |

---

## Sign-off

| Field | Value |
|---|---|
| Phone rows passed / failed / pending | |
| Issues raised (IDs) | |
| Reviewer verdict (`Accept` / `Accept with issues` / `Reject`) | |
| Reviewer signature (Cornerstone preparer or checker) & date (ChST) | |
| Cornerstone CPA / Qualified Individual G8a internal review signature & date (ChST) | |

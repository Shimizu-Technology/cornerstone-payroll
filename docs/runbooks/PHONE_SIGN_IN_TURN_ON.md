# Turning on phone sign-in

Phone sign-in lets an employee with no email use the employee app: printed code, phone number and password, then a text code. It is off for every company until staff turn it on, and it needs **no change to Clerk's sign-in settings in production**. Why it works this way: `docs/EMPLOYEE_APP_PHONE_SIGN_IN.md` (§4, §15).

> **Rehearsed on Clerk's development instance on Dec 18, 2026 (§11 there), not yet in production.** Finish step 0 first.

## 0. Before the first company

- [x] The rehearsal in §11 passed, with `REQUIRE_MFA` on (Dec 18, 2026).
- [ ] Production has `REQUIRE_MFA=true`. Phone sign-up stays off without it.
- [ ] The cost is agreed. **Guam is $0.10 a text.** One sign-in a week is about $0.43 per employee a month, about $17 for 40 people.
- [ ] Northern Mariana Islands (+1 670) stays off. To add it, get Clerk's answer on reach and price, add it to Clerk's SMS allowlist, then set `PHONE_SIGN_IN_REGIONS=US,GU,MP` on the API.
- [ ] The owner has approved turning it on.

## 1. Check Clerk's settings (read only)

Cornerstone Payroll app, **Production** instance. Change nothing; stop and ask if anything differs.

- **Phone → Sign-in with phone: off.** If this is ever turned on, Clerk resets phone-only accounts' passwords by text. Payroll then refuses every phone login, within about 2 minutes.
- **Multi-factor → SMS verification code: on.**
- **Phone → Manage allowlist settings:** United States and Guam selected.
- **Restrictions → Access mode: Invite-only.**

## 2. Try it without turning it on

In a shell on the production API service:

```bash
bin/rails phone_sign_in:check
```

This makes one throwaway Clerk account with a fictional number, checks that sign-up would work and that a text code can't replace the password, and deletes the account. No text is sent. It prints `READY` or `NOT READY` with the reason. If it logs that it couldn't delete the test account, delete that Clerk user by hand.

It has only been run on the development instance. If production Clerk refuses the fictional number, it says `NOT READY` and the setting can't be turned on; that needs a code change, not a workaround.

## 3. Turn it on for one company

1. Pick one company that isn't a demo and already uses the employee app.
2. Open the company's **Operating profile**, turn on **Employees can sign in with a phone number**, and save. Saving runs the step 2 check again and stops with the reason if it fails. From the first company on, the shared employee app address also offers a phone number to everyone there.
3. With one employee in person, print a sign-up code from their **Employee app** panel. The sheet says they can use a phone number. They choose **Use my phone number instead**, pick a password, sign in with both, and enter the text code. They have 1 hour to finish; after that they start again with the same checks.
4. Confirm the panel shows **Signs in with phone ending** and the right last 4 digits, and that they can sign out and back in with **Sign in with my phone number**.
5. Watch the audit log for `mfa_required_denied` from phone logins, and Clerk's SMS usage, for a week before adding a company.

## 4. Roll back

**One company:** turn the company setting off, choosing **today** as the effective date. Today is offered when this is the only change being saved, even in the middle of a pay period. New phone sign-ups and existing phone logins both stop at once. If a later version of the operating profile is already scheduled, today isn't offered: turn the employee app off for that company instead (**Turn employee app on or off**), which stops email logins there too. Turning phone sign-in on again lets the same logins back in, but like other changes it starts with a draft pay period. Email users aren't affected, and nothing changes in Clerk.

**Every company:** turn it off for each company that has it.

Employees with phone logins need another way to see their pay while it's off, so tell their manager first.

**One employee's phone is lost or compromised:** an organization admin uses **Replace phone login** in the Employee app panel after checking who the person is in person.

**An employee is stopped after too many tries:** it clears at the top of the hour. A phone they have signed in on before has its own count, so wrong guesses from elsewhere don't stop it. If `[PhoneSignIn] Everyone's sign-in limit is reached` appears in the logs, someone is guessing from many places: consider turning the setting off.

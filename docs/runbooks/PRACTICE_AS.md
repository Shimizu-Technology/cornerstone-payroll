# Practice as

**Related docs:** [QA Agent accounts](QA_AGENT_ACCOUNTS.md) · [MFA rollout](../rollout/MFA_ROLLOUT_RUNBOOK.md)

**Practice as** lets a super admin open a practice (demo) company as one of its people: a manager, a view-only owner, an employee or a contractor. Everything that person can do works, including approving payroll and signing a form, and no sign-in code is asked for. It works only at demo companies. It doesn't turn two-step sign-in off for anyone.

## Use it

1. Sign in as yourself, with your code.
2. Open the demo company, then **Settings → Demo access → Practice as…**.
3. Click a person. A new tab opens as them, with a bar that says who you're practicing as.
4. Click **Stop practicing** when you're done. A session also ends by itself after 8 hours.

Someone is greyed out when they have no login yet, or when their login reaches anything besides this demo company.

## How it stays away from real companies

The new tab never holds the super admin's sign-in. It holds a practice pass: a random token, kept only in that tab, whose digest is in `practice_sessions`. Two places accept one (`PracticePassSignIn`): the staff API and the employee portal. Everything else reads it as an invalid token and answers 401.

On every request the server checks again that:

- the session is open and not past 8 hours;
- the person who started it is still an active super admin;
- the company is a demo, active, and in an active organization;
- the person's login still reaches this company and nothing else;
- the request comes from the right web address.

A session answers for its own company only. A request that names another company or organization in its headers gets a 401, and access given to the person while a request runs isn't used until the next one is checked. An employee's session opens that employee's own link, even when their login holds two at the same company.

Checking what a login reaches looks for Tax portal links one organization at a time, because each organization's Tax rows can be read only in its own scope. That is one query per organization on every request made while practicing, so it gets slower as firms are added.

If anything fails, the answer is 401. There is no other sign-in to fall back to.

In the browser, `web/src/support/practice.ts` reads the pass from the address, clears the tab's storage, and keeps the pass there. Clerk isn't loaded in that tab, nothing is tracked, and a refused pass shows "This practice session has ended." New portal messages don't arrive live while practicing; they show when the page is opened again.

Changes to the person's password, email, phone or two-step sign-in are refused, and nothing in a session changes a Clerk account. Demo email limits apply as usual.

## What the activity log shows

Each entry made while practicing names both people, such as "Marisol (practice, by Ana Cruz)". `audit_logs.practice_session_id` holds the session and `real_user_id` the super admin. Forms signed in a session store the digest of `sess_practice_<id>` as their session reference, where Clerk's id would be.

## Rolling back

Roll back the code and leave the table: nothing else reads it. To end every open session at once, set `ended_at` on the open rows of `practice_sessions`.

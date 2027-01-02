# QA Agent Accounts

**Related docs:** [Release notes](RELEASE_NOTES.md) · [Write maintenance](WRITE_MAINTENANCE.md) · [Practice as](PRACTICE_AS.md)

> **Privacy rule:** This repository is public. Never put a QA Agent email address, the email pattern, user IDs, passwords, authenticator secrets or recovery codes in Git, PRs or chat.

## What they are

QA Agent accounts are production logins owned by our testing agents, not by a person. Leon approved them on December 13, 2026. They let an agent sign in to production and test real screens without Leon's phone for the second sign-in step.

Every QA Agent login shares one email pattern that only the operator knows. The pattern always contains `+qa-`. The guard below uses it to find all of them.

## The rules

- **Demo companies only.** A QA Agent login may reach only companies marked as demo. It never reaches a real client's company, employees or documents.
- **No admin roles.** Allowed roles are client, manager, employee app, time supervisor and tax client. Super admin, organization admin, admin, accountant and Tax-only staff are never allowed.
- **Managers use explicit assignments.** A manager without explicit company assignments falls back to its home company, so every QA manager must have them.
- **No Tax staff access.** A QA Agent login never holds an active Tax staff access grant.
- **Tax portal links to demo organizations only.** A QA Agent login never has a Tax Client Portal link, invited or active, to an organization that isn't a demo.
- **Authenticator app for the second step.** Each login signs in with a password and an authenticator app code, not a text message.
- **Secrets stay in the operator Mac's Keychain.** Passwords and authenticator secrets live only there. They never go in a file, a repository, a ticket or a chat.

## Check them with the guard

The guard is read-only. It writes nothing, records no audit entries and sends no email. It prints one line per matching login with its ID, role, whether it is active and the companies it can reach, and never the email address.

From the API shell (for example the Render shell for the production web service), pass the pattern at run time:

```bash
bin/rails 'qa_agents:verify[<pattern>]'
# or
PATTERN='<pattern>' bin/rails qa_agents:verify
```

The last line is `QA_AGENTS_OK=yes` when every rule holds. Otherwise it prints `QA_AGENTS_OK=no`, one `FAIL` line per problem, and exits with a non-zero status.

The guard also fails when:

- the pattern is blank or does not contain `+qa-` (so `%` alone can't check every user);
- the pattern matches no users (so a typo can't pass);
- a login holds an unexpired grant to a non-demo company, even one it can't use yet;
- an employee-app login has a link that isn't revoked to an employee of a non-demo company;
- a login has a Tax Client Portal link that isn't revoked to a non-demo organization, even if that organization's portal is off today, including an invitation not yet redeemed that was sent to the login's address.

Run it after creating or changing a QA Agent login, and before any agent test run in production.

## Skip Clerk's "prove you're human" box for a test run

Clerk sometimes shows a robot check on the sign-in page, which stops an automated browser. A Clerk testing token skips that box for a short time. It skips nothing else: the password and the two-step code still apply. Leon approved it for QA and practice logins on January 2, 2027.

```bash
umask 077
bin/rails 'qa_agents:testing_token[<pattern>]' | sed -n 's/^TESTING_TOKEN=//p' > "$HOME/.qa-testing-token"
test -s "$HOME/.qa-testing-token" && echo saved
```

The task runs the guard above first and stops if any login fails it. It prints when the token expires to the screen. Starting Rails also writes a few lines, so the `sed` keeps only the token for the file. No "saved" at the end means there is no token: read the error above it. The activity log records that a token was made, when it expires and which login IDs were checked, never the token.

The token isn't tied to a person. Anyone holding it can skip the robot check on our sign-in page, so:

- Use it only to sign in as a QA Agent or practice login.
- Keep it in a file only you can read (mode 600, which `umask 077` gives).
- Delete the file when the run ends.
- Never paste it in a chat, a ticket, a PR or a command that gets logged.

Once signed in as a super admin, **Practice as** opens a demo company's people without signing in as each one. See [Practice as](PRACTICE_AS.md).

## Switch them all off at once

1. Sign in as an admin and open **Users & access** (formerly **User Management**).
2. For each QA Agent login, choose **Deactivate**.
3. For each one, also choose **Reset two-step sign-in** so the authenticator app enrollment is removed.
4. Run the guard again. Deactivated logins still appear, with `active=no`.

To turn one back on later, activate it and enroll a new authenticator secret, stored in the operator Mac's Keychain.

## Before a Clerk instance move

The Clerk cutover preflight (`api/app/services/clerk_cutover/preflight_service.rb`) refuses to pass while any Clerk user has an authenticator app enrolled. QA Agent logins do. Before any future Clerk instance move, deactivate these accounts and reset their two-step sign-in, then run the preflight.

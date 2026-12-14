# Move a demo company into an existing demo organization

Use this runbook to move a demo company out of one organization and into another organization that already exists and is marked demo. The company keeps its id, payroll history, employees, demo logins, approved demo addresses, employee app links and paired kiosks. The destination keeps its own plan, primary company and firm defaults.

> **Check undo before you apply.** Moving a company back runs the same transfer in the other direction, and that is impossible in two cases:
>
> - **The source is a live organization.** The reverse move needs a demo destination, so a demo company hosted in a live organization can't come back with this tool.
> - **The destination has no primary company.** The moved company becomes the destination's primary company, and a primary company can't be moved out.
>
> The preview reports `reverse_transfer_possible` and the `not_reversible` warning code. When it is `false`, agree on a written recovery plan before running `DRY_RUN=false`, for example a database restore point or rebuilding the demo.

The move runs through `OrganizationCompanyTransfer` with `destination_organization:`, called by the rake task `operations:demo_org:transfer_company`. The platform admin company transfer (`Api::V1::Admin::OrganizationsController#transfer_company`) is unchanged and still creates a new organization. It can't target an existing one.

## What the transfer refuses

The preview lists every blocker, and the transfer re-checks all of them under the organization locks. Nothing changes while any blocker remains.

- The company must be a demo company and not a practice copy. A live client never moves into a demo organization.
- The destination must be an active demo organization, and it can't be the company's current organization. A demo company never moves into a live organization this way.
- The company can't be the source organization's primary company, and the source must have another primary company for its staff to fall back to.
- Invoices don't move. Run the preview without a billing profile. Source invoices and recipients that still point at the company stay in the source, unlinked from it.
- An open company switch that needs an organization module (for example Firm Operations) moves only if the destination's plan already includes that module. Otherwise turn the switch off first.
- Tax Practice client links and company Website sites must be removed first, as on the new-organization path.
- Home logins must be demo logins (client, employee app, time supervisor) or staff. Any other home login needs reassigning first.
- Invited, active and former employee app links on the company must belong to, or be routed to, logins that move with it. This applies to both the linked login and the login an invitation is routed to.
- Moving logins can't hold invited, active or former employee app links on other companies in the source.
- Active time-only grants on the company must belong to moving logins, and moving logins can't hold active time-only grants for other companies.
- Revoked links and grants are history and never block.
- Pending employee app sign-in revocations from a demo stop must finish first.
- Work-hour links in the source that point at the company or its employees must be unlinked first.
- The existing new-organization checks still apply: a company finance book, invoices or assistant sessions in another organization, a linked practice copy, and client logins assigned to other companies.

## What moves and what stays

| Item | Result |
| --- | --- |
| Company, payroll records, employees, timekeeping, kiosks, sites, shifts and punches | Moves. These tables are keyed by company only, so their rows don't change. |
| Company audit history | Rehomed by `rehome_company_audit_logs`, which also writes an `audit_logs#rehomed` row. |
| Company entitlement versions | Move to the destination. The destination's own organization entitlement isn't touched. |
| Client, employee app and time supervisor home logins | Move to the destination. Only the active company assignments of `client` and `time_supervisor` logins are kept. Every other assignment to the company is removed. On kept assignments, grantors who stay behind are replaced by the operator (a super admin). |
| Today's activity rollups for moving logins | Move to the destination, so today's visits count there. Earlier days stay with the source. |
| Approved demo addresses and "Only allow listed addresses" | Stay with the company. Who added or changed them is cleared when that person stays in the source. |
| Portal notification events for the company | Move to the destination, so notices reach the moved logins. |
| Source staff whose home company was this company | Stay in the source and move to the source's primary company. Their assignments to this company are removed. |
| Destination primary company | Kept. If the destination has none, the moved company becomes it. |
| Destination finance books | Never changed. A finance book can't link to a demo company. |
| Firm defaults | Copied from the source only if the company reads firm defaults, the destination has no firm-default rows, and no other destination company reads them. Otherwise the destination's own defaults apply, and the preview warns. |
| Demo shape conversion history | Stays recorded under the source. The preview warns that it can't be reverted after the move. |

## Before you start

1. Confirm the release that contains this task is live on the API service.
2. Collect the ids you need from the admin screens or a read-only console query: the demo company, its current (source) organization, the destination organization, and your own super admin user. Keep them out of tickets and chat. Record them only in the operator log.
3. Sign in as an org admin of the destination and note which staff can already see which companies. You'll compare this afterwards.
4. Make sure no one is running payroll or editing settings for the company during the move.
5. Read the undo warning at the top of this page and confirm the recovery plan if the preview says `reverse_transfer_possible: false`.

## 1. Preview

Open a shell on the payroll API service and run from the `api/` directory. `DRY_RUN` defaults to `true`, so this run changes nothing.

```sh
COMPANY_ID=<demo company id> \
DESTINATION_ORGANIZATION_ID=<destination organization id> \
ACTOR_ID=<your super admin user id> \
bin/rails operations:demo_org:transfer_company
```

The task prints one JSON line containing only ids, counts, fixed values and issue codes. It never prints names, email addresses, legal names, invoice numbers or error text. To match a code to its full message, see `OrganizationCompanyTransfer::ISSUE_CODES`.

- `"status": "ready"` exits 0.
- `"status": "blocked"` exits 1, lists `blocker_codes`, and also writes `{"status":"failed","error":"blocked",...}` to stderr. A blocked preview never moves anything, even with `DRY_RUN=false`.
- Bad input exits 1 with `"error": "invalid_input"` and the variable name. Ids must be positive whole numbers written as plain digits. `DRY_RUN` must be unset, `true` or `false`, exactly.

Check the preview before going on:

- `status` is `ready` and `blocker_codes` is empty. Fix each listed blocker in the app, then preview again.
- `destination_mode` is `existing_demo_organization`, `destination_demo` is `true`, and `destination_status` is `active`.
- `reverse_transfer_possible` is `true`, or you have a recovery plan.
- `destination_primary_company` is `kept`, or `set_to_company` if the destination has no primary company yet.
- `switches_kept_open` lists the switches that stay on because the destination's plan includes their module.
- `firm_defaults` is `none`, `copy` or `destination`. Read `warnings` for what that means for this company.
- `home_users_to_move`, `staff_home_users_to_rehome` and `assignments_to_remove` match what you expect.
- Record the `source_organization_id`. You need it to apply.

## 2. Transfer

Run the same command with `DRY_RUN=false` and the source organization id from the preview. The task checks the preview again and moves the company in one transaction only if nothing blocks it.

```sh
COMPANY_ID=<demo company id> \
DESTINATION_ORGANIZATION_ID=<destination organization id> \
ACTOR_ID=<your super admin user id> \
EXPECTED_SOURCE_ORGANIZATION_ID=<source organization id from the preview> \
DRY_RUN=false \
bin/rails operations:demo_org:transfer_company
```

Expect `"status": "transferred"` and exit 0. Any non-zero exit means nothing changed. The stderr line names an `error` (`blocked`, `conflict`, `invalid_input`, `not_found`, `actor_not_active_super_admin` or `record_invalid`) and, for a conflict, its `issue_codes`. If the company moved since the preview, the conflict code is `source_changed` or `company_moved`. Start again from the preview.

To move several companies, run the preview and transfer for each one in turn. Each transfer locks both organizations in ascending id order, so two operators moving companies in opposite directions wait for each other instead of deadlocking.

## 3. Verify

Check each item for every company you moved.

1. **Audit trail.** In the source organization's audit log, find `organizations#company_transferred_out` for the company. In the destination's, find `organizations#company_transferred_in`. Both carry `destination_mode: existing_demo_organization` in their metadata. The company's earlier history now appears under the destination.
2. **Org admin access.** Sign in as a destination org admin. The moved company appears in the company switcher next to the destination's own companies. Source staff no longer see it.
3. **Accountant, manager and admin access.** These roles see a company only once assigned to it. In the destination, assign the staff who should work on the moved company, then sign in as one of them and confirm the company opens.
4. **Client logins.** Sign in as one of the company's client logins (an approved demo address). The portal opens on the same company with the same documents.
5. **Employee app logins.** Sign in to the employee app as a moved worker. Their pay stubs and time history appear as before.
6. **Time supervisor.** If the company has a demo time supervisor, sign in and confirm the company still appears for review.
7. **Kiosk pairing.** On a kiosk paired to the company, start a worker session. It should open without re-pairing. In the company's timekeeping settings, the device still shows as paired to the same site.
8. **Demo access settings.** In the company's Settings → Demo access, the approved addresses and the "Only allow listed addresses" switch are unchanged.
9. **Switches.** The switches listed under `switches_kept_open` are still on, and the destination's plan page shows the module that covers them.

## Rollback and re-runs

There is no automatic undo. A reverse move is possible only when the original source is a demo organization and the destination already had a primary company (see the warning at the top). When it is possible, run this runbook again in the other direction: preview with the old source as `DESTINATION_ORGANIZATION_ID`, then transfer with the current organization as `EXPECTED_SOURCE_ORGANIZATION_ID`. The same blockers apply. Expect these differences after a round trip:

- Source staff assignments to the company were removed and must be granted again.
- Assignment grantors who stayed behind remain replaced by the operator.
- The record of who added an approved demo address stays cleared.
- Firm defaults copied into the destination stay there.
- Demo shape conversion history stays under the original source, so a revert works again only after the company is back in that organization.

A re-run that finds the company already in the destination refuses with "Destination is the company's current organization" and changes nothing. A transfer that fails partway rolls back completely, because every step runs in one database transaction.

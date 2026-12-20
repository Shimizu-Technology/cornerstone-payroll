# Turn on electronic Form W-9 (and W-4) signing for one company

Merging or deploying the code opens nothing. Real companies stay on paper until someone follows these steps. Get the owner's approval for the named company first, and keep it in the private rollout record, not in this repository.

Guam DRT has not confirmed that it accepts electronic forms. We rely on a recorded in-house position ([finalization package](../legal/M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md)). The app says "In-house position (DRT not confirmed)". Never put an in-house reference in `drt_confirmation_reference` or `W4_DRT_ANSWER_REFERENCE`: those mean DRT answered.

## Electronic W-9 for one company

### 1. Approve the signing wording (once, for all companies)

Run the preview in the Payroll API's production environment. It writes nothing:

```bash
VERSION=2024-03-final-2026-12-20 bin/rails w9_ceremony:approve
```

Check these lines:

- **Database** is the production database you meant.
- **SHA-256** is `edeba931388506582acc79fe740a83e7aa971ceff94770a962071cc83d3f7c75`.
- **Basis** says in-house position (DRT not confirmed).
- **Real companies with Digital W-9 on** is `none`. The wording is shared, so recording it opens signing at once for every company listed. Turn Digital W-9 off for any company that isn't approved. That also hides its paper W-9 uploads and review queue.

Then record it:

```bash
VERSION=2024-03-final-2026-12-20 ACTOR="<who is running this>" \
  CONFIRM=2024-03-final-2026-12-20 bin/rails w9_ceremony:approve
```

If an approved company already has Digital W-9 on, also set `OPENS_FOR_COMPANY_IDS=<id>`. The task refuses unless the ids match its list exactly. Running it again changes nothing. Demo companies move to the approved wording too. Someone who is partway through signing a demo form may have to review it again.

### 2. Turn on Digital W-9 for the company

In **Modules** for that company, turn on **Digital W-9** (`hr.w9_digital`). Enter the walkthrough result. An administrator must do this with a second factor verified in the last 10 minutes. No script can do it for a real company.

### 3. Verify

1. Run the preview again. It should say the wording is already recorded, name it as the wording in use, and list only the approved company.
2. Open a 1099 contractor in that company. **Send digital W-9 request** should show the send form, not the notice about approved signing wording.
3. Open a contractor in a company that isn't approved. It should offer no digital request.
4. Confirm the audit log has `w9_ceremony#approved` and the module change.

Don't send a test request to a real contractor.

### 4. Roll back

Turn **Digital W-9** off for the company in **Modules**, with a reason. New requests and signing stop at once, including links already sent. Paper W-9 uploads and the W-9 review queue are hidden too. Signed forms and their records stay. Collect paper forms until it's back on.

The approved wording row can't be edited or deleted. It opens nothing while the switch is off. To change the wording, publish a new version. Don't roll back the database migration: it refuses once the row exists.

## Electronic W-4

W-4 wording is recorded per company and per signing mode. Do self-service first. Assisted signing carries more audit risk and comes last.

1. Set `W4_AGENCY_POSITION_REFERENCE=docs/legal/M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md` on both the Payroll API and the employee API. Both must carry the same setting, or the self-service check fails. If Guam DRT answers later, set `W4_DRT_ANSWER_REFERENCE` on both too. This applies to every company. Each company still needs its own wording and switches.
2. Preview, then record the wording. Use the version for the form year offered today. The 2027 versions are refused until the final 2027 form is in the app.

   ```bash
   COMPANY_ID=<id> KIND=self_service VERSION=self-service-2026-final-2026-12-20 bin/rails w4_ceremony:approve
   # To record it, add: ACTOR="<who is running this>" CONFIRM="<the company's exact name>"
   ```

   | Wording | SHA-256 |
   |---|---|
   | `self-service-2026-final-2026-12-20`, `self-service-2027-final-2026-12-20` | `83e33033bd4497efb103b01896185056a11cd51048971363d8e2f740f5cc927d` |
   | `assisted-in-person-2026-final-2026-12-20`, `assisted-in-person-2027-final-2026-12-20` | `a63ef4bf06b7b00b6d7d5e5205c3cf11895458ea71f63fa17bf099f083aa9763` |

3. Follow [Electronic W-4 go-live](../rollout/M5_TURN_ON_PLAN.md) for the remaining checks, the switch and rollback. The task prints the go-live checks as that service sees them.

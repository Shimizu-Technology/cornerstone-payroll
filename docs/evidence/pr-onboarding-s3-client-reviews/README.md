# Onboarding slice 3: client manager form reviews (screenshots)

Taken at 1280 px and 390 px by `web/e2e/public-client-form-reviews.spec.ts` against a local web build with a mocked API and made-up data ("Example Client Co", "Contractor 01", "Employee 01"). Taxpayer IDs are synthetic and masked. No real client, worker or pay data appears.

| File | Shows |
| --- | --- |
| `01-client-w9-queue-*.png` | A client manager's W-9 review list (client API). |
| `02-client-paper-w9-apply-*.png` | A paper W-9 the manager can apply: the signed scan is the evidence. No full-copy button on a paper form. |
| `03-client-esigned-w4-staff-only-*.png` | An e-signed W-4 without signer evidence: the manager can open it or mark it invalid, but Apply is gone and the page says "Cornerstone will review this one." |
| `04-client-full-copy-reason-*.png` | A full (unmasked) copy asks the manager for a reason first. The API also asks for their own fresh second sign-in step. |
| `05-staff-w9-tin-replacement-*.png` | Staff view: a W-9 that replaces the taxpayer ID on file shows both last fours and needs a tick and a reason; the IRS TIN check status is shown. |

Regenerate: `E2E_WEB_PORT=4191 E2E_EMPLOYEE_WEB_PORT=4192 E2E_SCREENSHOT_DIR=$PWD/../docs/evidence/pr-onboarding-s3-client-reviews npx playwright test e2e/public-client-form-reviews.spec.ts --project=public` from `web/`.

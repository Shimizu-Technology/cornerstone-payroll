# Wave 6 retest, small fixes

Chromium ran the public Playwright project against fictional businesses, people, and amounts at 390 × 844 and 1280 × 900. The before captures use `65e13c614d`. The after captures use the code in this PR.

| Screen | 390 before | 390 after | 1280 before | 1280 after |
| --- | --- | --- | --- | --- |
| Payroll header and Approve & commit | [Before](before-390-approval.png) | [After](after-390-approval.png) | [Before](before-1280-approval.png) | [After](after-1280-approval.png) |
| Pay period list | [Before](before-390-payroll-list-approval.png) | [After](after-390-payroll-list-approval.png) | [Before](before-1280-payroll-list-approval.png) | [After](after-1280-payroll-list-approval.png) |
| Who can record a yes | [Before](before-390-record-client-yes.png) | [After](after-390-record-client-yes.png) | [Before](before-1280-record-client-yes.png) | [After](after-1280-record-client-yes.png) |
| Hours before loans | [Before](before-390-hours-first.png) | [After](after-390-hours-first.png) | [Before](before-1280-hours-first.png) | [After](after-1280-hours-first.png) |
| What happens to typed hours | [Before](before-390-typed-hours-choice.png) | [After](after-390-typed-hours-choice.png) | [Before](before-1280-typed-hours-choice.png) | [After](after-1280-typed-hours-choice.png) |
| Taxes by payday month | [Before](before-390-taxes-by-month.png) | [After](after-390-taxes-by-month.png) | [Before](before-1280-taxes-by-month.png) | [After](after-1280-taxes-by-month.png) |
| Agency due dates and the Guam DRT draft | [Before](before-390-tax-due-dates.png) | [After](after-390-tax-due-dates.png) | [Before](before-1280-tax-due-dates.png) | [After](after-1280-tax-due-dates.png) |
| Focus from How this client runs | [Before](before-390-file-format-focus.png) | [After](after-390-file-format-focus.png) | [Before](before-1280-file-format-focus.png) | [After](after-1280-file-format-focus.png) |
| Employee app business | [Before](before-390-employee-app-login.png) | [After](after-390-employee-app-login.png) | [Before](before-1280-employee-app-login.png) | [After](after-1280-employee-app-login.png) |
| Payday checklist | [Before](before-390-payday-checklist.png) | [After](after-390-payday-checklist.png) | [Before](before-1280-payday-checklist.png) | [After](after-1280-payday-checklist.png) |
| Last day, client manager | [Before](before-390-last-day-manager.png) | [After](after-390-last-day-manager.png) | [Before](before-1280-last-day-manager.png) | [After](after-1280-last-day-manager.png) |
| Last day, view-only client | [Before](before-390-last-day-viewer.png) | [After](after-390-last-day-viewer.png) | [Before](before-1280-last-day-viewer.png) | [After](after-1280-last-day-viewer.png) |

## What changed

1. The staff header led with “Approved” and put the client’s answer beside it. The header, list, and approval step now lead with the client’s answer and label the firm’s step separately. List actions are available while the client answer loads, and the header keeps the approval link beside other notices. A firm approval on the client’s behalf names the firm as the actor.
2. The Commit explanation and the review card both said a firm admin could record a yes. The review card names admins from the account team when the login can read it. Otherwise it directs staff to their firm admin.
3. Linked loan repayments came before the desktop hours worksheet. The hours worksheet now comes first. The phone keeps its per-person hours controls.
4. The recalculation dialog named hours sources on the buttons. For manual entry, it now says whether the hours just typed will be used or discarded.
5. Taxes owed showed an all-paydays balance. Month subtotals now group those balances and credits by payday in cents. Agency headings show the earliest upcoming entered or estimated date and the earliest overdue entered date. Past estimates are named separately, and staff can open Due-date estimates for more paydays. The DRT draft appears in the summary for paydays without a staff-entered date.
6. The file formats link scrolled to the long Edit Client form. It now puts the Payroll file formats heading below the sticky header and focuses the portal format control once. Pressing Space changes the focused checkbox and keeps focus. Save, Cancel, and opening another client do not repeat the jump.
7. Employee app accounts appeared as “Portal Employee.” Each row now says “Employee app” and shows the business if its name is in the loaded lists.
8. The search result said “Payday checklist” and the settings tab said “Close-out checklists.” The firm page and tab now use the search name and explain when changes appear on a pay run.
9. The pending request appeared in Change requests. The employee page now gives the last day and names the firm that will act. It covers both active and inactive employees, including view-only profiles.
10. [PR #1621](https://github.com/Shimizu-Technology/cornerstone-payroll/pull/1621) already implements the shared date input cap. The native month segment has no reliable cross-browser focus control, so this PR leaves native date entry to the browser.

## Verification

- The public Chromium runs covered 66 distinct cases across seven specs. The 16-case rerun passed both widths for approval guidance, the hours worksheet and choice, tax dates, and file-format focus.
- Reviewed all 48 PNGs. The keyboard cases exercised hours input focus, the typed-hours choice, the file-format checkbox, checklist search, and the client last-day form.
- The Python quality-script suite passed 178 tests from the worktree. The browser and frontend checks ran in the isolated Mac mini folder. They used mocked data and did not need a PostgreSQL server.
- TypeScript and ESLint with zero warnings passed. The full Vitest run passed all 741 files, with 9,630 passing tests and 5 expected failures.

## Round-two review

Ten new unit cases and seven new Chromium cases exposed their respective regressions on `a24aeaf319`. The two same-payday estimate cases passed there and now cover the later rule that a staff-entered date replaces the estimate for that payment. The file-format screenshots were retaken at both widths. They show the heading below the sticky header and the portal format checkbox focused. The tax and last-day captures were also refreshed to show the updated wording.

TypeScript and ESLint passed. Vitest passed all 741 files with 9,642 passing tests and five expected failures. The public Chromium run and the pagination rerun together passed all 73 affected cases. All 178 Python quality checks passed.

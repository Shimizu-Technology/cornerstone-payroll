# Staff payday retest

The before screenshots use `65e13c614d`. The after screenshots use this PR.
Playwright ran on the Mac mini at 390 × 844 and 1280 × 900. The browser
served fictional payroll records and intercepted requests locally.

| Screen | Before · 390 | After · 390 | Before · 1280 | After · 1280 |
| --- | --- | --- | --- | --- |
| Paychecks first list | [390](before-390-lost-check.png) | [390](after-390-lost-check.png) | [1280](before-1280-lost-check.png) | [1280](after-1280-lost-check.png) |
| Compare with last payday | [390](before-390-compare.png) | [390](after-390-compare.png) | [1280](before-1280-compare.png) | [1280](after-1280-compare.png) |
| Print checks without a printer | [390](before-390-print-setup.png) | [390](after-390-print-setup.png) | [1280](before-1280-print-setup.png) | [1280](after-1280-print-setup.png) |
| New Bonus pay period | [390](before-390-bonus.png) | [390](after-390-bonus.png) | [1280](before-1280-bonus.png) | [1280](after-1280-bonus.png) |
| Corrective paycheck | [390](before-390-corrective-paycheck.png) | [390](after-390-corrective-paycheck.png) | [1280](before-1280-corrective-paycheck.png) | [1280](after-1280-corrective-paycheck.png) |
| Draft payroll actions | [390](before-390-empty-menu.png) | [390](after-390-empty-menu.png) | [1280](before-1280-empty-menu.png) | [1280](after-1280-empty-menu.png) |
| Unpaid taxes | [390](before-390-tax-receipt.png) | [390](after-390-tax-receipt.png) | [1280](before-1280-tax-receipt.png) | [1280](after-1280-tax-receipt.png) |
| Commit | [390](before-390-commit.png) | [390](after-390-commit.png) | [1280](before-1280-commit.png) | [1280](after-1280-commit.png) |
| Employee overview | [390](before-390-staff-notes.png) | [390](after-390-staff-notes.png) | [1280](before-1280-staff-notes.png) | [1280](after-1280-staff-notes.png) |

The Paid history close-ups show both date fields at [390 pixels](after-390-paid-history.png)
and [1280 pixels](after-1280-paid-history.png).

The browser tests open dialogs and links by keyboard, check focus on close
or jump, verify printable check selections, and submit a fictional EFTPS
receipt to the existing recording endpoint fixture.

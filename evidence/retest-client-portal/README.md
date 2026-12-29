# Client portal retest fixes: before and after

Made-up firm (Tasa Bookkeeping), restaurant and people, with every API call mocked. "Before" is the head of #1610 (`c4b4f8470f`), "after" is this branch. Each screen is shown at 390 and 1280 wide.

| Item | Screen | Before | After |
| --- | --- | --- | --- |
| 1 | Sent file, with a second choice: wrong file, right one coming | [390](before-390-wrong-file-choice.png) · [1280](before-1280-wrong-file-choice.png) | [390](after-390-wrong-file-choice.png) · [1280](after-1280-wrong-file-choice.png) |
| 1 | After that choice: the request reads Still needed, with the wrong file marked | [390](before-390-wrong-file-marked.png) · [1280](before-1280-wrong-file-marked.png) | [390](after-390-wrong-file-marked.png) · [1280](after-1280-wrong-file-marked.png) |
| 2 | Approve tapped before the box: says what to do, moves to the box | [390](before-390-approve-tap.png) · [1280](before-1280-approve-tap.png) | [390](after-390-approve-tap.png) · [1280](after-1280-approve-tap.png) |
| 3 | After approving: "Payroll you approved", firm finishing, final copy before payday | [390](before-390-approved.png) · [1280](before-1280-approved.png) | [390](after-390-approved.png) · [1280](after-1280-approved.png) |
| 4 | Send a message from a payroll opens the box about that payroll, button says Send | [390](before-390-compose-from-payroll.png) · [1280](before-1280-compose-from-payroll.png) | [390](after-390-compose-from-payroll.png) · [1280](after-1280-compose-from-payroll.png) |
| 6 | Pending W-4 in Change requests: "checking this, nothing for you to do", new subtitle | [390](before-390-change-requests-w4.png) · [1280](before-1280-change-requests-w4.png) | [390](after-390-change-requests-w4.png) · [1280](after-1280-change-requests-w4.png) |
| 7 | Give a coworker access (new page; before, no such page) | [390](before-390-give-coworker-access.png) · [1280](before-1280-give-coworker-access.png) | [390](after-390-give-coworker-access.png) · [1280](after-1280-give-coworker-access.png) |
| 8 | Side menu shows More below when it runs past the screen | [390](before-390-menu.png) · [1280](before-1280-menu.png) | [390](after-390-menu.png) · [1280](after-1280-menu.png) |
| 9 | Tips sheet says Excel file, not workbook | [390](before-390-tips-sheet-replace.png) · [1280](before-1280-tips-sheet-replace.png) | [390](after-390-tips-sheet-replace.png) · [1280](after-1280-tips-sheet-replace.png) |
| 11 | Row invite: Sending the invite, never Not invited beside it | [390](before-390-row-invite.png) · [1280](before-1280-row-invite.png) | [390](after-390-row-invite.png) · [1280](after-1280-row-invite.png) |

Items 5 (one paper W-4 makes one request) and 10 (the year cost line) are checked by request specs and screen tests, not pictures.

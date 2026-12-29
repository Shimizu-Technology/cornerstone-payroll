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

## Round 2

"Before" is the first push of this PR (`5dfe1e6065`), "after" is this head. Same made-up data, every API call mocked.

| Item | Screen | Before | After |
| --- | --- | --- | --- |
| 7 | Approved by a coworker: names them, never "You approved" | [390](r2-before-390-approved-by-coworker.png) · [1280](r2-before-1280-approved-by-coworker.png) | [390](r2-after-390-approved-by-coworker.png) · [1280](r2-after-1280-approved-by-coworker.png) |
| 7 | Approved by the firm for the client: says so | [390](r2-before-390-approved-by-firm.png) · [1280](r2-before-1280-approved-by-firm.png) | [390](r2-after-390-approved-by-firm.png) · [1280](r2-after-1280-approved-by-firm.png) |
| 7 | Payday already past: no promise about it | [390](r2-before-390-approved-past-payday.png) · [1280](r2-before-1280-approved-past-payday.png) | [390](r2-after-390-approved-past-payday.png) · [1280](r2-after-1280-approved-past-payday.png) |
| 10 | Row invite whose status can't be read for 2 minutes: says so, with Check again (round 3 picture below) | [390](r2-before-390-row-invite-unreadable.png) · [1280](r2-before-1280-row-invite-unreadable.png) | [390](r2-after-390-row-invite-unreadable.png) · [1280](r2-after-1280-row-invite-unreadable.png) |
| 11 | Year cost: replaced in round 3, see below | [390](r2-before-390-year-cost-late-start.png) · [1280](r2-before-1280-year-cost-late-start.png) | [390](r3-after-390-year-cost.png) · [1280](r3-after-1280-year-cost.png) |
| 12 | More below sits flush at the bottom (staff menu, phone drawer) | [390](r2-before-390-menu-tag.png) · [1280](r2-before-1280-menu-tag.png) | [390](r2-after-390-menu-tag.png) · [1280](r2-after-1280-menu-tag.png) |
| 12 | Keyboard focus down the menu: the focused link is never under the tag | [390](r2-before-390-menu-focus.png) · [1280](r2-before-1280-menu-focus.png) | [390](r2-after-390-menu-focus.png) · [1280](r2-after-1280-menu-focus.png) |
| 13 | Send a message with a file request waiting: reply box open, cursor in it | [390](r2-before-390-compose-with-request.png) · [1280](r2-before-1280-compose-with-request.png) | [390](r2-after-390-compose-with-request.png) · [1280](r2-after-1280-compose-with-request.png) |

At 200% zoom on a 1280x800 laptop the menu box is about 110px tall, too short for the tag without covering the focused link, so the tag doesn't show there (the browser test checks every focused link stays wholly in view).

## Round 3

"After" is this head; "before" is the round 2 picture, linked above. Same made-up data, every API call mocked.

| Item | Screen | Before | After |
| --- | --- | --- | --- |
| 3 | Year cost: one sentence from the first payday counted, "Counts paydays from Jan 13, 2026 on. Earlier paydays aren't included." No schedule guess. | [390](r2-before-390-year-cost-late-start.png) · [1280](r2-before-1280-year-cost-late-start.png) | [390](r3-after-390-year-cost.png) · [1280](r3-after-1280-year-cost.png) |
| 6 | Row invite unread for 2 minutes: the "Sending invites" panel says it couldn't confirm too, with Check again, and no line still says invites are going out | [390](r2-after-390-row-invite-unreadable.png) · [1280](r2-after-1280-row-invite-unreadable.png) | [390](r3-after-390-row-invite-unreadable.png) · [1280](r3-after-1280-row-invite-unreadable.png) |

Items 1, 5, 7 and 8 (finalize versions, paper W-4 kept as invalid with a scan, malformed states, wrong-file ID) are checked by request specs and screen tests, not pictures. Item 4's page wording for a plan without portal messages is checked by screen tests.

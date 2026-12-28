# Check-link verification

Playwright Chromium on the Mac mini. All names, check numbers, and amounts are fictional.

The before images use main at `2143e5b7e6` with the regression tests applied. The after images use the changes in this PR. Each pair shows the same viewport after opening the same check link. All eight captures were inspected.

| Scenario | Width | Before | After |
| --- | ---: | --- | --- |
| Close Lost check with Escape | 390 | [Before](before/linked-lost-check-closed-390.png) | [After](after/linked-lost-check-closed-390.png) |
| Close Lost check with Escape | 1280 | [Before](before/linked-lost-check-closed-1280.png) | [After](after/linked-lost-check-closed-1280.png) |
| Follow a payment link in a read-only workspace | 390 | [Before](before/read-only-linked-payment-390.png) | [After](after/read-only-linked-payment-390.png) |
| Follow a payment link in a read-only workspace | 1280 | [Before](before/read-only-linked-payment-1280.png) | [After](after/read-only-linked-payment-1280.png) |

On main, Escape closed Lost check without focusing the linked row. The read-only view opened the payment list at the top. After the change, Escape focuses the linked row, and the read-only view brings the outlined row into view.

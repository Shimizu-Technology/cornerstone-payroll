# Small screen verification

Playwright Chromium on the Mac mini. All names, check numbers, and amounts are fictional.

The before images use main at `2143e5b7e6` with the regression tests applied. The after images use the changes in this PR. Each pair shows the same viewport and the same steps. All captures were inspected. The "Unused fixture endpoint" notice in the import before pictures comes from the test's stand-in server, not the app.

| Scenario | Width | Before | After |
| --- | ---: | --- | --- |
| Close Lost check with Escape | 390 | [Before](before/linked-lost-check-closed-390.png) | [After](after/linked-lost-check-closed-390.png) |
| Close Lost check with Escape | 1280 | [Before](before/linked-lost-check-closed-1280.png) | [After](after/linked-lost-check-closed-1280.png) |
| Follow a payment link in a read-only workspace | 390 | [Before](before/read-only-linked-payment-390.png) | [After](after/read-only-linked-payment-390.png) |
| Follow a payment link in a read-only workspace | 1280 | [Before](before/read-only-linked-payment-1280.png) | [After](after/read-only-linked-payment-1280.png) |
| Import Revel hours when the client already sent files | 390 | [Before](before/import-revel-hours-390.png) | [After](after/import-revel-hours-390.png) |
| Import Revel hours when the client already sent files | 1280 | [Before](before/import-revel-hours-1280.png) | [After](after/import-revel-hours-1280.png) |
| Client portal home for a client of another firm | 390 | [Before](before/client-home-firm-390.png) | [After](after/client-home-firm-390.png) |
| Client portal home for a client of another firm | 1280 | [Before](before/client-home-firm-1280.png) | [After](after/client-home-firm-1280.png) |

On main, Escape closed Lost check without focusing the linked row. The read-only view opened the payment list at the top. After the change, Escape focuses the linked row, and the read-only view brings the outlined row into view.

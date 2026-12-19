# Payment form: start from a saved payee or template

Screenshots from `web/e2e/public-payment-form-saved-pickers.spec.ts` (public Playwright project), run against a local Vite server with a mocked API. Every name, amount and number is made up.

| Step | 1280 px | 390 px |
| --- | --- | --- |
| Picker open: active templates and saved payees only (a deactivated template and payee are left out) | `01-picker-open-1280.png` | `01-picker-open-390.png` |
| "Monthly GRT" picked: payee, type, period and memo filled in, amount typed by hand | `02-template-prefilled-1280.png` | `02-template-prefilled-390.png` |
| Memo edited after the pick, then Clear: the form asks first | `03-clear-asks-first-1280.png` | `03-clear-asks-first-390.png` |

The same run checks there is no sideways scrolling at either width, and that the saved payment goes through the normal create request with the edited memo and no template or payee reference.

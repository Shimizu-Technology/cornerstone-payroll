# Card payments for tax fees (design, Dec 22, 2026)

**Goal.** Tax clients pay cash today. For the 2027 season (1,000+ returns) they can also pay by card, on the office reader or online. Design only.

## 0. Gate: can a Guam business use Stripe?

Probably not on its own. Stripe's help page on outlying territories says a US business must be in the 50 states, D.C. or Puerto Rico, and that "any other US territory or possession" is unsupported. Guam falls under that rule.

The owner already has a reader, so an account may exist. **Before any build, get Stripe's answer in writing**: whose account, where it's registered, and whether Terminal and payouts work for a Guam office. A mainland entity just to qualify is the owner's attorney's call, not our workaround. The code sits behind a small provider adapter, so if Stripe says no, a processor that serves Guam can replace it (the reader can't).

## 1. Where payments live

**Recommendation: the Invoice Center, not tax-only.** A card payment becomes an `InvoicePayment` (method `card`) through `InvoicePaymentService.record!`, which already locks the invoice, refuses overpayment and writes an `InvoiceEvent`. The tax return then updates its amount paid using the logic of today's manual `sync_payment`, moved into a service the webhook also calls. Payroll-client billing gets card payments for free. A return needs a linked, issued invoice first, so Phase 1 adds one staff action: "Create invoice and pay link".

## 2. Online

**Use Checkout Sessions.** Payment Links have fixed prices with no tie to an invoice. Elements puts card fields on our page and widens PCI scope. Hosted Checkout keeps us at SAQ A.

- **Our own stable link.** Each issued invoice gets `/pay/<token>`: random, stored as a digest, like the W-9 and W-4 links. Opening it creates a fresh Checkout Session for the current balance (`invoice_id` in metadata), so emailed links never go stale.
- **Where it appears.** A "Pay balance" button in the portal, "Copy pay link" and "Email pay link" on the invoice and on the return, and a "balance due" line in status emails once that slice lands.
- **Receipts.** Stripe's email receipt, plus ours in the portal.
- **Partial payments.** Full balance by default; staff can set an amount due now.
- **Refunds.** Billing-authorized staff refund from the invoice (idempotency key); `charge.refunded` posts it. A full refund reverses the payment; a partial one reverses it and re-records the amount kept.
- **Webhook posting.** The endpoint is `/api/v1/integrations/stripe_events`, built like `EmailEventsController`: raw body, size cap, masked params, and a 404 while `STRIPE_WEBHOOK_SECRET` is unset.
  - `Stripe::Webhook.construct_event` checks the signature and a 5-minute timestamp tolerance, which stops replays.
  - Each event id is stored once before we return a 2xx, then handled in a job.
  - A unique `(provider, provider_payment_id)` on `invoice_payments` stops a retried event from posting twice.
  - Events handled: `checkout.session.completed`, `payment_intent.succeeded`, `charge.refunded`, `charge.dispute.created` and `payout.paid`.
  - If cash was taken meanwhile, the overpayment is refused and lands in an **Unapplied card payments** list with a staff alert.
- **Reconciliation.** A nightly job compares 3 days of Stripe charges and refunds with `invoice_payments` and flags mismatches.
- **Deposit report.** Payouts arrive net of fees. Per payout, a CSV gives gross, fees, refunds, net and the invoices paid (Balance Transactions API by payout).

## 3. In person

| Reader | Connects via | From our web app? |
|---|---|---|
| WisePOS E, S700/S710 (smart) | Wi-Fi or Ethernet | **Yes**, through the server-driven integration |
| M2 (Bluetooth) | iOS or Android SDK in a native app | No, because we have no native app |
| WisePad 3 | Same as M2, sold outside the US | No. Owning one also hints the account isn't a US account. |

**Smart reader setup.** Create a Terminal Location (office address), register the reader with its on-screen code, and save its id in settings. Use server-driven mode, not the JS SDK: the browser never talks to the reader, so no SDK and no Chrome local-network prompt.

**Front desk, on any laptop or tablet.** Press "Charge on reader" on the return. The server sends a `card_present` PaymentIntent to the reader, the client taps or inserts, and the screen updates when the webhook posts. "Cancel" clears the reader. **With an M2**, buy an S700 ($299) rather than build a native app before tax season.

**Offline.** The server-driven integration and the JS SDK can't take card payments offline. When the internet is down, take cash or a check, or send a pay link later.

## 4. Account and keys

**Recommendation: Cornerstone's own account, not Connect.** Connect adds per-client onboarding and liability for other businesses' disputes, and no client has asked. Billing payroll clients works from Cornerstone's own account. Revisit only if a client wants to collect its own customers' payments through us.

The keys live only in Render env, never in chat, the repo or logs:

- `STRIPE_API_KEY`, a **restricted** key. It can write Checkout Sessions, PaymentIntents, Refunds and Terminal readers, and read Events, Balance Transactions and Payouts.
- `STRIPE_WEBHOOK_SECRET`.

Staging uses test keys, its own webhook and the simulated reader. Live keys only after a full test-mode rehearsal.

## 5. Fees and surcharges

Stripe's US list prices (stripe.com/pricing, read Dec 22, 2026):

| Payment | Fee |
|---|---|
| Online card | 2.9% + 30¢ |
| Card on the reader | 2.7% + 5¢ |
| International card | +1.5% |
| Card number typed in | +0.5% |
| ACH | 0.8%, capped at $5 |
| Dispute | $15 |
| Refund | Free, but the original fee isn't returned |

A $300 fee costs $9.00 online or $8.15 on the reader. **To be confirmed with Stripe:** the account's actual rates, and whether cards issued in Guam count as domestic.

**Surcharge (owner's decision). We recommend none.** Visa caps a surcharge at 3% or the actual cost, whichever is lower. No card network allows one on debit or prepaid cards, and Checkout can't tell those apart before charging. Guam's surcharge law is unconfirmed. Building the cost into fees is simpler.

## 6. Security and compliance

- **No card data stored.** We keep only Stripe ids, card brand, last 4 digits and the fee.
- **PCI scope.** Checkout keeps online payments at SAQ A, and the readers encrypt card data on the device.
- **Audit.** Staff actions write `tax_audit_logs` or `InvoiceEvent`, and webhook posts record a system actor, "Stripe".
- **One new table, `payment_provider_events`**, holding the event id, type, object id, organization, status and processed time, with no payload. It's classified in `api/lib/rls_tables.rb` like `email_provider_events`, with the count assertions bumped. Everything else is new columns.
- **§7216.** Pay emails and Stripe metadata say only "Cornerstone invoice INV-1042", the amount, and the line item "Professional services". They never include a tax year, a form, a refund, a return status or an SSN. Whether sharing email and amount with a processor needs more goes on the CPA's review-later list (non-blocking).

## 7. Phased plan

**Phase 0, now (owner):** Stripe's written answer on Guam, the account and the reader model. We need it by **Jan 9** to make Feb 6.

**Phase 1, before Feb 6: online links and webhook posting.** Size L, about 8–10 build days plus QA.

1. Gem, provider adapter, `invoice_payments` columns and unique index, `payment_provider_events` with RLS, and the signed webhook.
2. The `/pay/<token>` page, Checkout, posting through `InvoicePaymentService`, and the shared tax-return sync service.
3. Staff actions, the portal "Pay balance" button, and the §7216-safe pay email.
4. Refunds, Unapplied card payments, dispute alerts, and nightly reconciliation.
5. Deposit report, plus the runbook `docs/runbooks/STRIPE_PAYMENTS_TURN_ON.md` (test rehearsal, then live keys).

**Phase 2, mid-February: card reader.** Size M with a smart reader, about 4–5 days.

1. Location and reader settings, and server-driven "Charge on reader" with cancel.
2. Front-desk polish: on-screen status, receipts, and clear messages when the reader is offline.

## 8. Questions only the owner can answer

1. Which reader is it? The model is printed on the label underneath.
2. Whose name and address is the Stripe account in, and will Stripe confirm a Guam office is supported?
3. Do we add a card surcharge, or build the cost into fees?
4. Which bank account should card payouts go to?
5. What's the refund policy (full, partial, none after filing), and who may issue refunds?

Sources (read Dec 22, 2026): [Stripe: outlying territories](https://support.stripe.com/questions/stripe-availability-for-outlying-territories-of-supported-countries), [Stripe pricing](https://stripe.com/pricing), [Terminal readers](https://docs.stripe.com/terminal/payments/setup-reader), [Terminal JS SDK](https://docs.stripe.com/terminal/sdk/js), [Terminal for POS partners (offline)](https://docs.stripe.com/extensibility/terminal-for-pos-partners).

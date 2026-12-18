import { useState, type ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { PayeePicker, type PickedPayee } from '@/components/checks/PayeePicker';
import { TemplatePicker } from '@/components/checks/TemplatePicker';
import type { CheckPaymentPrefill } from '@/services/check-payees';

// The saved payee and template pickers on their own, as the payment form will
// use them once it is rebuilt: pick a template or a payee, see what it fills in.

let root: Root | null = null;

function PaymentPickersHarness({ templatePayeeId }: { templatePayeeId?: number }): ReactNode {
  const [payee, setPayee] = useState<PickedPayee | null>(null);
  const [prefill, setPrefill] = useState<CheckPaymentPrefill | null>(null);
  return (
    <main className="mx-auto max-w-xl space-y-5 p-4 sm:p-8">
      <h1 className="font-display text-2xl font-extrabold text-neutral-950">New payment (picker preview)</h1>
      <section className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
        <TemplatePicker
          payeeId={templatePayeeId}
          onPrefill={(next) => {
            setPrefill(next);
            if (next) setPayee({ id: next.check_payee_id, name: next.payable_to, default_check_type: next.check_type });
          }}
        />
        <PayeePicker value={payee} onChange={setPayee} />
      </section>
      <section aria-label="Filled in" className="rounded-2xl border border-dashed border-neutral-300 p-4 text-sm text-neutral-700">
        <p data-testid="harness-payee">Payable to: {payee?.name ?? '—'}</p>
        <p data-testid="harness-memo">Memo: {prefill?.memo ?? '—'}</p>
        <p data-testid="harness-description">Description: {prefill?.description ?? '—'}</p>
      </section>
    </main>
  );
}

/** templatePayeeId offers only that payee's templates, as a form with a payee already chosen would. */
export function mountPaymentPickersHarness({ templatePayeeId }: { templatePayeeId?: number } = {}): void {
  let container = document.querySelector<HTMLDivElement>('[data-testid="payment-pickers-harness-root"]');
  if (!container) {
    container = document.createElement('div');
    container.dataset.testid = 'payment-pickers-harness-root';
    container.className = 'fixed inset-0 z-50 overflow-y-auto bg-neutral-50';
    document.body.appendChild(container);
  }
  root ||= createRoot(container);
  root.render(<PaymentPickersHarness templatePayeeId={templatePayeeId} />);
}

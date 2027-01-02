import type { ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { NonEmployeeChecksPanel } from '@/components/checks/NonEmployeeChecksPanel';

// The pay run's Non-Employee Checks panel against made-up records: a vendor
// check and, once "Make income tax check" is pressed, a FIT deposit draft with
// no number. Saving its number first asks before the next check number moves.
// With manualDeposit, a hand-entered Treasurer of Guam deposit draft (no FIT
// marker) is already listed; with conflictOnSave, saving names the check that
// already uses the number. With paidFit, the pay run's FIT deposit check is
// already paid without a number (history, nothing to fill in).
// window.__panelHarnessCalls counts the requests.

let root: Root | null = null;

const base = {
  pay_period_id: 8, company_id: 1, line_items: [], print_count: 0, voided: false, payment_method: 'check',
  payment_period_type: 'pay_period', edit_count: 0, created_at: '2026-12-05T00:00:00Z', updated_at: '2026-12-05T00:00:00Z',
  version: '2026-12-05T00:00:00.000000Z',
};
const vendor = { ...base, id: 42, payable_to: 'Harbor Finch Supply', amount: 84.5, check_type: 'vendor', check_number: '3140', check_status: 'unprinted' };
const fitDraft = {
  ...base, id: 43, payable_to: 'Treasurer of Guam', amount: 412.4, check_type: 'tax_deposit', auto_generated_type: 'fit_deposit',
  check_number: null, check_status: 'unprinted', memo: 'FIT Withholding · PPE 11/30/2026 · Form 500',
};

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
}

const manualDeposit = {
  ...fitDraft, id: 44, auto_generated_type: null, amount: 412.4, memo: 'Guam income tax withheld · PPE 11/30/2026',
};

const paidFit = {
  ...fitDraft, printed_at: '2026-12-06T00:00:00Z', paid_at: '2026-12-07T00:00:00Z', check_status: 'paid',
};

interface HarnessOptions { manualDeposit?: boolean; conflictOnSave?: boolean; paidFit?: boolean }
type HarnessCalls = { generate: number; saves: number };
declare global { interface Window { __panelHarnessCalls?: HarnessCalls } }

function installFetch({ manualDeposit: withManual = false, conflictOnSave = false, paidFit: withPaidFit = false }: HarnessOptions): void {
  let generated = false;
  let saves = 0;
  const calls: HarnessCalls = { generate: 0, saves: 0 };
  window.__panelHarnessCalls = calls;
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    const method = (init?.method || 'GET').toUpperCase();
    if (url.includes('/generate_fit_check')) {
      calls.generate += 1;
      generated = true;
      return json({ message: 'FIT tax deposit check saved as a draft without a number. Enter and confirm its check number before printing.',
        check_id: 43, check_number: null, created: true, number_assigned: false });
    }
    if (url.includes('/non_employee_checks/next_check_number')) return json({ suggested_check_number: '3147', next_check_number: 3146 });
    if (url.includes('/check_numbers') && method === 'PATCH') {
      saves += 1;
      calls.saves = saves;
      if (conflictOnSave) {
        const message = 'Check number 3147 is already used by the GRT check for November 2026 (#03147). Use a different number.';
        return json({ code: 'check_number_conflict', error: message, conflict: { number: '3147', kind: 'payment', live: true,
          description: 'the GRT check for November 2026 (#03147)', message,
          link: { path: '/checks-payments?payment=31', label: 'Open that check' } } }, 422);
      }
      if (saves === 1) {
        return json({ code: 'next_check_number_advance_confirmation_required',
          error: 'Next check number will change from 3146 to 3148. Confirm to save these check numbers.',
          current_next_check_number: 3146, proposed_next_check_number: 3148 }, 409);
      }
      return json({ updated_count: 1, check_print_queue: { items: [], meta: {} } });
    }
    if (url.includes('/non_employee_checks')) {
      if (withPaidFit) return json({ non_employee_checks: [vendor, paidFit] });
      return json({ non_employee_checks: withManual ? [vendor, manualDeposit] : generated ? [vendor, fitDraft] : [vendor] });
    }
    if (url.includes('/companies/1')) return json({ company: { id: 1, name: 'Harbor Finch Demo', check_stock_type: 'bottom_check' } });
    return json({});
  };
}

function renderHarness(element: ReactNode): void {
  let container = document.querySelector<HTMLDivElement>('[data-testid="non-employee-checks-panel-harness-root"]');
  if (!container) {
    container = document.createElement('div');
    container.dataset.testid = 'non-employee-checks-panel-harness-root';
    container.className = 'min-h-screen bg-neutral-50 p-3 sm:p-6';
    document.body.replaceChildren(container);
  }
  root ||= createRoot(container);
  root.render(element);
}

export function mountNonEmployeeChecksPanelHarness(options: HarnessOptions = {}): void {
  installFetch(options);
  renderHarness(
    <MemoryRouter>
      <FeedbackProvider>
        <div className="mx-auto max-w-5xl">
          <NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" payDate="2026-12-05" />
        </div>
      </FeedbackProvider>
    </MemoryRouter>,
  );
}

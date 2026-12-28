import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ChecksPanel } from '@/components/payroll/ChecksPanel';
import type { PayPeriod } from '@/types';

// The pay run's Checks tab against made-up paychecks, to show the line above
// "Record all as issued". The spec answers the checks list with page.route.
export function mountChecksPanelHarness(): void {
  const host = document.createElement('div');
  host.className = 'p-4';
  document.body.replaceChildren(host);
  createRoot(host).render(
    <MemoryRouter>
      <FeedbackProvider>
        <div className="mx-auto max-w-5xl">
          <ChecksPanel payPeriod={{ id: 8, company_id: 1, status: 'committed', pay_date: '2026-12-31' } as PayPeriod} />
        </div>
      </FeedbackProvider>
    </MemoryRouter>,
  );
}

import { useState, type ReactNode } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router';
import { UnifiedCheckPrintDialog } from '@/components/checks/UnifiedCheckPrintDialog';
import { CompanyProvider } from '@/contexts/CompanyContext';
import { AuthProvider, useOptionalAuth } from '@/contexts/AuthContext';
import { PayRunSourceFreshness } from '@/pages/pay-periods/pay-run/PayRunSourceFreshness';

// W-F hold rule screens against a mocked API: the print dialog, or the pay
// run's time check with its confirm dialog. The signed-in role comes from the
// mocked /auth/me.
const payPeriod = { id: 703, company_id: 1, status: 'committed' as const, updated_at: '2026-11-20T00:00:00Z' };

function PayRun(): ReactNode {
  const auth = useOptionalAuth();
  return (
    <main className="mx-auto max-w-3xl p-4 sm:p-6">
      <h1 className="mb-4 text-xl font-semibold text-neutral-950">Pay run · Nov 1 to Nov 14, 2026 (demo data)</h1>
      <PayRunSourceFreshness payPeriod={payPeriod} placement="release"
        canApprovePlan={auth?.hasCapability('approve_late_time_correction') === true}
        canConfirmTime={auth?.hasCapability('confirm_payroll_time_source') === true} />
    </main>
  );
}

function PrintDialog(): ReactNode {
  const [open, setOpen] = useState(true);
  return <UnifiedCheckPrintDialog open={open} companyId={1} payPeriodId={703} onOpenChange={setOpen} onPackageGenerated={(): void => undefined} />;
}

export function mountPayrollHoldHarness(view: 'print' | 'payrun'): void {
  const container = document.createElement('div');
  container.dataset.testid = 'payroll-hold-harness-root';
  document.body.appendChild(container);
  createRoot(container).render(
    <MemoryRouter>
      <AuthProvider><CompanyProvider>{view === 'print' ? <PrintDialog /> : <PayRun />}</CompanyProvider></AuthProvider>
    </MemoryRouter>
  );
}

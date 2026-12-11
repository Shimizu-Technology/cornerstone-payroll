import { useCallback, useState, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowRight, Info } from 'lucide-react';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { useIsTaxAdmin } from '@/components/tax/TaxPracticeContext';
import { OperationAssignmentsView } from '@/components/tax/operations/OperationAssignmentsView';
import { OperationCyclesView } from '@/components/tax/operations/OperationCyclesView';
import { OperationTasksView } from '@/components/tax/operations/OperationTasksView';
import { OperationTemplatesView } from '@/components/tax/operations/OperationTemplatesView';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { PAYROLL_RUN_BOARD_PATH, TAX_OPERATIONS_PATH } from '@/lib/tax-practice';

type View = 'tasks' | 'checklists' | 'templates' | 'assignments';
const VIEWS: { value: View; label: string; adminOnly?: boolean }[] = [
  { value: 'tasks', label: 'Tasks' },
  { value: 'checklists', label: 'Checklists' },
  { value: 'templates', label: 'Templates', adminOnly: true },
  { value: 'assignments', label: 'Client assignments', adminOnly: true },
];

const cyclePath = (cycleId: number) => `${TAX_OPERATIONS_PATH}?view=checklists&cycle=${cycleId}`;

/** The message shown until the server has the Operations Boards. */
export function OperationsUnavailable(): ReactElement {
  return (
    <section aria-labelledby="operations-unavailable-title" className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-8">
      <h2 id="operations-unavailable-title" className="text-lg font-bold text-neutral-950">Operations Boards aren’t available yet</h2>
      <p className="mt-2 text-sm leading-6 text-neutral-700">
        This part of Tax Practice is still being switched on for your organization. Nothing is lost; check back after the next update.
      </p>
    </section>
  );
}

/**
 * Recurring non-payroll work (bookkeeping, compliance, general and custom):
 * each person's and the firm's tasks, generated checklists, the templates
 * behind them and which clients get them (those two are for Tax admins
 * only; other staff see just the daily work). Payroll runs stay on the
 * Payroll Run Board; staff who can't open Payroll get a note instead of a
 * link. Migrated payroll checklists show here read-only.
 */
export function TaxOperations(): ReactElement {
  const auth = useOptionalAuth();
  const isTaxOnly = auth?.user?.role === 'tax_only';
  const isAdmin = useIsTaxAdmin();
  const views = VIEWS.filter((item) => isAdmin || !item.adminOnly);
  const [params, setParams] = useSearchParams();
  const view = views.some((item) => item.value === params.get('view')) ? params.get('view') as View : 'tasks';
  const [unavailable, setUnavailable] = useState(false);
  const markUnavailable = useCallback(() => setUnavailable(true), []);

  return (
    <div className="mx-auto max-w-6xl space-y-5">
      <div>
        <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Recurring work</h1>
        <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
          Recurring client work like monthly bookkeeping and GRT filings, as checklists. All dates and times are Guam time.
        </p>
      </div>
      {isTaxOnly ? (
        <div role="note" className="flex gap-3 rounded-2xl border border-neutral-200 bg-white p-4">
          <Info aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-primary-700" />
          <p className="text-sm leading-6 text-neutral-700">
            <span className="font-bold text-neutral-950">Looking for Payroll Checklists?</span>{' '}
            Payroll runs are managed in Cornerstone Payroll by your payroll admin. Ask them if a payroll step needs you.
          </p>
        </div>
      ) : (
        <div className="flex flex-col gap-3 rounded-2xl border border-primary-200 bg-primary-50/50 p-4 sm:flex-row sm:items-center sm:justify-between">
          <div className="min-w-0">
            <p className="text-sm font-bold text-neutral-950">Looking for Payroll Checklists?</p>
            <p className="mt-0.5 text-sm text-neutral-700">
              Payroll runs live on the Payroll Run Board so payroll and tax checklists never double up.
            </p>
          </div>
          <Link
            to={PAYROLL_RUN_BOARD_PATH}
            className="inline-flex min-h-11 shrink-0 items-center justify-center gap-1.5 rounded-full border border-primary-300 bg-white px-4 text-sm font-semibold text-primary-800 hover:bg-primary-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10"
          >
            <span>Open Payroll Run Board</span>
            <ArrowRight aria-hidden="true" className="h-4 w-4" />
          </Link>
        </div>
      )}
      {unavailable ? <OperationsUnavailable /> : (
        <>
          {views.length > 1 && (
            <FilterChipRow ariaLabel="Recurring work views">
              {views.map((item) => (
                <FilterChip
                  key={item.value}
                  label={item.label}
                  active={view === item.value}
                  onClick={() => setParams(item.value === 'tasks' ? new URLSearchParams() : new URLSearchParams({ view: item.value }))}
                />
              ))}
            </FilterChipRow>
          )}
          {view === 'tasks' && <OperationTasksView onUnavailable={markUnavailable} cyclePath={cyclePath} />}
          {view === 'checklists' && <OperationCyclesView onUnavailable={markUnavailable} />}
          {view === 'templates' && <OperationTemplatesView onUnavailable={markUnavailable} />}
          {view === 'assignments' && <OperationAssignmentsView onUnavailable={markUnavailable} cyclePath={cyclePath} />}
        </>
      )}
    </div>
  );
}

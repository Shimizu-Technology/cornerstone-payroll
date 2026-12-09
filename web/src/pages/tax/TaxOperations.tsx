import { useCallback, useState, type ReactElement } from 'react';
import { useSearchParams } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Segmented } from '@/components/tax/TaxFormParts';
import { OperationAssignmentsView } from '@/components/tax/operations/OperationAssignmentsView';
import { OperationCyclesView } from '@/components/tax/operations/OperationCyclesView';
import { OperationTasksView } from '@/components/tax/operations/OperationTasksView';
import { OperationTemplatesView } from '@/components/tax/operations/OperationTemplatesView';
import { TAX_OPERATIONS_PATH } from '@/lib/tax-practice';

type View = 'tasks' | 'checklists' | 'templates' | 'assignments';
const VIEWS: { value: View; label: string }[] = [
  { value: 'tasks', label: 'Tasks' },
  { value: 'checklists', label: 'Checklists' },
  { value: 'templates', label: 'Templates' },
  { value: 'assignments', label: 'Client assignments' },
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
 * behind them and which clients get them. Payroll runs stay on the Payroll
 * Run Board; migrated payroll checklists show here read-only.
 */
export function TaxOperations(): ReactElement {
  const [params, setParams] = useSearchParams();
  const view = VIEWS.some((item) => item.value === params.get('view')) ? params.get('view') as View : 'tasks';
  const [unavailable, setUnavailable] = useState(false);
  const markUnavailable = useCallback(() => setUnavailable(true), []);

  return (
    <div className="mx-auto max-w-6xl space-y-5">
      <div>
        <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Operations</h1>
        <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
          Recurring client work like monthly bookkeeping and GRT filings, as checklists with due dates in Guam time (ChST). Payroll runs stay on the Payroll Run Board.
        </p>
      </div>
      {unavailable ? <OperationsUnavailable /> : (
        <>
          <Segmented<View>
            label="Show"
            hideLabel
            value={view}
            options={VIEWS}
            onChange={(value) => setParams(value === 'tasks' ? new URLSearchParams() : new URLSearchParams({ view: value }))}
          />
          {view === 'tasks' && <OperationTasksView onUnavailable={markUnavailable} cyclePath={cyclePath} />}
          {view === 'checklists' && <OperationCyclesView onUnavailable={markUnavailable} />}
          {view === 'templates' && <OperationTemplatesView onUnavailable={markUnavailable} />}
          {view === 'assignments' && <OperationAssignmentsView onUnavailable={markUnavailable} cyclePath={cyclePath} />}
          <Alert tone="info" className="text-neutral-700">
            Need a payroll run? It’s on the Payroll Run Board in Payroll, not here, so payroll and tax checklists never double up.
          </Alert>
        </>
      )}
    </div>
  );
}

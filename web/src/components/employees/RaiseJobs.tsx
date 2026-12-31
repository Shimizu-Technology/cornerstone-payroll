import type { ReactElement } from 'react';
import { formatCurrency } from '@/lib/utils';
import type { EmployeeRaisePlan } from '@/services/api';

/** A raise's main rate and every other job, each ticked when it moves too. */
export function RaiseJobs({ plan, selectedIds, disabled, onSelect }: {
  plan: EmployeeRaisePlan;
  selectedIds: number[];
  disabled: boolean;
  onSelect: (id: number, checked: boolean) => void;
}): ReactElement {
  const newPay = formatCurrency(plan.main.to_cents / 100);
  return (
    <fieldset className="min-w-0 rounded-xl border border-gray-200 px-4 pb-2 text-sm text-gray-900">
      <legend className="px-1 font-semibold">Job rates</legend>
      <div className="py-3">
        <p className="font-medium">{plan.main.label} {formatCurrency(plan.main.from_cents / 100)} → {newPay}</p>
        {plan.main.current_cents != null && plan.main.current_cents !== plan.main.from_cents && (
          <p className="text-gray-600">{formatCurrency(plan.main.current_cents / 100)} today</p>
        )}
      </div>
      {plan.jobs.map((job) => {
        const moves = selectedIds.includes(job.id);
        const oldPay = formatCurrency(job.from_cents / 100);
        const refusal = moves && job.refusal;
        const hint = [job.note, refusal].filter(Boolean).join(' ');
        const hintId = `raise-job-${job.id}-hint`;
        return (
          <div key={job.id} className="border-t border-gray-200">
            <label className="flex min-h-11 cursor-pointer items-center gap-3 py-2.5 has-[:disabled]:cursor-default">
              <input type="checkbox" className="size-4 shrink-0 accent-blue-600" checked={moves}
                aria-describedby={hint ? hintId : undefined}
                disabled={disabled || !job.selectable} onChange={(event) => onSelect(job.id, event.target.checked)} />
              <span className="min-w-0 break-words">{moves ? `${job.label} ${oldPay} → ${newPay}` : `Stays the same: ${job.label} ${oldPay}`}
                {job.current_cents != null && job.current_cents !== job.from_cents && (
                  <span className="block text-gray-600">{formatCurrency(job.current_cents / 100)} today</span>
                )}
              </span>
            </label>
            {hint && <p id={hintId} className={`pb-2.5 pl-7 ${refusal ? 'text-red-700' : 'text-gray-600'}`} role={refusal ? 'status' : undefined}>{hint}</p>}
          </div>
        );
      })}
    </fieldset>
  );
}

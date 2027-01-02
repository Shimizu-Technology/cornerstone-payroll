import type { ReactElement } from 'react';
import { formatGuamTime } from '@/services/timekeeping-schedule';
import type { WhosWorkingBoardData } from '@/services/timekeeping-today';

/** Who's clocked in at the firm right now, from Payroll's own clock. Names and since when, nothing about hours or pay. */
export function TaxWhosIn({ board, stale }: { board: WhosWorkingBoardData; stale: boolean }): ReactElement {
  return (
    <section aria-labelledby="tax-home-in-title" className="min-w-0 rounded-2xl border border-neutral-200 bg-white p-4">
      <h2 id="tax-home-in-title" className="text-base font-bold text-neutral-950">Who’s in</h2>
      {board.working.length === 0 ? (
        <p className="mt-2 text-sm text-neutral-700">Nobody is clocked in right now.</p>
      ) : (
        <ul aria-label="Who’s in" className="mt-1 divide-y divide-neutral-200">
          {board.working.map((row) => (
            <li key={row.shift_id} className="flex min-h-11 items-center justify-between gap-3 py-2 text-sm">
              <span className="flex min-w-0 items-center gap-2.5">
                <span aria-hidden="true" className={`h-2.5 w-2.5 shrink-0 rounded-full ${row.status === 'on_break' ? 'bg-warning-400' : 'bg-success-500'}`} />
                <span className="min-w-0 wrap-anywhere font-semibold text-neutral-950">{row.full_name}</span>
              </span>
              <span className="shrink-0 text-right text-neutral-600">{row.status === 'on_break' ? 'On a break' : `Since ${formatGuamTime(row.clocked_in_at)}`}</span>
            </li>
          ))}
        </ul>
      )}
      {board.whole_team !== true && <p className="mt-2 text-xs text-neutral-600">Only people whose time you approve.</p>}
      {stale && <p className="mt-2 text-xs text-neutral-700">This may be out of date. We’ll keep trying.</p>}
    </section>
  );
}

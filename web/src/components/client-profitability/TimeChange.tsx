import type { CoverageClassification, ProfitabilityReport, TaxRefreshPersonTally, TimeSources } from '@/services/clientProfitability';
import { cn } from '@/lib/utils';
import { COVERAGE_LABELS, formatDate, hours, isZero, SOURCE_LABELS } from './format';

// Across the time change (p2.07): shown only when the report carries
// time_sources, i.e. once the practice company uses Payroll's own time.

const COVERAGE_STYLES: Record<CoverageClassification, string> = {
  confirmed_legacy: 'border-neutral-200 bg-white text-neutral-800',
  transition: 'border-amber-200 bg-amber-50 text-amber-950',
  native: 'border-emerald-200 bg-emerald-50 text-emerald-950',
  missing: 'border-red-200 bg-red-50 text-red-900',
};

function Tallies({ title, help, entries }: { title: string; help: string; entries: TaxRefreshPersonTally[] }) {
  if (entries.length === 0) return null;
  return (
    <div>
      <p className="font-semibold text-neutral-900">{title}</p>
      <p className="text-neutral-600">{help}</p>
      <ul className="mt-1 space-y-1">
        {entries.map((entry) => (
          <li key={entry.tax_user_id} className="flex flex-wrap justify-between gap-2">
            <span>{entry.name ?? `Tax staff ID ${entry.tax_user_id}`} · {formatDate(entry.from)}{entry.from !== entry.through && ` – ${formatDate(entry.through)}`}</span>
            <span className="tabular-nums">{hours(entry.hours)} hrs</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

export function TimeChange({ report, timeSources }: { report: ProfitabilityReport; timeSources: TimeSources }) {
  const months = report.coverage.months ?? [];
  const { unresolved, corrections, history, authority } = timeSources;
  const refresh = corrections.tax_refresh;

  return (
    <section aria-labelledby="time-change-heading" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 shadow-sm sm:p-6">
      <div>
        <h2 id="time-change-heading" className="text-lg font-semibold text-neutral-950">Tax hours and Payroll time</h2>
        <p className="mt-1 text-sm leading-6 text-neutral-700">
          Each person’s hours count from one place per day: Tax before their switch date, Payroll on and after it.
          {authority.company_switch_date ? ` Everyone without a date of their own switched on ${formatDate(authority.company_switch_date)}.` : ' No company-wide switch date is set yet.'}
        </p>
      </div>

      {months.length > 0 && (
        <ul aria-label="How each month counts" className="-mx-1 flex flex-nowrap gap-2 overflow-x-auto whitespace-nowrap px-1 pb-2" data-scroll-row>
          {months.map((month) => (
            <li key={month.month} className={cn('shrink-0 rounded-full border px-3 py-1 text-sm', COVERAGE_STYLES[month.classification])}>
              <span className="font-semibold">{month.label}</span> · {COVERAGE_LABELS[month.classification]}
              {month.classification === 'transition' && report.coverage.missing_months.includes(month.month) && ' · Tax part not refreshed'}
            </li>
          ))}
        </ul>
      )}

      <div className="overflow-x-auto">
        <table className="w-full min-w-[420px] text-sm">
          <caption className="sr-only">Counted hours by where they came from</caption>
          <thead className="text-left text-xs font-semibold text-neutral-600">
            <tr><th scope="col" className="py-2 pr-3">From</th><th scope="col" className="px-3 text-right">Approved</th><th scope="col" className="pl-3 text-right">Pending</th></tr>
          </thead>
          <tbody className="divide-y divide-neutral-100">
            {timeSources.sources.map((source) => (
              <tr key={source.source}>
                <th scope="row" className="py-2 pr-3 text-left font-medium text-neutral-900">{SOURCE_LABELS[source.source]}</th>
                <td className="px-3 text-right tabular-nums">{hours(source.hours)}</td>
                <td className="pl-3 text-right tabular-nums">{isZero(source.pending_hours) ? '—' : hours(source.pending_hours)}</td>
              </tr>
            ))}
            <tr>
              <th scope="row" className="py-2 pr-3 text-left font-medium text-neutral-900">Not counted in any total</th>
              <td className="px-3 text-right tabular-nums" colSpan={2}>{hours(unresolved.hours)}</td>
            </tr>
          </tbody>
        </table>
      </div>

      {unresolved.items.length > 0 && (
        <div className="space-y-2">
          <h3 className="text-base font-semibold text-neutral-950">Not counted</h3>
          <p className="text-sm text-neutral-700">These hours are in no total, cost or margin until the switch date or review is fixed.</p>
          <ul className="space-y-2">
            {unresolved.items.map((item) => (
              <li key={`${item.reason}|${item.person_key}|${item.source}`} className="flex flex-wrap items-baseline justify-between gap-2 rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950">
                <span>
                  <strong>{item.name}</strong>
                  <span className="block">{item.label} · {formatDate(item.from)}{item.from !== item.through && ` – ${formatDate(item.through)}`}</span>
                </span>
                <span className="tabular-nums">{hours(item.hours)} hrs</span>
              </li>
            ))}
          </ul>
        </div>
      )}

      {(refresh || corrections.payroll_count > 0 || history) && (
        <details className="rounded-xl border border-neutral-200 p-3">
          <summary className="flex min-h-11 cursor-pointer items-center text-sm font-semibold text-neutral-950">Refreshes, corrections and Tax history</summary>
          <div className="mt-2 space-y-3 text-sm text-neutral-700">
            {refresh && (
              <div className="space-y-2">
                <p>
                  The last Tax refresh for these months ({formatDate(refresh.range_start)} – {formatDate(refresh.range_end)}) replaced {refresh.replaced_rows} row{refresh.replaced_rows === 1 ? '' : 's'} and saved {refresh.inserted_rows}.
                </p>
                <Tallies title="Kept: not in the refresh" help="Tax no longer lists these people (for example, a role change), so their earlier hours stay." entries={refresh.kept_absent} />
                <Tallies title="Not saved: after the switch date" help="Tax still sent these hours for dates that belong to Payroll time." entries={refresh.held_after_switch} />
                <Tallies title="Left as they were: after the switch date" help="Tax rows saved before the switch date was set. They aren’t counted." entries={refresh.kept_after_switch} />
              </div>
            )}
            {corrections.payroll_count > 0 && (
              <div>
                <p>{corrections.payroll_count} Payroll correction{corrections.payroll_count === 1 ? '' : 's'} reached these totals; they use the latest revision of each.</p>
                <ul className="mt-1 space-y-1">
                  {corrections.payroll.map((correction) => (
                    <li key={`${correction.kind ?? 'work_lines'}|${correction.work_log_id ?? ''}|${correction.shift_id ?? ''}|${correction.revision_number}`}>
                      <strong className="text-neutral-900">{correction.name ?? 'Someone'}</strong> · {formatDate(correction.work_date)} · {correction.kind === 'clock_session' ? 'clock session' : 'work lines'} revision {correction.revision_number}
                      {correction.actor && ` by ${correction.actor}`}{correction.reason && `: ${correction.reason}`}
                    </li>
                  ))}
                </ul>
                {corrections.payroll.length > 0 && corrections.payroll_count > corrections.payroll.length && <p className="mt-1">Showing the first {corrections.payroll.length}.</p>}
              </div>
            )}
            {history && (
              <div>
                <p>
                  Imported Tax staff time next to the Tax hours counted here, for days still on Tax.
                  {history.open_items > 0 && ` ${history.open_items} item${history.open_items === 1 ? '' : 's'} still need a decision on the Tax time history page.`}
                </p>
                <ul className="mt-1 space-y-1">
                  {history.months.map((month) => (
                    <li key={month.month} className="flex flex-wrap justify-between gap-2">
                      <span>{month.label}</span>
                      <span className="tabular-nums">{hours(month.feed_hours)} counted · {hours(month.history_hours)} in history{!isZero(month.difference) && ` · ${hours(month.difference)} difference`}</span>
                    </li>
                  ))}
                </ul>
              </div>
            )}
          </div>
        </details>
      )}
    </section>
  );
}

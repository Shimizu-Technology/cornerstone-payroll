import { ReleasedCheckNumber } from '@/components/checks/ReleasedCheckNumber';
import { payRunPath } from '@/lib/routes';
import { formatDate } from '@/lib/display-date';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, Download, RefreshCw, Search } from 'lucide-react';
import { Link, useNavigate } from 'react-router';
import { checkRegisterApi } from '@/services/api';
import type { CheckPaymentStatus, CheckRegister as CheckRegisterData, CheckRegisterRow, CheckRegisterSourceType } from '@/types';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { FILTER_CONTROL, FilterField, FilterRow } from '@/components/checks/FilterRow';
import { cn } from '@/lib/utils';
import { paymentTypeName } from './savedPayeeLabels';
import { NOT_RECONCILABLE, OUTSIDE_APP, PAYMENT_STATUS, paymentLinkPath, registerStatusWord } from './paymentStatus';
import { PaychecksPointer } from './PaychecksPointer';
import { LOST_CHECK_LABEL, paycheckPath } from './lostCheck';
import { OPEN_PAY_RUN_ACTION, paymentHoldCode, paymentHoldPath, registerHoldReason } from '@/lib/payrollSourceHold';

// The register's reconciliation filter, in the page's status words. The
// server files a printed check that isn't issued yet under prepared
// (CheckReconciliationStatus), so the labels say so.
const STATUS_FILTERS: Array<{ value: CheckPaymentStatus; label: string }> = [
  { value: 'unprepared', label: 'Not printed yet' },
  { value: 'prepared', label: 'Saved or printed, not issued' },
  { value: 'issued', label: 'Paid or issued, not cleared' },
  { value: 'cleared', label: 'Cleared' },
  { value: 'replacement_required', label: 'Replacement needed' },
  { value: 'voided', label: 'Voided' },
  { value: 'not_reconcilable', label: NOT_RECONCILABLE },
];

const PAGE_SIZE = 25;

type ReconciliationAction = 'cleared' | 'clearing_reversed' | 'replacement_required';

interface CheckRegisterProps {
  companyId: number | null;
  /** View-only people see every check but aren't offered Lost check. */
  readOnly?: boolean;
  refreshVersion?: number;
}

// The register opens on the last 90 days, so early in January last month's
// checks still show.
function ninetyDaysBack(today: string): string {
  const day = new Date(`${today}T00:00:00Z`);
  day.setUTCDate(day.getUTCDate() - 90);
  return day.toISOString().slice(0, 10);
}

// A blank date means no limit. The server fills a missing date with its own
// default (this year, through today), so the open ends are sent as real dates.
const FIRST_DATE = '1900-01-01';
const LAST_DATE = '9999-12-31';

/** "from Oct 3, 2026 through Jan 1, 2027", or "on any date". */
function datesCovered({ from, to }: Pick<CheckRegisterData, 'from' | 'to'>): string {
  const starts = from > FIRST_DATE;
  const ends = to < LAST_DATE;
  if (!starts && !ends) return 'on any date';
  return [starts && `from ${formatDate(from)}`, ends && `through ${formatDate(to)}`].filter(Boolean).join(' ');
}

// A paycheck, or the other payment's own type (GRT, Vendor, ...), the word
// the Payments list shows for it.
function sourceLabel(row: CheckRegisterRow): string {
  if (row.source_type === 'payroll_item') return 'Paycheck';
  return row.check_type ? paymentTypeName(row.check_type, row.payee) : 'Other payment';
}

function formatCurrency(value: string | number): string {
  return Number(value).toLocaleString(undefined, { style: 'currency', currency: 'USD' });
}

// Where a row opens: a paycheck on its payday's Paychecks tab, another payment on Payments.
function rowPath(row: CheckRegisterRow, companyId: number | null, lost = false): string | null {
  if (row.source_type === 'non_employee_check') return paymentLinkPath(row.source_id);
  if (!row.pay_period_id || !companyId) return null;
  return paycheckPath(companyId, row.pay_period_id, row.source_id, { lost });
}

// Lost check goes with a paycheck once there can be paper to lose: saved for
// printing, printed or handed out. Before that its next step is to print it.
function offersLostCheck(row: CheckRegisterRow): boolean {
  return row.source_type === 'payroll_item' && Boolean(row.check_number) && row.status !== 'voided' && row.status !== 'not_reconcilable'
    && !isUnprinted(row);
}

// A paycheck nobody has saved for printing, printed or handed out. One whose
// number was in a print file that is out of date may still have paper.
function isUnprinted(row: CheckRegisterRow): boolean {
  return row.source_type === 'payroll_item' && row.status === 'unprepared' && !row.check_exposure_recorded && (row.issue_state ?? (row.issued_on ? 'issued' : 'planned')) === 'planned';
}

interface PassedPayday { payPeriodId: number; payday: string; count: number }

// Paydays that have gone by with paychecks nobody printed, oldest first.
function passedPaydays(rows: CheckRegisterRow[], today: string): PassedPayday[] {
  const found = new Map<number, PassedPayday>();
  for (const row of rows) {
    if (!isUnprinted(row) || !row.committed_payroll || !row.pay_period_id || row.register_date >= today) continue;
    const payday = found.get(row.pay_period_id);
    if (payday) payday.count += 1;
    else found.set(row.pay_period_id, { payPeriodId: row.pay_period_id, payday: row.register_date, count: 1 });
  }
  return [...found.values()].sort((a, b) => a.payday.localeCompare(b.payday));
}

export function CheckRegister({ companyId, readOnly = false, refreshVersion }: CheckRegisterProps) {
  const navigate = useNavigate();
  const [register, setRegister] = useState<CheckRegisterData | null>(null);
  const [defaultTo] = useState(() => guamBusinessDate());
  const defaultFrom = ninetyDaysBack(defaultTo);
  const [from, setFrom] = useState(defaultFrom);
  const [to, setTo] = useState(defaultTo);
  const [status, setStatus] = useState('');
  const [source, setSource] = useState<CheckRegisterSourceType | ''>('');
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [page, setPage] = useState(1);
  const [loading, setLoading] = useState(true);
  const [exporting, setExporting] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // A failed CSV export, kept apart from a failed list load: the list on
  // screen is still current, so its retry exports again rather than reloads.
  const [exportError, setExportError] = useState<string | null>(null);
  const [target, setTarget] = useState<CheckRegisterRow | null>(null);
  const [action, setAction] = useState<ReconciliationAction>('cleared');

  useEffect(() => {
    const settle = window.setTimeout(() => {
      const next = search.trim();
      setQuery(previous => {
        if (previous !== next) setPage(1);
        return next;
      });
    }, 300);
    return () => window.clearTimeout(settle);
  }, [search]);
  // The filters as the server reads them, for the page and the CSV alike.
  // Someone looking up a check by its number rarely knows when it was written.
  const numberSearch = /^#?\d+$/.test(query);
  const allDates = numberSearch || (!from && !to);
  const filters = useMemo(() => ({ from: numberSearch ? FIRST_DATE : from || FIRST_DATE, to: numberSearch ? LAST_DATE : to || LAST_DATE, status: status || undefined, q: query || undefined, source: source || undefined }),
    [from, numberSearch, query, source, status, to]);

  // Only the latest request may change the rows, totals, pages, error or
  // loading state: an older search answering late is dropped.
  const request = useRef(0);
  const load = useCallback(async (): Promise<void> => {
    const current = ++request.current;
    setLoading(true);
    setError(null);
    try {
      const response = await checkRegisterApi.get({ ...filters, page, per_page: PAGE_SIZE });
      if (current !== request.current) return;
      setRegister(response.check_register);
      // A reconciliation can empty the last page under a status filter:
      // go to the last page there is (the page change loads it).
      const lastPage = Math.max(response.check_register.pagination?.total_pages ?? 1, 1);
      if (page > lastPage) setPage(lastPage);
    } catch (err) {
      if (current !== request.current) return;
      setError(err instanceof Error ? err.message : 'Could not load the check register.');
    } finally {
      if (current === request.current) setLoading(false);
    }
  }, [filters, page, setError]);
  // A reconciliation saved after the filters changed reloads what is selected now.
  const loadRef = useRef(load);
  loadRef.current = load;

  useEffect(() => {
    void companyId; // Re-fetch after the shared API client switches its company header.
    void refreshVersion;
    void load();
  }, [companyId, load, refreshVersion]);

  // Only the latest export may download or report: a client switch, or
  // closing the register, abandons the one on its way. Switching away and
  // back to the same client doesn't revive it.
  const exportRequest = useRef(0);
  useEffect(() => () => { exportRequest.current++; }, []);
  useEffect(() => {
    void companyId;
    exportRequest.current++;
    setExporting(false);
    setExportError(null);
  }, [companyId]);

  const exportCsv = async (): Promise<void> => {
    const request = ++exportRequest.current;
    const latest = () => request === exportRequest.current;
    setExporting(true);
    setExportError(null);
    try {
      // Every row the filters match, never just this page.
      const result = await checkRegisterApi.exportCsv(filters);
      if (!latest()) return;
      const url = URL.createObjectURL(result.blob);
      const link = document.createElement('a');
      link.href = url;
      const name = result.filename || `check_register_${filters.from}_through_${filters.to}.csv`;
      link.download = name.replace(`${FIRST_DATE}_through_${LAST_DATE}`, 'all_dates');
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 100);
    } catch (err) {
      if (!latest()) return;
      setExportError(err instanceof Error ? err.message : 'Could not export the check register.');
    } finally {
      if (latest()) setExporting(false);
    }
  };

  const openAction = (row: CheckRegisterRow, nextAction: ReconciliationAction): void => {
    setTarget(row);
    setAction(nextAction);
  };

  const rows = useMemo(() => register?.rows ?? [], [register]);
  const pagination = register?.pagination;
  const passed = useMemo(() => passedPaydays(rows, defaultTo), [rows, defaultTo]);
  const heldPayPeriods = useMemo(() => new Set(rows.filter((row) => row.payment_hold_code).map((row) => row.pay_period_id)), [rows]);
  const passedCount = passed.reduce((sum, payday) => sum + payday.count, 0);
  // Every check handed out and not cleared, however old: the ones to chase.
  const showingOutstanding = status === 'issued' && !from && !to && !source && !search.trim();
  const showOutstanding = (on: boolean) => {
    setFrom(on ? '' : defaultFrom);
    setTo(on ? '' : defaultTo);
    setStatus(on ? 'issued' : '');
    setSource('');
    setSearch('');
    setQuery('');
    setPage(1);
  };
  const changeFilter = <T,>(set: (value: T) => void) => (value: T) => { set(value); setPage(1); };

  return (
    <Card className="overflow-hidden">
      <section aria-label="Check totals" className="border-b border-neutral-200 p-4 text-sm sm:p-6">
        <p className="mb-2 text-neutral-700">{register ? `Checks dated ${datesCovered(register)}`.replace('dated on any', 'on any') : 'Loading the totals…'}</p>
        <div className="grid grid-cols-2 gap-2 sm:grid-cols-4">
          {/* The checks "Outstanding checks, any date" lists. The server's own outstanding count also has the ones not handed out yet. */}
          <Summary label="Not printed yet" value={register ? register.summary.by_status.unprepared?.count ?? 0 : undefined} />
          <Summary label="Outstanding" value={register ? register.summary.by_status.issued?.count ?? 0 : undefined} />
          <Summary label="Cleared" value={register?.summary.reconciled_count} />
          <Summary label="Needs action" value={register?.summary.action_required_count} tone="danger" />
        </div>
      </section>

      <div className="space-y-4 p-4 sm:p-6">
        <FilterRow label="Filter the register"
          activeCount={Number(from !== defaultFrom || to !== defaultTo) + Number(Boolean(status)) + Number(Boolean(source))}
          search={
            <label className="relative block">
              <span className="sr-only">Search the register</span>
              <Search aria-hidden="true" className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
              <input type="search" aria-label="Search the register" placeholder="Payee or check number" value={search}
                onChange={(event) => setSearch(event.target.value)} className={cn(FILTER_CONTROL, 'pl-9 lg:w-full')} />
            </label>
          }
          actions={<>
            <Button variant="outline" aria-pressed={showingOutstanding} className={cn('w-full sm:w-auto', showingOutstanding && 'border-primary-400 bg-primary-50 text-primary-900')} onClick={() => showOutstanding(!showingOutstanding)}>
              Outstanding checks, any date
            </Button>
            <Button variant="outline" className="flex-1 sm:flex-none" onClick={() => void load()} disabled={loading}>
              <RefreshCw className="mr-1.5 h-4 w-4" aria-hidden="true" /> Refresh
            </Button>
            <Button variant="outline" className="flex-1 sm:flex-none" onClick={() => void exportCsv()} disabled={exporting || !register || register.summary.count === 0}>
              <Download className="mr-1.5 h-4 w-4" aria-hidden="true" /> {exporting ? 'Exporting…' : 'Export CSV'}
            </Button>
          </>}>
          <FilterField label="From">
            <input type="date" aria-label="From" className={FILTER_CONTROL} value={from} onChange={(event) => changeFilter(setFrom)(event.target.value)} />
          </FilterField>
          <FilterField label="Through">
            <input type="date" aria-label="Through" className={FILTER_CONTROL} value={to} onChange={(event) => changeFilter(setTo)(event.target.value)} />
          </FilterField>
          <select aria-label="Payment status" className={FILTER_CONTROL} value={status} onChange={(event) => changeFilter(setStatus)(event.target.value)}>
            <option value="">All statuses</option>
            {STATUS_FILTERS.map(({ value, label }) => <option key={value} value={value}>{label}</option>)}
          </select>
          <select aria-label="Which checks" className={FILTER_CONTROL} value={source} onChange={(event) => changeFilter(setSource)(event.target.value as CheckRegisterSourceType | '')}>
            <option value="">Paychecks and other payments</option>
            <option value="payroll_item">Paychecks only</option>
            <option value="non_employee_check">Other payments only</option>
          </select>
        </FilterRow>
        {showingOutstanding && <p className="text-sm text-neutral-700">
          Checks paid or issued that haven’t cleared. A check printed but never marked issued isn’t here.{' '}
          <button type="button" className="min-h-11 font-semibold text-primary-800 underline underline-offset-2 sm:min-h-0" onClick={() => changeFilter(setStatus)('prepared')}>Show checks not marked issued</button>
        </p>}
        {numberSearch && <p className="text-sm text-neutral-700">A check number search looks at every date.</p>}
        {register && (
          <p className="text-sm text-neutral-700" aria-live="polite">
            {register.summary.count} check{register.summary.count === 1 ? '' : 's'} {datesCovered(register)} · <span className="font-semibold text-neutral-900">{formatCurrency(register.summary.active_amount ?? register.summary.amount)}</span> total
            {register.summary.voided_count ? `, not counting ${register.summary.voided_count} voided` : ''}.{status ? '' : ' This counts every check in the list, printed or not.'}
          </p>
        )}

        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {exportError && !exporting ? (
          <div role="alert" className="flex flex-col gap-2 rounded-xl border border-danger-200 bg-danger-50 px-4 py-3 text-sm text-danger-900 sm:flex-row sm:items-center sm:justify-between">
            <span>The CSV export didn’t finish, so nothing was downloaded. {exportError}</span>
            <Button size="sm" variant="outline" onClick={() => void exportCsv()}>Try the export again</Button>
          </div>
        ) : null}
        {/* A failed load (for example the reload after a reconciliation emptied the
            last page) can be retried here, where the list was, whatever page it
            was on and whether or not the pager still shows. */}
        {error && !loading ? (
          <div role="status" className="flex flex-col gap-2 rounded-xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-900 sm:flex-row sm:items-center sm:justify-between">
            <span>The check register didn’t load, so the list below may be out of date.</span>
            <Button size="sm" variant="outline" onClick={() => void loadRef.current()}>Try again</Button>
          </div>
        ) : null}
        {loading ? (
          <div className="py-8 text-center text-sm text-neutral-500">Loading check register…</div>
        ) : error && rows.length === 0 ? null : rows.length === 0 ? (
          <div className="space-y-2 rounded-xl border border-dashed border-neutral-300 px-4 py-8 text-center text-sm text-neutral-500"><p>{query || status || source ? 'No checks match these filters' : 'No paper checks'}{register ? ` ${datesCovered(register)}` : ''}.</p>
            {!allDates && <Button size="sm" variant="outline" onClick={() => { setFrom(''); setTo(''); setPage(1); }}>Search all dates</Button>}
            <PaychecksPointer companyId={companyId} /></div>
        ) : (<>
          {companyId && passedCount > 0 && (
            <section aria-label="Paydays that have passed" className="rounded-xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm leading-6 text-warning-900">
              <p className="font-semibold">{passedCount === 1 ? '1 paycheck' : `${passedCount} paychecks`}{pagination && pagination.total_pages > 1 ? ' on this page' : ''} {passedCount === 1 ? 'isn’t' : 'aren’t'} printed yet, and payday has passed.</p>
              <p>Were these people already paid? Open the payday to {readOnly ? 'see its checks' : 'record the checks as issued, or to print them'}.</p>
              <ul className="mt-1 flex flex-wrap gap-x-4">
                {passed.map((payday) => <li key={payday.payPeriodId}>
                  <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2" to={payRunPath(companyId, payday.payPeriodId, 'checks')}>{formatDate(payday.payday)} ({payday.count}){heldPayPeriods.has(payday.payPeriodId) ? ' · on hold' : ''}</Link>
                </li>)}
              </ul>
            </section>
          )}
          <div className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
            {rows.map((row) => {
              const notPrinted = isUnprinted(row);
              // Its payroll is on hold, so it can't print yet: say why instead of offering it.
              const holdCode = paymentHoldCode(row.payment_hold_code);
              // Its tag already says it isn't printed, so the line beside it would only repeat that.
              const issue = notPrinted ? null : issueLine(row);
              // A voided check that never went out has nothing for the middle
              // column: on a phone, an empty cell would double the gap; on a
              // wide screen it keeps the columns lined up.
              const hasDetails = Boolean(issue || holdCode || row.issuance_reference || row.latest_reconciliation_event);
              const openPath = rowPath(row, companyId);
              const printPath = !holdCode && !readOnly && companyId && row.pay_period_id && row.committed_payroll &&
                row.source_type === 'payroll_item' && row.issue_state === 'planned' &&
                (row.status === 'unprepared' || row.status === 'prepared')
                ? rowPath(row, companyId) : null;
              const lostPath = !readOnly && offersLostCheck(row) ? rowPath(row, companyId, true) : null;
              return (
              <div key={`${row.source_type}-${row.source_id}`}
                data-testid={`register-row-${row.source_type}-${row.source_id}`}
                // A tap anywhere on the row opens the check; its buttons and links keep their own jobs.
                onClick={openPath ? (event) => { if (!(event.target as HTMLElement).closest('a,button,input,select,textarea,label')) navigate(openPath); } : undefined}
                className={`grid gap-4 p-4 lg:grid-cols-[minmax(0,1.5fr)_minmax(0,1fr)_auto] lg:items-center${openPath ? ' cursor-pointer hover:bg-neutral-50' : ''}`}>
                <div className="min-w-0">
                  <div className="flex flex-wrap items-center gap-2">
                    {row.number_release ? <ReleasedCheckNumber history={row.number_release} />
                      : <span className="font-mono text-sm font-semibold text-neutral-900">{row.check_number ? `#${row.check_number}` : 'No number'}</span>}
                    <Badge variant={PAYMENT_STATUS[registerStatusWord(row)].tone}>{notPrinted ? 'Not printed yet' : row.status === 'unprepared' && row.check_exposure_recorded && row.issue_state === 'planned' ? 'Not recorded as printed' : PAYMENT_STATUS[registerStatusWord(row)].label}</Badge>
                    {row.status === 'not_reconcilable' && <Badge variant="outline" wrap>{NOT_RECONCILABLE}</Badge>}
                    {row.issued_outside_app && row.status !== 'not_reconcilable' && <Badge variant="outline">{OUTSIDE_APP.label}</Badge>}
                    <Badge variant="outline">{sourceLabel(row)}</Badge>
                  </div>
                  <p className="mt-2 truncate font-medium text-neutral-900">
                    {openPath
                      ? <Link to={openPath} className="hover:underline">{row.payee}</Link>
                      : row.payee}
                  </p>
                  <p className="mt-2 text-sm text-neutral-500">
                    {formatCurrency(row.amount)} · Dated {formatDate(row.register_date) || '—'}
                    {row.previous_check_numbers.length > 0 ? ` · Replaces ${row.previous_check_numbers.map((number) => `#${number}`).join(', ')}` : ''}
                  </p>
                </div>
                <div className={`text-sm leading-6 text-neutral-600${hasDetails ? '' : ' hidden lg:block'}`} data-testid={hasDetails ? undefined : 'register-row-no-details'}>
                  {issue && <p>{issue}</p>}
                  {row.issuance_reference && <p>Issue reference: {row.issuance_reference}</p>}
                  {row.latest_reconciliation_event && (
                    <p>
                      Last recorded: {row.latest_reconciliation_event.event_type.replaceAll('_', ' ')} on {formatDate(row.latest_reconciliation_event.effective_on)}
                      {row.latest_reconciliation_event.evidence_reference ? ` · ${row.latest_reconciliation_event.evidence_reference}` : ''}
                    </p>
                  )}
                  {holdCode && companyId && row.pay_period_id && (
                    <div className="text-warning-900">
                      <p><span className="font-semibold">On hold.</span> {registerHoldReason(holdCode, row.issue_state)}</p>
                      <Link className="flex min-h-11 w-fit items-center font-semibold text-primary-800 underline underline-offset-2"
                        aria-label={`${OPEN_PAY_RUN_ACTION} holding check #${row.check_number} for ${row.payee}`}
                        to={paymentHoldPath(companyId, row.pay_period_id)}>{OPEN_PAY_RUN_ACTION}</Link>
                    </div>
                  )}
                  {row.latest_reconciliation_event?.reason && <p className="text-danger-700">{row.latest_reconciliation_event.reason}</p>}
                </div>
                <div className="grid grid-cols-2 gap-2 lg:flex lg:justify-end">
                  {printPath && <Button size="sm" variant="outline" aria-label={`Print check #${row.check_number} for ${row.payee} from its payday`} onClick={() => navigate(printPath)}>Print</Button>}
                  {!readOnly && row.status === 'issued' && (
                    <>
                      <Button size="sm" onClick={() => openAction(row, 'cleared')}>Mark cleared</Button>
                      <Button size="sm" variant="outline" onClick={() => openAction(row, 'replacement_required')}>Needs replacement</Button>
                    </>
                  )}
                  {!readOnly && row.status === 'cleared' && <Button size="sm" variant="outline" onClick={() => openAction(row, 'clearing_reversed')}>Correct clearing</Button>}
                  {lostPath && (
                    <Button size="sm" variant={row.status === 'replacement_required' ? 'primary' : 'outline'} aria-label={`${LOST_CHECK_LABEL} #${row.check_number} for ${row.payee}`} onClick={() => navigate(lostPath)}>{LOST_CHECK_LABEL}</Button>
                  )}
                  {!lostPath && row.status === 'replacement_required' && openPath && row.source_type === 'payroll_item' && (
                    <Button size="sm" onClick={() => navigate(openPath)}>Open check</Button>
                  )}
                  {row.source_type === 'non_employee_check' && (
                    <Button size="sm" variant="outline" onClick={() => navigate(paymentLinkPath(row.source_id))}>Open payment</Button>
                  )}
                </div>
              </div>
              );
            })}
          </div>
        </>)}
        {pagination && pagination.total_pages > 1 && (
          <nav aria-label="Check register pages" className="flex items-center justify-between gap-2 text-sm text-neutral-700">
            <Button size="sm" variant="outline" onClick={() => setPage((value) => Math.max(1, value - 1))} disabled={loading || pagination.page <= 1}>
              <ChevronLeft className="mr-1 h-4 w-4" aria-hidden="true" /> Newer
            </Button>
            <span>Page {pagination.page} of {pagination.total_pages}</span>
            <Button size="sm" variant="outline" onClick={() => setPage((value) => value + 1)} disabled={loading || !pagination.next_page}>
              Older <ChevronRight className="ml-1 h-4 w-4" aria-hidden="true" />
            </Button>
          </nav>
        )}
      </div>

      {target && <ReconciliationDialog row={target} action={action} onClose={() => setTarget(null)} onSaved={async () => { setTarget(null); await loadRef.current(); }} />}
    </Card>
  );
}

// "Planned <date>" until the check is issued, "Printed <date>" once printed
// but not issued, "Issued <date>" only after, as the server decides. A voided
// check will never be issued, so it keeps only what did happen (issued or
// printed) and never says "Planned" or "not issued yet" (null: no line).
// eslint-disable-next-line react-refresh/only-export-components
export function issueLine(row: CheckRegisterRow): string | null {
  const state = row.issue_state ?? (row.issued_on ? 'issued' : 'planned');
  const on = row.issue_state_on ?? row.issued_on;
  const date = on ? ` ${formatDate(on)}` : '';
  if (state === 'issued') return `Issued${date}${row.issued_by ? ` by ${row.issued_by}` : ''}`;
  if (row.status === 'voided') return state === 'printed' ? `Printed${date}` : null;
  if (state === 'printed') return `Printed${date} · not issued yet`;
  return on ? `Planned${date} · not issued yet` : 'Not issued yet';
}

function Summary({ label, value, tone = 'default' }: { label: string; value?: number; tone?: 'default' | 'danger' }) {
  const alert = tone === 'danger' && Boolean(value);
  return (
    <div className={`rounded-xl border p-3 sm:p-4 ${alert ? 'border-danger-200 bg-danger-50' : 'border-neutral-200 bg-neutral-50'}`}>
      <p className={`text-2xl font-semibold ${alert ? 'text-danger-800' : 'text-neutral-950'}`}>{value ?? '–'}</p>
      <p className="mt-1 text-xs text-neutral-600">{label}</p>
    </div>
  );
}

function ReconciliationDialog({ row, action, onClose, onSaved }: { row: CheckRegisterRow; action: ReconciliationAction; onClose: () => void; onSaved: () => Promise<void> }) {
  const [effectiveOn, setEffectiveOn] = useState(guamBusinessDate());
  const [idempotencyKey] = useState(() => crypto.randomUUID());
  const [evidenceType, setEvidenceType] = useState('bank_statement');
  const [evidenceReference, setEvidenceReference] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const title = action === 'cleared' ? 'Record cleared check' : action === 'clearing_reversed' ? 'Correct cleared status' : 'Record replacement needed';

  const submit = async (): Promise<void> => {
    setSaving(true);
    setError(null);
    try {
      await checkRegisterApi.recordEvent({
        source_type: row.source_type,
        source_id: row.source_id,
        event_type: action,
        effective_on: effectiveOn,
        evidence_type: action === 'cleared' ? evidenceType : undefined,
        evidence_reference: action === 'cleared' ? evidenceReference.trim() : undefined,
        reason: action === 'cleared' ? undefined : reason.trim(),
        idempotency_key: idempotencyKey,
      });
      await onSaved();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not save this. Try again.');
    } finally {
      setSaving(false);
    }
  };

  const valid = Boolean(effectiveOn) && (action === 'cleared' ? Boolean(evidenceReference.trim()) : reason.trim().length >= 10);
  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>Check #{row.check_number} · {row.payee} · {formatCurrency(row.amount)}</DialogDescription>
        </DialogHeader>
        <Input label={action === 'cleared' ? 'Cleared date' : 'Effective date'} type="date" value={effectiveOn} onChange={(event) => setEffectiveOn(event.target.value)} />
        {action === 'cleared' ? (
          <div className="grid gap-4 sm:grid-cols-2">
            <Select label="Evidence source" value={evidenceType} onChange={(event) => setEvidenceType(event.target.value)}>
              <option value="bank_statement">Bank statement</option>
              <option value="bank_portal">Bank portal</option>
              <option value="accountant_review">Accountant review</option>
              <option value="payee_confirmation">Payee confirmation</option>
              <option value="other">Other</option>
            </Select>
            <Input label="Evidence reference" helperText="Statement date, transaction ID, or review reference." value={evidenceReference} onChange={(event) => setEvidenceReference(event.target.value)} />
          </div>
        ) : (
          <Input label="Reason" helperText="At least 10 characters. This correction is kept permanently." value={reason} onChange={(event) => setReason(event.target.value)} />
        )}
        {action === 'replacement_required' && (
          <div className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm leading-5 text-warning-900">
            This does not issue a second payment. {row.source_type === 'payroll_item' ? <>To make the new paycheck, choose <strong>Lost check</strong> on this row after saving.</> : 'Open this payment from the register, then choose Lost check for the next step.'}
          </div>
        )}
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        <DialogFooter>
          <Button variant="outline" onClick={onClose} disabled={saving}>Cancel</Button>
          <Button onClick={() => void submit()} disabled={saving || !valid}>{saving ? 'Saving…' : 'Save'}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

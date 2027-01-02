import { ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useNavigate, useParams, useSearchParams } from 'react-router';
import { ChevronDown } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { MobileField } from '@/components/ui/mobile-record';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { clientPayPeriodsApi } from '@/services/api';
import { cn, formatCurrency } from '@/lib/utils';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { clientPayRunStatus } from '@/lib/clientPayrollStatus';
import { ClientPayrollReview } from '@/components/client-portal/ClientPayrollReview';
import { ClientPayStubButton } from '@/components/client-portal/ClientPayStubButton';
import { PayrollCommitReceiptCard } from '@/components/payroll/PayrollCommitReceiptCard';
import { ClientPayrollTotalsCard } from '@/components/client-portal/ClientPayrollTotals';
import { MissingCheckPanel } from '@/components/client-portal/MissingCheckPanel';
import { PaydayProblem } from '@/components/client-portal/PaydayProblem';
import {
  getVisibleOptionalColumns,
  itemInsurance,
  itemTips,
  itemTipsPaidInCash,
  itemLoans,
  itemNonTaxableAdditions,
  itemOtherDeductions,
  itemRetirement,
  itemTaxes,
  numericAmount,
  type VisibleOptionalColumns,
} from './clientPayPeriodColumns';
import type { PayrollItem } from '@/types';
import { payRunsPath, safeInternalReturnPath } from '@/lib/routes';
import { parsePositiveRouteId } from '@/lib/route-params';
import { useFirmName } from '@/hooks/useFirmName';

type PeriodFiles = { ref: string; threadId: number | null };

/**
 * The payday's files page and its conversation, when this client may open
 * them: null when there are none (or the lookup failed), undefined while the
 * lookup is still on its way.
 */
function useClientPeriodFiles(startDate?: string, endDate?: string): PeriodFiles | null | undefined {
  const [files, setFiles] = useState<{ key: string; value: PeriodFiles | null } | null>(null);
  const key = startDate && endDate ? `${startDate}_${endDate}` : '';
  useEffect(() => {
    if (!key) return;
    let active = true;
    void clientPayrollSubmissionsApi.get(key).then(result => {
      if (active) setFiles({ key, value: { ref: result.data.ref, threadId: result.data.thread_id ?? null } });
    }).catch(() => { if (active) setFiles({ key, value: null }); });
    return () => { active = false; };
  }, [key]);
  if (!key) return null;
  return files?.key === key ? files.value : undefined;
}

function PeriodFilesLink({ files }: { files: PeriodFiles | null | undefined }) {
  return files ? <Link className="inline-flex min-h-11 items-center px-4 text-primary-800 underline" to={`/payroll-files/${files.ref}`}>Pay period files</Link> : null;
}

export function ClientPeriodFilesLink({ startDate, endDate }: { startDate: string; endDate: string }) {
  return <PeriodFilesLink files={useClientPeriodFiles(startDate, endDate)} />;
}

/**
 * Where a question about this payday goes, with the cursor in the message
 * box: its conversation, else a new message about this payday, else a new message.
 */
function questionHref(files: PeriodFiles | null): string {
  if (files?.threadId) return `/messages?thread_id=${files.threadId}&compose=1`;
  return files ? `/messages?period_ref=${encodeURIComponent(files.ref)}&compose=1` : '/messages?compose=1';
}

export function ClientPayPeriodDetail(): ReactElement {
  const firm = useFirmName();
  const navigate = useNavigate();
  const { companyId: companyIdParam, id } = useParams<{ companyId: string; id: string }>();
  const [searchParams] = useSearchParams();
  const companyId = parsePositiveRouteId(companyIdParam) ?? 0;
  const payPeriodId = parsePositiveRouteId(id) ?? 0;
  const routeKey = `${companyId}:${payPeriodId}`;
  const listFallback = companyId > 0 ? payRunsPath(companyId) : '/pay-periods';
  const returnTo = safeInternalReturnPath(searchParams.get('return_to'), listFallback);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [payPeriod, setPayPeriod] = useState<Awaited<ReturnType<typeof clientPayPeriodsApi.get>>['pay_period'] | null>(null);
  const [search, setSearch] = useState('');
  const [employmentType, setEmploymentType] = useState('');
  const [sort, setSort] = useState<SortKey>('name');
  const [resolvedRouteKey, setResolvedRouteKey] = useState<string | null>(null);
  const loadRequestIdRef = useRef(0);
  const resolvedPayPeriod = resolvedRouteKey === routeKey ? payPeriod : null;
  const resolvedError = resolvedRouteKey === routeKey ? error : null;
  const periodFiles = useClientPeriodFiles(resolvedPayPeriod?.start_date, resolvedPayPeriod?.end_date);

  const load = useCallback(async (retainCurrent = false): Promise<void> => {
    const requestId = ++loadRequestIdRef.current;
    const isCurrentRequest = (): boolean => loadRequestIdRef.current === requestId;

    if (![companyId, payPeriodId].every((value) => Number.isInteger(value) && value > 0)) {
      if (isCurrentRequest()) {
        setPayPeriod(null);
        setError('This pay-period link is invalid.');
        setResolvedRouteKey(routeKey);
        setLoading(false);
      }
      return;
    }

    if (!retainCurrent) {
      setLoading(true);
      setResolvedRouteKey(null);
      setPayPeriod(null);
    }
    setError(null);
    try {
      const response = await clientPayPeriodsApi.get(payPeriodId, companyId);
      if (!isCurrentRequest()) return;
      setPayPeriod(response.pay_period);
      setResolvedRouteKey(routeKey);
    } catch (err) {
      if (isCurrentRequest()) {
        setError(err instanceof Error ? err.message : 'Failed to load pay period');
        setResolvedRouteKey(routeKey);
      }
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  }, [companyId, payPeriodId, routeKey]);

  useEffect(() => {
    void load();
    return (): void => {
      loadRequestIdRef.current += 1;
    };
  }, [load]);

  const optionalColumns = useMemo(
    () => getVisibleOptionalColumns(resolvedPayPeriod?.payroll_items || []),
    [resolvedPayPeriod?.payroll_items],
  );

  const visibleItems = useMemo(() => {
    const items = resolvedPayPeriod?.payroll_items || [];
    const filtered = items.filter((item) => {
      const matchesType = !employmentType || item.employment_type === employmentType;
      const haystack = [
        item.employee_name,
        item.employment_type,
      ]
        .filter(Boolean)
        .join(' ')
        .toLowerCase();
      const matchesSearch = !search.trim() || haystack.includes(search.toLowerCase());
      return matchesType && matchesSearch;
    });
    return sortItems(filtered, sort);
  }, [employmentType, resolvedPayPeriod?.payroll_items, search, sort]);

  return (
    <div>
      <Header
        title={resolvedPayPeriod ? `${formatDate(resolvedPayPeriod.pay_date)} payday` : 'Payday'}
        description={resolvedPayPeriod ? `For ${formatDateRange(resolvedPayPeriod.start_date, resolvedPayPeriod.end_date)}` : 'Look over this payroll.'}
        actions={<>{resolvedPayPeriod && <PeriodFilesLink files={periodFiles} />}<Button variant="outline" onClick={() => navigate(returnTo)}>Back to list</Button></>}
      />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {resolvedError && resolvedPayPeriod && <ActionFeedback tone="error" message={resolvedError} />}

        {loading || resolvedRouteKey !== routeKey ? (
          <div className="py-12 text-center text-sm text-gray-500">Loading pay period...</div>
        ) : resolvedPayPeriod ? (() => {
          const showReviewAboveTable = resolvedPayPeriod.status === 'approved' && Boolean(resolvedPayPeriod.payroll_review?.published_at);
          // While the firm must act before the client can approve, it isn't ready for their review.
          const status = clientPayRunStatus({ ...resolvedPayPeriod,
            client_review_status: resolvedPayPeriod.waiting_on_firm ? 'preparing' : resolvedPayPeriod.payroll_review?.status });
          // A draft waiting for approval has its own Request changes button instead.
          const finished = resolvedPayPeriod.can_download_payroll === true;
          const problem = (person?: string) => <PaydayProblem payday={resolvedPayPeriod} person={person}
            threadId={periodFiles?.threadId ?? null} conversationKnown={periodFiles !== undefined} className={person ? undefined : '-ml-3 self-start sm:-mr-3 sm:ml-0 sm:self-auto'} />;
          return (
          <>
            {resolvedPayPeriod.totals ? (
              <>
                <div className="flex flex-col gap-1 sm:flex-row sm:items-center sm:justify-between">
                  <p className="text-sm text-neutral-700">
                    <span className="font-semibold text-neutral-950">{status}</span>
                    {' · '}{resolvedPayPeriod.totals.paycheck_count} {resolvedPayPeriod.totals.paycheck_count === 1 ? 'person' : 'people'} in this payroll
                  </p>
                  {finished && problem()}
                </div>
                <ClientPayrollTotalsCard
                  totals={resolvedPayPeriod.totals}
                  items={resolvedPayPeriod.payroll_items || []}
                  payPeriodId={resolvedPayPeriod.id}
                  companyId={companyId}
                  payDate={resolvedPayPeriod.pay_date}
                  canDownload={resolvedPayPeriod.can_download_payroll === true}
                />
              </>
            ) : (
              // An older server, or a pay line whose saved history can't be read: what it said before.
              <div className="grid grid-cols-2 gap-3 sm:gap-6 xl:grid-cols-4">
                <SummaryCard label="Employees" value={String(resolvedPayPeriod.employee_count ?? resolvedPayPeriod.payroll_items?.length ?? 0)} />
                <SummaryCard label="Pay before taxes" value={formatCurrency(resolvedPayPeriod.total_gross ?? 0)} />
                <SummaryCard label="Take-home pay" value={formatCurrency(resolvedPayPeriod.total_net ?? 0)} />
                <SummaryCard label="Status" value={status} />
                {finished && <div className="col-span-full">{problem()}</div>}
              </div>
            )}

            {resolvedPayPeriod.status === 'committed' && (
              <PayrollCommitReceiptCard
                audience="client"
                companyId={companyId}
                payPeriodId={resolvedPayPeriod.id}
                status={resolvedPayPeriod.status}
                correctionStatus={resolvedPayPeriod.correction_status}
                voidedAt={resolvedPayPeriod.voided_at}
              />
            )}

            {showReviewAboveTable && (
              <ClientPayrollReview key={routeKey} payPeriod={resolvedPayPeriod} companyId={companyId} questionHref={questionHref(periodFiles ?? null)} onDone={() => load(true)} />
            )}

            <Card>
              <CardHeader>
                <div className="flex flex-col gap-4 2xl:flex-row 2xl:items-center 2xl:justify-between">
                  <div>
                    <CardTitle>Employee payroll</CardTitle>
                    <p className="mt-1 text-sm text-gray-500">Each person’s hours, pay, taxes and how they’re paid. Take-home pay is what each person gets after taxes and deductions.</p>
                  </div>
                  <div className="flex flex-col gap-3 md:flex-row">
                    <Select aria-label="Sort people" value={sort} onChange={(e) => setSort(e.target.value as SortKey)} className="w-full md:w-56">
                      <option value="name">Sort by name</option>
                      <option value="net_desc">Take-home pay, highest first</option>
                      <option value="gross_desc">Pay before taxes, highest first</option>
                    </Select>
                    <Select aria-label="Filter by employment type" value={employmentType} onChange={(e) => setEmploymentType(e.target.value)} className="w-full md:w-44">
                      <option value="">All types</option>
                      <option value="salary">Salary</option>
                      <option value="hourly">Hourly</option>
                      <option value="contractor">Contractor</option>
                    </Select>
                    <Input aria-label="Search employees" value={search} onChange={(e) => setSearch(e.target.value)} placeholder="Search employees..." className="w-full md:w-72" />
                  </div>
                </div>
              </CardHeader>
              <CardContent className="p-0">
                <div className="space-y-3 p-3 lg:hidden" aria-label="Employee payroll details">
                  {visibleItems.map((item) => (
                    <PayrollItemMobileCard key={item.id} item={item} optionalColumns={optionalColumns} problem={finished && item.employee_name ? problem(item.employee_name) : null} />
                  ))}
                  {visibleItems.length === 0 && <p className="py-8 text-center text-sm text-neutral-500">No employees match these filters.</p>}
                </div>
                <div className="hidden lg:block">
                {/* Every person shows: the page scrolls, not the table. With many optional
                    columns it may still scroll sideways under the name and take-home pay. */}
                <Table className="[&_td]:px-3 [&_td]:py-3 [&_th]:px-3 [&_:is(td,th):first-child]:pl-6">
                  <TableHeader>
                    <TableRow>
                      <TableHead stickyLeft className={NAME_COLUMN}>Employee</TableHead>
                      <TableHead stickyLeft className={TAKE_HOME_COLUMN}>Take-home pay</TableHead>
                      <TableHead>Hours</TableHead>
                      <TableHead>Rate</TableHead>
                      <TableHead>Pay before taxes</TableHead>
                      {optionalColumns.tips && <TableHead>Tips</TableHead>}
                      {optionalColumns.nonTaxableAdditions && <TableHead>Other pay, not taxed</TableHead>}
                      <TableHead>Taxes</TableHead>
                      {optionalColumns.retirement && <TableHead>Retirement</TableHead>}
                      {optionalColumns.loans && <TableHead>Loans</TableHead>}
                      {optionalColumns.insurance && <TableHead>Insurance</TableHead>}
                      {optionalColumns.tipsPaidInCash && <TableHead>Tips paid in cash</TableHead>}
                      {optionalColumns.otherDeductions && <TableHead>Other deductions</TableHead>}
                      <TableHead>Total deductions</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody striped>
                    {visibleItems.map((item) => (
                      <PayrollItemRow key={item.id} item={item} optionalColumns={optionalColumns} problem={finished && item.employee_name ? problem(item.employee_name) : null} />
                    ))}
                  </TableBody>
                </Table>
                </div>
                {(optionalColumns.tips || optionalColumns.tipsPaidInCash) && (
                  <p className="border-t border-neutral-200 px-4 py-3 text-xs text-neutral-600 sm:px-6">
                    Tips are part of pay before taxes. Tips paid in cash were already given to the person, so they come back out of the check.
                  </p>
                )}
              </CardContent>
            </Card>

            {resolvedPayPeriod.can_download_payroll === true && (
              <MissingCheckPanel payday={resolvedPayPeriod} threadId={periodFiles?.threadId ?? null} conversationKnown={periodFiles !== undefined} />
            )}

            {!showReviewAboveTable && (
              <ClientPayrollReview key={routeKey} payPeriod={resolvedPayPeriod} companyId={companyId} questionHref={questionHref(periodFiles ?? null)} onDone={() => load(true)} />
            )}
          </>
          );
        })() : (
          <Card className="mx-auto max-w-lg">
            <CardContent className="space-y-4 py-10 text-center">
              <div className="space-y-1.5">
                <h2 className="text-lg font-semibold text-neutral-950">This pay period isn&apos;t available yet</h2>
                <p role="alert" className="text-sm text-neutral-600">
                  {resolvedError || `It may still be in draft with ${firm}, or the link may be out of date.`}
                </p>
              </div>
              <div className="flex flex-wrap justify-center gap-3">
                <Button variant="outline" onClick={() => navigate(returnTo)}>Back to pay periods</Button>
                <Button variant="ghost" onClick={() => void load()}>Try again</Button>
              </div>
            </CardContent>
          </Card>
        )}
      </div>
    </div>
  );
}

interface SummaryCardProps {
  label: string;
  value: string;
}

function SummaryCard({ label, value }: SummaryCardProps): ReactElement {
  return (
    <Card>
      <CardContent className="p-4 sm:p-6">
        <p className="text-xs font-medium text-neutral-500 sm:text-sm">{label}</p>
        <p className="mt-2 break-words text-xl font-semibold tracking-tight text-neutral-900 tabular-nums sm:mt-3 sm:text-3xl">{value}</p>
      </CardContent>
    </Card>
  );
}

interface PayrollItemRowProps {
  item: PayrollItem;
  optionalColumns: VisibleOptionalColumns;
  /** "Something wrong?" on a finished payday, or null. */
  problem: ReactElement | null;
}

function formatWholeOrCents(amount: number): string {
  const hasCents = Math.round(amount * 100) % 100 !== 0;
  return new Intl.NumberFormat('en-US', {
    style: 'currency',
    currency: 'USD',
    minimumFractionDigits: hasCents ? 2 : 0,
    maximumFractionDigits: hasCents ? 2 : 0,
  }).format(amount);
}

function formatItemHours(item: PayrollItem): string {
  const rawHours = item.total_hours ?? item.hours_worked;
  const hoursNumber = numericAmount(rawHours);
  if (item.employment_type === 'salary') {
    return hoursNumber > 0 ? String(rawHours) : 'Salary';
  }
  if (item.employment_type === 'contractor' && item.contractor_pay_type !== 'hourly' && hoursNumber <= 0) {
    return '—';
  }
  return rawHours == null ? '—' : String(rawHours);
}

function formatItemRate(item: PayrollItem): string {
  if (item.pay_rate == null) return '—';
  const rate = numericAmount(item.pay_rate);
  if (item.employment_type === 'hourly') return `${formatCurrency(rate)}/hr`;
  if (item.employment_type === 'contractor') {
    if (item.contractor_pay_type === 'hourly') return `${formatCurrency(rate)}/hr`;
    if (item.contractor_pay_type === 'flat_fee') return `${formatCurrency(rate)}/period`;
    return formatCurrency(rate);
  }
  if (item.employment_type === 'salary') {
    if (item.salary_type === 'variable' && rate === 0) return 'Variable';
    if (item.salary_type === 'per_period') return `${formatCurrency(rate)}/period`;
    if (item.salary_type === 'annual') return `${formatWholeOrCents(rate)}/yr`;
    return formatCurrency(rate);
  }
  return formatCurrency(rate);
}

const PAYMENT_LABELS: Record<string, string> = {
  paper_check: 'Paper check',
  direct_deposit: 'Bank deposit',
  none: 'No pay this time',
  correction: 'Correction, not paid out',
};

const TYPE_LABELS: Record<string, string> = { hourly: 'Hourly', salary: 'Salary', contractor: 'Contractor' };

/** "Hourly · Paper check": what kind of worker, and how they're paid this time (from the server). */
function personLine(item: PayrollItem): string {
  const type = item.employment_type ? TYPE_LABELS[item.employment_type] ?? item.employment_type : null;
  const paid = item.payment_method ? PAYMENT_LABELS[item.payment_method] : null;
  return [type, paid].filter(Boolean).join(' · ');
}

type SortKey = 'name' | 'net_desc' | 'gross_desc';

// Sorting reorders the server's rows; it adds nothing up.
function sortItems(items: PayrollItem[], sort: SortKey): PayrollItem[] {
  if (sort === 'name') return [...items].sort((a, b) => (a.employee_name ?? '').localeCompare(b.employee_name ?? ''));
  const key = sort === 'net_desc' ? 'net_pay' : 'gross_pay';
  return [...items].sort((a, b) => numericAmount(b[key]) - numericAmount(a[key]));
}

/** Phone: a short row (name, how they're paid, take-home pay) that opens on a tap. */
function PayrollItemMobileCard({ item, optionalColumns, problem }: PayrollItemRowProps): ReactElement {
  return (
    // A line whose details can't be shown starts open, so its message is never hidden.
    <details open={item.details_error ? true : undefined} className="group rounded-2xl border border-neutral-200/80 bg-white shadow-[0_14px_32px_-26px_rgba(15,23,42,0.55)] ring-1 ring-neutral-950/[0.03] open:border-primary-200">
      <summary className="flex min-h-14 cursor-pointer list-none items-center justify-between gap-3 rounded-2xl px-4 py-3 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
        <span className="min-w-0">
          <span className="block font-semibold text-neutral-950">{item.employee_name}</span>
          <span className="mt-0.5 block text-xs text-neutral-600">{personLine(item)}</span>
        </span>
        <span className="flex shrink-0 items-center gap-2">
          <span className="text-right">
            <span className="block text-xs text-neutral-600">Take-home</span>
            <span className="block font-semibold tabular-nums text-neutral-950">{formatCurrency(numericAmount(item.net_pay))}</span>
          </span>
          <ChevronDown aria-hidden="true" className="h-4 w-4 text-neutral-500 transition-transform group-open:rotate-180" />
        </span>
      </summary>
      <div className="border-t border-neutral-100 px-4 pb-4 pt-3">
        {item.pay_stub_available && <ClientPayStubButton itemId={item.id} employeeName={item.employee_name} />}
        {item.details_error ? <p className="mt-2 text-sm text-neutral-700">{item.details_error}</p> : (
          <div className="mt-2 grid grid-cols-2 gap-3">
            <MobileField label="Hours" value={formatItemHours(item)} />
            <MobileField label="Rate" value={formatItemRate(item)} />
            <MobileField label="Pay before taxes" value={formatCurrency(numericAmount(item.gross_pay))} />
            {optionalColumns.tips && <MobileField label="Tips" value={formatCurrency(itemTips(item))} />}
            {optionalColumns.nonTaxableAdditions && <MobileField label="Other pay, not taxed" value={formatCurrency(itemNonTaxableAdditions(item))} />}
            <MobileField label="Taxes" value={formatCurrency(itemTaxes(item))} />
            {optionalColumns.retirement && <MobileField label="Retirement" value={formatCurrency(itemRetirement(item))} />}
            {optionalColumns.loans && <MobileField label="Loans" value={formatCurrency(itemLoans(item))} />}
            {optionalColumns.insurance && <MobileField label="Insurance" value={formatCurrency(itemInsurance(item))} />}
            {optionalColumns.tipsPaidInCash && <MobileField label="Tips paid in cash" value={formatCurrency(itemTipsPaidInCash(item))} />}
            {optionalColumns.otherDeductions && <MobileField label="Other deductions" value={formatCurrency(itemOtherDeductions(item))} />}
            <MobileField label="Total deductions" value={formatCurrency(numericAmount(item.total_deductions))} />
          </div>
        )}
        {problem && <div className="-mx-3 mt-2">{problem}</div>}
      </div>
    </details>
  );
}

// The name and take-home pay stay put side by side, so the second starts where
// the first one's fixed width (14rem) ends. "!" because TableCell sets its own.
const NAME_COLUMN = 'w-56 min-w-56 max-w-56 border-r-0! shadow-none!';
const TAKE_HOME_COLUMN = 'left-56!';

/** Wide screens: take-home pay comes right after the name, so it's always in view. */
function PayrollItemRow({ item, optionalColumns, problem }: PayrollItemRowProps): ReactElement {
  return (
    <TableRow>
      <TableCell stickyLeft className={cn(NAME_COLUMN, 'whitespace-normal!')}>
        <div>
          <p className="font-medium text-gray-900 [overflow-wrap:anywhere]">{item.employee_name}</p>
          {item.pay_stub_available && <ClientPayStubButton itemId={item.id} employeeName={item.employee_name} compact />}
          <p className="text-xs text-gray-600">{personLine(item)}</p>
          {problem && <div className="-ml-3">{problem}</div>}
        </div>
      </TableCell>
      <TableCell stickyLeft className={cn(TAKE_HOME_COLUMN, 'font-semibold tabular-nums')}>{formatCurrency(item.net_pay ?? 0)}</TableCell>
      <TableCell>{formatItemHours(item)}</TableCell>
      <TableCell>{formatItemRate(item)}</TableCell>
      <TableCell>{formatCurrency(item.gross_pay ?? 0)}</TableCell>
      {optionalColumns.tips && <TableCell>{formatCurrency(itemTips(item))}</TableCell>}
      {item.details_error ? <TableCell colSpan={2 + optionalColumns.count} className="whitespace-normal!">{item.details_error}</TableCell> : <>
        {optionalColumns.nonTaxableAdditions && <TableCell>{formatCurrency(itemNonTaxableAdditions(item))}</TableCell>}
        <TableCell>{formatCurrency(itemTaxes(item))}</TableCell>
        {optionalColumns.retirement && <TableCell>{formatCurrency(itemRetirement(item))}</TableCell>}
        {optionalColumns.loans && <TableCell>{formatCurrency(itemLoans(item))}</TableCell>}
        {optionalColumns.insurance && <TableCell>{formatCurrency(itemInsurance(item))}</TableCell>}
        {optionalColumns.tipsPaidInCash && <TableCell>{formatCurrency(itemTipsPaidInCash(item))}</TableCell>}
        {optionalColumns.otherDeductions && <TableCell>{formatCurrency(itemOtherDeductions(item))}</TableCell>}
        <TableCell>{formatCurrency(item.total_deductions ?? 0)}</TableCell>
      </>}
    </TableRow>
  );
}

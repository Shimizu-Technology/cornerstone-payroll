import { ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useNavigate, useParams, useSearchParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { clientPayPeriodsApi } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { clientPayRunStatus } from '@/lib/clientPayrollStatus';
import { ClientPayrollReview } from '@/components/client-portal/ClientPayrollReview';
import { ClientPayStubButton } from '@/components/client-portal/ClientPayStubButton';
import { PayrollCommitReceiptCard } from '@/components/payroll/PayrollCommitReceiptCard';
import {
  getVisibleOptionalColumns,
  itemInsurance,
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

export function ClientPeriodFilesLink({ startDate, endDate }: { startDate: string; endDate: string }) {
  const [filesRef, setFilesRef] = useState<string | null>(null);
  useEffect(() => {
    let active = true;
    setFilesRef(null);
    void clientPayrollSubmissionsApi.get(`${startDate}_${endDate}`).then(result => {
      if (active) setFilesRef(result.data.ref);
    }).catch(() => {});
    return () => { active = false; };
  }, [startDate, endDate]);
  return filesRef ? <Link className="inline-flex min-h-11 items-center px-4 text-primary-800 underline" to={`/payroll-files/${filesRef}`}>Pay period files</Link> : null;
}

export function ClientPayPeriodDetail(): ReactElement {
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
  const [resolvedRouteKey, setResolvedRouteKey] = useState<string | null>(null);
  const loadRequestIdRef = useRef(0);
  const resolvedPayPeriod = resolvedRouteKey === routeKey ? payPeriod : null;
  const resolvedError = resolvedRouteKey === routeKey ? error : null;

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
    return items.filter((item) => {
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
  }, [employmentType, resolvedPayPeriod?.payroll_items, search]);

  return (
    <div>
      <Header
        title={resolvedPayPeriod ? `Pay period: ${formatDateRange(resolvedPayPeriod.start_date, resolvedPayPeriod.end_date)}` : 'Pay period'}
        description={resolvedPayPeriod ? `Pay date: ${formatDate(resolvedPayPeriod.pay_date)}` : 'Review employee payroll for this period.'}
        actions={<>{resolvedPayPeriod && <ClientPeriodFilesLink key={routeKey} startDate={resolvedPayPeriod.start_date} endDate={resolvedPayPeriod.end_date} />}<Button variant="outline" onClick={() => navigate(returnTo)}>Back to list</Button></>}
      />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {resolvedError && resolvedPayPeriod && <ActionFeedback tone="error" message={resolvedError} />}

        {loading || resolvedRouteKey !== routeKey ? (
          <div className="py-12 text-center text-sm text-gray-500">Loading pay period...</div>
        ) : resolvedPayPeriod ? (() => {
          const showReviewAboveTable = resolvedPayPeriod.status === 'approved' && Boolean(resolvedPayPeriod.payroll_review?.published_at);
          return (
          <>
            <div className="grid grid-cols-2 gap-3 sm:gap-6 xl:grid-cols-4">
              <SummaryCard label="Employees" value={String(resolvedPayPeriod.employee_count ?? resolvedPayPeriod.payroll_items?.length ?? 0)} />
              <SummaryCard label="Gross pay" value={formatCurrency(resolvedPayPeriod.total_gross ?? 0)} />
              <SummaryCard label="Net pay" value={formatCurrency(resolvedPayPeriod.total_net ?? 0)} />
              <SummaryCard label="Status" value={clientPayRunStatus({ ...resolvedPayPeriod, client_review_status: resolvedPayPeriod.payroll_review?.status })} />
            </div>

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
              <ClientPayrollReview key={routeKey} payPeriod={resolvedPayPeriod} companyId={companyId} onDone={() => load(true)} />
            )}

            <Card>
              <CardHeader>
                <div className="flex flex-col gap-4 xl:flex-row xl:items-center xl:justify-between">
                  <div>
                    <CardTitle>Employee payroll</CardTitle>
                    <p className="mt-1 text-sm text-gray-500">Hours, earnings, taxes, deductions, and net pay for this exact payroll revision.</p>
                  </div>
                  <div className="flex flex-col gap-3 md:flex-row">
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
                    <PayrollItemMobileCard key={item.id} item={item} optionalColumns={optionalColumns} />
                  ))}
                  {visibleItems.length === 0 && <p className="py-8 text-center text-sm text-neutral-500">No employees match these filters.</p>}
                </div>
                <div className="hidden lg:block">
                <Table stickyHeader containerClassName="max-h-[34rem]">
                  <TableHeader>
                    <TableRow>
                      <TableHead stickyLeft>Employee</TableHead>
                      <TableHead>Hours</TableHead>
                      <TableHead>Rate</TableHead>
                      <TableHead>Gross</TableHead>
                      {optionalColumns.nonTaxableAdditions && <TableHead>Non-taxable additions</TableHead>}
                      <TableHead>Taxes</TableHead>
                      {optionalColumns.retirement && <TableHead>Retirement</TableHead>}
                      {optionalColumns.loans && <TableHead>Loans</TableHead>}
                      {optionalColumns.insurance && <TableHead>Insurance</TableHead>}
                      {optionalColumns.otherDeductions && <TableHead>Other deductions</TableHead>}
                      <TableHead>Total deductions</TableHead>
                      <TableHead>Net pay</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody striped>
                    {visibleItems.map((item) => (
                      <PayrollItemRow key={item.id} item={item} optionalColumns={optionalColumns} />
                    ))}
                  </TableBody>
                </Table>
                </div>
              </CardContent>
            </Card>

            {!showReviewAboveTable && (
              <ClientPayrollReview key={routeKey} payPeriod={resolvedPayPeriod} companyId={companyId} onDone={() => load(true)} />
            )}
          </>
          );
        })() : (
          <Card className="mx-auto max-w-lg">
            <CardContent className="space-y-4 py-10 text-center">
              <div className="space-y-1.5">
                <h2 className="text-lg font-semibold text-neutral-950">This pay period isn&apos;t available yet</h2>
                <p role="alert" className="text-sm text-neutral-600">
                  {resolvedError || 'It may still be in draft with Cornerstone, or the link may be out of date.'}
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

function PayrollItemMobileCard({ item, optionalColumns }: PayrollItemRowProps): ReactElement {
  return (
    <MobileRecordCard>
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0">
          <p className="font-semibold text-neutral-950">{item.employee_name}</p>
          {item.pay_stub_available && <ClientPayStubButton itemId={item.id} employeeName={item.employee_name} />}
          <p className="mt-1 text-xs uppercase tracking-wide text-neutral-500">{item.employment_type}</p>
        </div>
        <div className="text-left sm:text-right">
          <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Net pay</p>
          <p className="font-semibold tabular-nums text-neutral-950">{formatCurrency(numericAmount(item.net_pay))}</p>
        </div>
      </div>
      {item.details_error ? <p className="mt-4 text-sm text-neutral-700">{item.details_error}</p> : (
        <div className="mt-4 grid grid-cols-2 gap-3">
          <MobileField label="Hours" value={formatItemHours(item)} />
          <MobileField label="Rate" value={formatItemRate(item)} />
          <MobileField label="Gross" value={formatCurrency(numericAmount(item.gross_pay))} />
          {optionalColumns.nonTaxableAdditions && <MobileField label="Non-taxable additions" value={formatCurrency(itemNonTaxableAdditions(item))} />}
          <MobileField label="Taxes" value={formatCurrency(itemTaxes(item))} />
          {optionalColumns.retirement && <MobileField label="Retirement" value={formatCurrency(itemRetirement(item))} />}
          {optionalColumns.loans && <MobileField label="Loans" value={formatCurrency(itemLoans(item))} />}
          {optionalColumns.insurance && <MobileField label="Insurance" value={formatCurrency(itemInsurance(item))} />}
          {optionalColumns.otherDeductions && <MobileField label="Other deductions" value={formatCurrency(itemOtherDeductions(item))} />}
          <MobileField label="Total deductions" value={formatCurrency(numericAmount(item.total_deductions))} />
        </div>
      )}
    </MobileRecordCard>
  );
}

function PayrollItemRow({ item, optionalColumns }: PayrollItemRowProps): ReactElement {
  return (
    <TableRow>
      <TableCell stickyLeft className="bg-inherit">
        <div>
          <p className="font-medium text-gray-900">{item.employee_name}</p>
          {item.pay_stub_available && <ClientPayStubButton itemId={item.id} employeeName={item.employee_name} compact />}
          <p className="text-xs uppercase tracking-wide text-gray-500">{item.employment_type}</p>
        </div>
      </TableCell>
      <TableCell>{formatItemHours(item)}</TableCell>
      <TableCell>{formatItemRate(item)}</TableCell>
      <TableCell>{formatCurrency(item.gross_pay ?? 0)}</TableCell>
      {item.details_error ? <TableCell colSpan={2 + optionalColumns.count}>{item.details_error}</TableCell> : <>
        {optionalColumns.nonTaxableAdditions && <TableCell>{formatCurrency(itemNonTaxableAdditions(item))}</TableCell>}
        <TableCell>{formatCurrency(itemTaxes(item))}</TableCell>
        {optionalColumns.retirement && <TableCell>{formatCurrency(itemRetirement(item))}</TableCell>}
        {optionalColumns.loans && <TableCell>{formatCurrency(itemLoans(item))}</TableCell>}
        {optionalColumns.insurance && <TableCell>{formatCurrency(itemInsurance(item))}</TableCell>}
        {optionalColumns.otherDeductions && <TableCell>{formatCurrency(itemOtherDeductions(item))}</TableCell>}
        <TableCell>{formatCurrency(item.total_deductions ?? 0)}</TableCell>
      </>}
      <TableCell className="font-semibold tabular-nums">{formatCurrency(item.net_pay ?? 0)}</TableCell>
    </TableRow>
  );
}

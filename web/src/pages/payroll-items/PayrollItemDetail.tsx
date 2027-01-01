import { formatDate, formatDateRange } from '@/lib/display-date';
import { PayrollReportReviewWarnings } from '@/components/reports/PayrollReportReviewWarnings';
import { CapturedSourceHours } from '@/components/payroll/CapturedSourceHours';
import { CertifiedPayControls } from '@/components/payroll/CertifiedPayControls';
import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import {
  ArrowLeft,
  ArrowRight,
  Banknote,
  CalendarDays,
  CheckCircle2,
  Clock3,
  FileInput,
  Printer,
  ReceiptText,
  RefreshCw,
  ShieldCheck,
  UserRound,
} from 'lucide-react';
import { Link, useLocation, useParams, useSearchParams } from 'react-router';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { Header } from '@/components/layout/Header';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { formatCurrency, formatGuamDateTime } from '@/lib/utils';
import {
  currentAppPath,
  employeePath,
  payrollItemPath,
  payRunPath,
  payRunsPath,
  safeInternalReturnPath,
} from '@/lib/routes';
import { employeesApi, payrollItemsApi, payPeriodsApi } from '@/services/api';
import type { Employee, PayPeriod, PayrollItem } from '@/types';
import { parsePositiveRouteId } from '@/lib/route-params';
import { payrollTaxSummary, type PayrollComponentDisclosure } from '@/lib/payroll-tax-summary';
import { hoursSourceLabel } from '@/lib/importSources';
import { GUAM_INCOME_TAX } from '@/lib/payrollLabels';
import { payRunPaymentDisplay } from '@/lib/payroll-payment-label';
import { PayrollResultBreakdown, PaycheckRetirementContext, PaycheckWithholdingContext } from '@/components/payroll/PayrollResultBreakdown';

interface PayrollItemDetailProps {
  record?: { companyId: number; payRunId: number; payrollItemId: number };
  embedded?: boolean;
}

export function PayrollItemDetail({ record, embedded = false }: PayrollItemDetailProps = {}): ReactElement {
  const { activeCompany } = useCompany();
  const readOnly = !canWriteCompany(activeCompany);
  const { companyId: companyIdParam, id: payRunIdParam, payrollItemId: payrollItemIdParam } = useParams<{
    companyId: string;
    id: string;
    payrollItemId: string;
  }>();
  const companyId = record?.companyId ?? parsePositiveRouteId(companyIdParam) ?? 0;
  const payRunId = record?.payRunId ?? parsePositiveRouteId(payRunIdParam) ?? 0;
  const payrollItemId = record?.payrollItemId ?? parsePositiveRouteId(payrollItemIdParam) ?? 0;
  const location = useLocation();
  const [searchParams] = useSearchParams();
  const [payRun, setPayRun] = useState<PayPeriod | null>(null);
  const [payrollItem, setPayrollItem] = useState<PayrollItem | null>(null);
  const [employee, setEmployee] = useState<Employee | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [resolvedRouteKey, setResolvedRouteKey] = useState<string | null>(null);
  const loadRequestIdRef = useRef(0);
  const routeKey = `${companyId}:${payRunId}:${payrollItemId}`;

  const hasValidCompanyId = Number.isInteger(companyId) && companyId > 0;
  const hasValidPayRunId = Number.isInteger(payRunId) && payRunId > 0;
  const fallback = hasValidCompanyId && hasValidPayRunId
    ? payRunPath(companyId, payRunId, 'overview')
    : hasValidCompanyId ? payRunsPath(companyId) : '/pay-periods';
  const returnTo = safeInternalReturnPath(searchParams.get('return_to'), fallback);
  const currentPath = currentAppPath(location.pathname, location.search);

  const load = useCallback(async (): Promise<void> => {
    const requestId = ++loadRequestIdRef.current;
    const isCurrentRequest = (): boolean => loadRequestIdRef.current === requestId;

    if (![companyId, payRunId, payrollItemId].every((value) => Number.isInteger(value) && value > 0)) {
      if (isCurrentRequest()) {
        setError('This payroll-item link is invalid.');
        setResolvedRouteKey(routeKey);
        setLoading(false);
      }
      return;
    }

    setLoading(true);
    setResolvedRouteKey(null);
    setError(null);
    setPayRun(null);
    setPayrollItem(null);
    setEmployee(null);
    try {
      const [payRunResponse, payrollItemResponse] = await Promise.all([
        payPeriodsApi.get(payRunId, companyId),
        payrollItemsApi.get(payRunId, payrollItemId, companyId),
      ]);
      if (!isCurrentRequest()) return;
      const summaryItem = payRunResponse.pay_period.payroll_items?.find((item) => item.id === payrollItemId);
      const mergedItem: PayrollItem = { ...summaryItem, ...payrollItemResponse.payroll_item };
      if (!Number.isInteger(mergedItem.employee_id) || mergedItem.employee_id < 1) {
        throw new Error('This payroll item is not linked to an employee record.');
      }
      const employeeResponse = await employeesApi.get(mergedItem.employee_id, companyId);
      if (!isCurrentRequest()) return;
      setPayRun(payRunResponse.pay_period);
      setPayrollItem(mergedItem);
      setEmployee(employeeResponse.data);
      setResolvedRouteKey(routeKey);
    } catch (loadError) {
      if (isCurrentRequest()) {
        setError(loadError instanceof Error ? loadError.message : 'Could not load this payroll item.');
        setResolvedRouteKey(routeKey);
      }
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  }, [companyId, payRunId, payrollItemId, routeKey]);

  useEffect(() => {
    void load();
    return (): void => {
      loadRequestIdRef.current += 1;
    };
  }, [load]);

  if (loading || resolvedRouteKey !== routeKey) {
    return <WorkspaceLoader label="Loading payroll item" />;
  }

  if (!payRun || !payrollItem || !employee || error) {
    return (
      <div className="p-4 sm:p-6 lg:p-8">
        <Card className="mx-auto max-w-2xl border-danger-200 bg-danger-50">
          <CardContent className="p-6">
            <p className="text-xs font-bold uppercase tracking-[0.14em] text-danger-700">Payroll item unavailable</p>
            <h1 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-neutral-950">This payroll item could not be opened</h1>
            <p className="mt-2 text-sm leading-6 text-neutral-700">{error || 'The record may no longer exist, or the link may belong to another client or pay run.'}</p>
            <div className="mt-4 flex flex-wrap gap-2"><Button onClick={() => void load()}><RefreshCw className="mr-2 h-4 w-4" />Try again</Button><Link className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700" to={returnTo}><ArrowLeft className="h-4 w-4" />Back</Link></div>
          </CardContent>
        </Card>
      </div>
    );
  }

  const employeeName = `${employee.first_name} ${employee.last_name}`;
  const taxes = payrollTaxSummary(payrollItem).total;
  const disclosure = (payrollItem as PayrollItem & { component_disclosure?: PayrollComponentDisclosure }).component_disclosure;
  const inputSource = payrollItem.period_pay_evidence?.source_type === 'mosa_change_workbook'
    ? hoursSourceLabel('mosa_revel')
    : hoursSourceLabel(payrollItem.import_source || payrollItem.timekeeping_source);
  const importedComponents = (payrollItem.payroll_field_entries || []).filter((entry) => entry.source === 'import' && entry.active !== false);
  const isDirectDeposit = payrollItem.effective_payment_delivery_method === 'direct_deposit';
  const bankConfirmation = payrollItem.payment_confirmation;
  const bankPaymentDescription = payrollItem.voided ? 'Voided payroll item' : bankConfirmation
    ? `Bank paid ${formatDate(bankConfirmation.settled_on)} · ${bankConfirmation.bank_reference}`
    : 'Direct-deposit stub; transfer not confirmed';
  const paymentDisplay = payRunPaymentDisplay(payrollItem, { committed: payRun.status === 'committed', rehearsal: false, canPreview: false });
  const hasSavedCheckEvidence = Boolean(payrollItem.check_number || payrollItem.check_prepared_at || payrollItem.check_printed_at
    || ['prepared', 'printed', 'delivered', 'voided'].includes(payrollItem.check_status || ''));
  const statementOnly = ['calculated', 'approved', 'committed'].includes(payRun.status)
    && payrollItem.earnings_statement_eligible === true && !payrollItem.voided
    && !hasSavedCheckEvidence && Number(payrollItem.net_pay || 0) <= 0;

  return (
    <div>
      {readOnly && <p role="status" className="border-b border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900 sm:px-6 lg:px-8">{companyReadOnlyMessage(activeCompany)}</p>}
      {payrollItem.ytd_review?.required && <p role="alert" className="border-b border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900 sm:px-6 lg:px-8">{payrollItem.ytd_review.message}</p>}
      {!embedded && <Header
        title={`${employeeName} · ${formatDate(payRun.pay_date)}`}
        description={`${formatDateRange(payRun.start_date, payRun.end_date)} · Payroll item #${payrollItem.id}`}
        actions={<div className="flex w-full flex-wrap gap-2 sm:w-auto sm:justify-end"><Link className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 transition hover:border-primary-300 hover:text-primary-800" to={returnTo}><ArrowLeft className="h-4 w-4" />Back</Link><Link className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-4 text-sm font-semibold text-white transition hover:bg-primary-800" to={employeePath(companyId, employee.id, 'pay-history', { returnTo: currentPath })}><UserRound className="h-4 w-4" />Employee workspace</Link></div>}
      />}

      <section className="border-b border-neutral-200 bg-neutral-50/70 px-4 py-4 sm:px-6 lg:px-8" aria-label="Payroll item identity">
        <div className="flex flex-wrap items-center gap-2">
          <Badge variant={payrollItem.voided ? 'danger' : payRun.status === 'committed' ? 'success' : 'default'}>{payrollItem.voided ? 'Voided' : payRun.status === 'committed' ? 'Finalized' : 'In progress'}</Badge>
          <Badge variant="default">{payrollItem.employment_type}</Badge>
          {payrollItem.check_number && <Badge variant={payrollItem.check_prepared_at || payrollItem.check_printed_at ? 'success' : 'info'}>Check #{payrollItem.check_number}</Badge>}
          {statementOnly ? <Badge variant="default">Earnings statement only</Badge> : isDirectDeposit && <Badge variant="info">Direct deposit · earnings stub</Badge>}
        </div>
      </section>

      <div className={embedded ? "space-y-5 pt-4" : "space-y-6 p-4 sm:p-6 lg:p-8"}>
        {!embedded && <nav aria-label="Payroll item relationships" className="grid gap-4 sm:grid-cols-2">
          <RelationshipLink icon={UserRound} eyebrow="Employee" title={employeeName} detail="Open pay setup, history, and activity" href={employeePath(companyId, employee.id, 'overview', { returnTo: currentPath })} />
          <RelationshipLink icon={CalendarDays} eyebrow="Source pay run" title={formatDateRange(payRun.start_date, payRun.end_date)} detail={`Pay date ${formatDate(payRun.pay_date)} · ${payRun.status}`} href={payRunPath(companyId, payRun.id, 'overview', { returnTo: currentPath })} />
        </nav>}

        <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
          <Metric icon={Banknote} label="Gross pay" value={formatCurrency(Number(payrollItem.gross_pay || 0))} detail={`${Number(payrollItem.total_hours || 0).toFixed(2)} total hours`} />
          <Metric icon={ShieldCheck} label="Employee taxes" value={formatCurrency(taxes)} detail={`${GUAM_INCOME_TAX}, Social Security, and Medicare`} />
          <Metric icon={ReceiptText} label="Other deductions" value={formatCurrency(Number(payrollItem.total_deductions || 0) - taxes)} detail="Retirement, loans, insurance, and fields" />
          <Metric icon={CheckCircle2} label="Net pay" value={formatCurrency(Number(payrollItem.net_pay || 0))} detail={statementOnly ? paymentDisplay.description : isDirectDeposit ? bankPaymentDescription : payrollItem.check_number ? `Check #${payrollItem.check_number}` : 'Check not assigned'} />
        </div>

        <CertifiedPayControls companyId={companyId} payRun={payRun} payrollItem={payrollItem} employeeName={employeeName}
          canWrite={!readOnly} onDone={() => void load()} />

        <details open={!embedded}><summary className="mb-4 cursor-pointer py-2 font-semibold text-primary-800">Source and payment details</summary>
        <div className="grid gap-6 lg:grid-cols-2">
          <Card>
            <CardHeader><CardTitle>Input and calculation context</CardTitle><p className="mt-2 text-sm text-neutral-500">The source signals behind this exact payroll result.</p></CardHeader>
            <CardContent className="grid gap-4 sm:grid-cols-2">
              <ContextRow icon={FileInput} label="Input source" value={inputSource} />
              {payrollItem.hours_source_label && <ContextRow icon={Clock3} label="Hours source" value={payrollItem.hours_source_label} />}
              <ContextRow icon={Clock3} label="Regular hours" value={Number(payrollItem.hours_worked || 0).toFixed(2)} />
              <ContextRow icon={Clock3} label="Overtime hours" value={Number(payrollItem.overtime_hours || 0).toFixed(2)} />
              <ContextRow icon={Banknote} label="Applied pay rate" value={payrollItem.pay_rate_explanation
                ? <PayrollRateDetails rate={payrollItem.pay_rate_explanation} />
                : formatCurrency(Number(payrollItem.pay_rate || 0))} />
              {payrollItem.period_pay_evidence && <ContextRow icon={Banknote} label="Pay this person" value={formatCurrency(Number(payrollItem.period_pay_evidence.amount || 0))} />}
              <ContextRow icon={Banknote} label="One-time bonus" value={formatCurrency(Number(payrollItem.bonus || 0))} />
              <ContextRow icon={ReceiptText} label="Reported tips" value={formatCurrency(Number(payrollItem.reported_tips || 0))} />
              {payrollItem.period_pay_evidence && <ContextRow icon={FileInput} label="Period-pay source" value={payrollItem.period_pay_evidence.source} />}
            </CardContent>
          </Card>

          <Card>
            <CardHeader><CardTitle>Payment context</CardTitle><p className="mt-2 text-sm text-neutral-500">{statementOnly ? 'An earnings statement records this payroll activity; no payment is issued.' : 'Payment method for this run; finalized when payroll is committed.'}</p></CardHeader>
            <CardContent className="grid gap-4 sm:grid-cols-2">
              <ContextRow icon={Banknote} label="Method" value={statementOnly ? paymentDisplay.method : isDirectDeposit ? bankConfirmation ? 'Direct deposit' : 'Direct deposit (stub only)' : 'Paper check'} />
              {statementOnly ? (
                <ContextRow icon={ReceiptText} label="Payment status" value={paymentDisplay.status} />
              ) : isDirectDeposit ? (
                <>
                  <ContextRow icon={ReceiptText} label="Stub status" value={payrollItem.voided ? 'Retained document; payroll item is voided' : bankConfirmation ? 'Available to print; not payment evidence' : 'Available to print; bank transfer not confirmed'} />
                  {bankConfirmation && <>
                    <ContextRow icon={CheckCircle2} label="Payment status" value={payrollItem.voided ? 'Voided' : 'Bank payment confirmed'} />
                    <ContextRow icon={CalendarDays} label={payrollItem.voided ? 'Retained bank settlement' : 'Bank settled on'} value={formatDate(bankConfirmation.settled_on)} />
                    <ContextRow icon={ReceiptText} label="Bank reference" value={bankConfirmation.bank_reference} verbatim />
                    <ContextRow icon={Clock3} label="Confirmation recorded" value={formatGuamDateTime(bankConfirmation.confirmed_at)} />
                  </>}
                </>
              ) : (
                <>
                  <ContextRow icon={Printer} label="Check number" value={payrollItem.check_number || 'Not assigned'} />
                  <ContextRow icon={Printer} label="Check status" value={payrollItem.voided ? 'Voided' : payrollItem.check_status === 'delivered' ? 'Issued' : payrollItem.check_status === 'printed' ? 'Printed' : payrollItem.check_status === 'prepared' ? 'Prepared' : payrollItem.check_number ? 'Assigned' : 'Pending'} />
                  <ContextRow icon={Printer} label="Print count" value={String(payrollItem.check_print_count || 0)} />
                  <ContextRow icon={CalendarDays} label="Printed at" value={payrollItem.check_printed_at ? formatGuamDateTime(payrollItem.check_printed_at) : 'Not printed'} />
                </>
              )}
              <ContextRow icon={CalendarDays} label="Pay date" value={payrollItem.check_date ? formatDate(payrollItem.check_date) : formatDate(payRun.pay_date)} />
              <ContextRow icon={ReceiptText} label="Memo" value={payrollItem.check_memo || 'No memo'} />
            </CardContent>
          </Card>
        </div>

        </details>

        <CapturedSourceHours key={payrollItem.id} item={payrollItem} payPeriod={payRun} />

        {importedComponents.length > 0 && (
          <Card>
            <CardHeader><CardTitle>Typed one-time items</CardTitle><p className="mt-2 text-sm text-neutral-500">Period-only components retained from the reviewed change workbook.</p></CardHeader>
            <CardContent className="grid gap-4 md:grid-cols-2">
              {importedComponents.map((entry, index) => (
                <div key={`${entry.id || entry.label}-${index}`} className="rounded-2xl border border-neutral-200 bg-neutral-50 p-4">
                  <div className="flex items-start justify-between gap-4">
                    <div>
                      <p className="font-semibold text-neutral-950">{entry.label}</p>
                      <p className="mt-2 text-xs capitalize text-neutral-500">{entry.tax_treatment.replaceAll('_', ' ')} · {entry.category.replaceAll('_', ' ')}</p>
                    </div>
                    <p className={entry.kind === 'deduction' ? 'font-bold text-rose-700' : 'font-bold text-emerald-700'}>{formatCurrency(Number(entry.amount || 0))}</p>
                  </div>
                  <p className="mt-4 text-sm text-neutral-700">Source: {String(entry.metadata?.source || 'Reviewed change workbook')}</p>
                  {Boolean(entry.metadata?.payee_name) && <p className="mt-2 text-sm text-neutral-700">Payee: {String(entry.metadata?.payee_name)}</p>}
                  {entry.notes && <p className="mt-2 text-sm text-neutral-500">{entry.notes}</p>}
                </div>
              ))}
            </CardContent>
          </Card>
        )}

        <PayrollReportReviewWarnings warnings={disclosure?.review_warnings} />
        {disclosure && <PayrollResultBreakdown disclosure={disclosure} />}
        {payrollItem.employment_type !== 'contractor' && <details open={!embedded}>
          <summary className="cursor-pointer py-2 font-semibold text-primary-800">Withholding and retirement setup</summary>
          <div className="mt-4 space-y-4"><PaycheckWithholdingContext item={payrollItem} provenance={disclosure?.w4_provenance} /><PaycheckRetirementContext item={payrollItem} isCorrection={!!payrollItem.correction_for_payroll_item_id || (payRun.cycle === 'supplemental' && !!payRun.corrects_pay_period_id)} /></div>
        </details>}

        <p className="text-xs leading-5 text-neutral-400">Canonical record: {payrollItemPath(companyId, payRun.id, payrollItem.id)}</p>
      </div>
    </div>
  );
}

interface RelationshipLinkProps {
  icon: typeof UserRound;
  eyebrow: string;
  title: string;
  detail: string;
  href: string;
}

function RelationshipLink({ icon: Icon, eyebrow, title, detail, href }: RelationshipLinkProps): ReactElement {
  return <Link to={href} className="group grid min-h-24 grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-4 rounded-[1.35rem] border border-neutral-200 bg-white p-4 shadow-sm transition hover:-translate-y-0.5 hover:border-primary-300 hover:shadow-md"><span className="flex h-11 w-11 items-center justify-center rounded-2xl bg-primary-50 text-primary-700"><Icon className="h-5 w-5" /></span><span><span className="block text-xs font-bold uppercase tracking-[0.12em] text-neutral-400">{eyebrow}</span><span className="mt-2 block font-display text-lg font-bold text-neutral-950 group-hover:text-primary-800">{title}</span><span className="mt-2 block text-sm text-neutral-500">{detail}</span></span><ArrowRight className="h-5 w-5 text-neutral-300 transition group-hover:translate-x-1 group-hover:text-primary-700" /></Link>;
}

interface MetricProps {
  icon: typeof Banknote;
  label: string;
  value: string | ReactElement;
  detail: string;
}

function Metric({ icon: Icon, label, value, detail }: MetricProps): ReactElement {
  return <Card><CardContent className="p-4"><span className="flex h-10 w-10 items-center justify-center rounded-2xl bg-primary-50 text-primary-700"><Icon className="h-5 w-5" /></span><p className="mt-4 text-xs font-bold uppercase tracking-[0.12em] text-neutral-400">{label}</p><p className="mt-2 font-display text-2xl font-extrabold tracking-tight text-neutral-950">{value}</p><p className="mt-2 text-sm text-neutral-500" style={{ overflowWrap: 'anywhere' }}>{detail}</p></CardContent></Card>;
}

interface ContextRowProps {
  icon: typeof Banknote;
  label: string;
  value: string | ReactElement;
  verbatim?: boolean;
}

function ContextRow({ icon: Icon, label, value, verbatim = false }: ContextRowProps): ReactElement {
  return <div className="flex items-start gap-4"><span className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl bg-neutral-100 text-neutral-600"><Icon className="h-4 w-4" /></span><div className="min-w-0"><p className="text-xs font-bold uppercase tracking-[0.1em] text-neutral-400">{label}</p>{typeof value === 'string' ? <p className="mt-2 text-sm font-semibold capitalize text-neutral-800" style={verbatim ? { textTransform: 'none', overflowWrap: 'anywhere' } : undefined}>{value}</p> : value}</div></div>;
}
import { PayrollRateDetails } from '@/components/payroll/PayrollRateDetails';

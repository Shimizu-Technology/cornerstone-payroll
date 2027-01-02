import { RemittanceEstimatePanel, type RemittanceEstimateFirstPage } from './RemittanceEstimatePanel';
import { formatDate, formatDateRange, parseDay } from '@/lib/display-date';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useMemo, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { AlertTriangle, CalendarClock, CheckCircle2, ReceiptText } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Select } from '@/components/ui/select';
import { LiabilityDueDateEditor } from './LiabilityDueDateEditor';
import { ALL_PAYDAYS, paydayChoices, spansQuarters, startOfLastQuarter } from './combinedPaymentChoices';
import { formatCurrency } from '@/lib/utils';
import { payrollLiabilityCenterApi } from '@/services/api';
import type { RemittanceEstimateRow } from '@/services/remittance-estimates';
import type {
  PayrollLiabilityCenter as PayrollLiabilityCenterData,
  PayrollLiabilityCenterObligation,
  PayrollLiabilityObligationStatus,
} from '@/types';
import { AlreadyPaidButton } from './AlreadyPaidButton';
import { RemittanceRecordingPanel } from './RecordPaymentDialog';
import { OBLIGATION_STATUS, PAYMENT_STATUS, paymentLinkPath } from '@/components/checks/paymentStatus';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

interface Props {
  center: PayrollLiabilityCenterData | null;
  selectedCompanyId: number | null;
  loading: boolean;
  estimateSettingsPath?: string;
  paydayId?: number;
  error: string | null;
  /** View-only people see what is owed and paid, and nothing that changes it. */
  readOnly?: boolean;
  /** `paid`: the payment was already made outside the app, and is being recorded. */
  onPrepare: (obligations: PayrollLiabilityCenterObligation[], options?: { paid?: boolean }) => void;
  onUpdated: (center: PayrollLiabilityCenterData) => void;
}

const STATUS_CLASS: Record<PayrollLiabilityObligationStatus, string> = {
  unpaid: 'bg-neutral-100 text-neutral-700',
  partially_prepared: 'bg-primary-100 text-primary-800',
  prepared: 'bg-primary-100 text-primary-800',
  partially_paid: 'bg-warning-100 text-warning-900',
  paid: 'bg-success-100 text-success-800',
  overdue: 'bg-danger-100 text-danger-800',
  credit: 'bg-warning-100 text-warning-900',
};


const CATEGORY_LABELS: Record<string, string> = {
  guam_income_tax_withheld: 'Guam income tax withheld',
  social_security_employee: 'Employee Social Security',
  social_security_employer: 'Employer Social Security',
  medicare_employee: 'Employee Medicare',
  medicare_employer: 'Employer Medicare',
  additional_medicare_employee: 'Additional Medicare',
  retirement_employee: 'Employee 401(k)',
  roth_retirement_employee: 'Employee Roth 401(k)',
  retirement_employer: 'Employer 401(k)',
  roth_retirement_employer: 'Employer Roth contribution',
  insurance_employee: 'Employee insurance',
  garnishment: 'Garnishment',
  child_support: 'Child support',
  benefit_employee: 'Employee benefit',
  benefit_employer: 'Employer benefit',
  other_payroll_liability: 'Other payroll liability',
};

/** One agency's payment for several paydays, before it is prepared. */
interface Combining {
  companyId: number;
  authority: string;
  /** The paydays and amounts as they were when the window opened. */
  opened: string;
  /** One month, one quarter, or every unpaid payday. Null until someone picks. */
  choice: string | null;
}

// What a payment would cover now: an unpaid payday with something not prepared yet.
function preparable(obligations: PayrollLiabilityCenterObligation[]) {
  return obligations.filter((item) => item.status !== 'paid' && item.unreserved_amount > 0);
}

function coverage(obligations: PayrollLiabilityCenterObligation[]): string {
  return obligations.map((item) => `${item.key}=${Math.round(item.unreserved_amount * 100)}`).join('|');
}

/**
 * Taxes owed, and the window that shows what a combined payment covers. The
 * window keeps only the client, the agency and the chosen month or quarter: its
 * paydays and amounts always come from the newest figures, and it closes once
 * there is nothing to combine.
 */
export function PayrollLiabilityCenter(props: Props) {
  const { center, selectedCompanyId, loading, error, readOnly = false, onPrepare } = props;
  const [combining, setCombining] = useState<Combining | null>(null);
  const unpaid = combining && center && !readOnly && !error && center.company_id === combining.companyId
    && (selectedCompanyId === null || selectedCompanyId === combining.companyId)
    ? preparable(unpaidByAgency(center).find((group) => group.authority === combining.authority)?.obligations ?? []) : [];
  // Closed for good, so it can't come back by itself after a switch there and back.
  if (combining && unpaid.length < 2) setCombining(null);
  const choices = paydayChoices(unpaid);
  // The oldest month comes first when there are several: it is due first, and
  // one payment shouldn't mix months unless someone asks it to.
  const chosen = choices.find((item) => item.value === combining?.choice) ?? choices[0];
  const covered = chosen?.obligations ?? [];
  return <>
    <LiabilityCenter {...props} onCombine={(authority, obligations) => {
      if (center) setCombining({ companyId: center.company_id, authority, opened: coverage(obligations), choice: null });
    }} />
    {combining && unpaid.length > 1 && chosen && <CombinedPaymentDialog obligations={covered} checking={loading} changed={coverage(unpaid) !== combining.opened}
      choices={choices} choice={chosen.value} onChoose={(choice) => setCombining({ ...combining, choice })}
      onClose={() => setCombining(null)} onContinue={() => { setCombining(null); onPrepare(covered); }} />}
  </>;
}

// Every unpaid amount always shows, whatever its date, so last December's
// taxes don't drop off on January 1. The date range narrows only the paid
// history listed below them. Record payment always reads the whole center.
function LiabilityCenter({ center, selectedCompanyId, estimateSettingsPath, paydayId, loading, error, readOnly = false, onPrepare, onUpdated, onCombine }: Props & {
  onCombine: (authority: string, obligations: PayrollLiabilityCenterObligation[]) => void;
}) {
  const firm = useFirmName();
  const [savingKey, setSavingKey] = useState<string | null>(null);
  const [actionError, setActionError, actionErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [paidFrom, setPaidFrom] = useState(() => startOfLastQuarter(guamBusinessDate()));
  const [paidTo, setPaidTo] = useState(() => guamBusinessDate());
  const [firstPage, setFirstPage] = useState<RemittanceEstimateFirstPage | null>(null);
  const showEstimates = center && center.remittance_estimates_enabled !== false &&
    (selectedCompanyId === null || selectedCompanyId === center.company_id);
  const activeFirstPage = showEstimates && firstPage?.companyId === center.company_id ? firstPage : null;
  const estimateByObligation = useMemo(() => new Map(
    activeFirstPage?.rows.map(row => [`${row.pay_period_id}:${row.authority}`, row]),
  ), [activeFirstPage]);

  const unpaidGroups = useMemo(() => (center ? unpaidByAgency(center) : []), [center]);
  const unpaidByMonth = useMemo(() => {
    const months = new Map<string, number>();
    for (const { pay_date, outstanding_amount } of center?.obligations ?? []) {
      if (outstanding_amount === 0) continue;
      const month = pay_date.slice(0, 7);
      months.set(month, (months.get(month) ?? 0) + Math.round(outstanding_amount * 100));
    }
    return [...months].filter(([, cents]) => cents !== 0).sort(([a], [b]) => b.localeCompare(a));
  }, [center]);
  const allPaid = useMemo(() => (center?.obligations ?? []).filter((obligation) => obligation.status === 'paid'), [center]);
  const paidHistory = useMemo(() => allPaid
    .filter((obligation) => (!paidFrom || obligation.pay_date >= paidFrom) && (!paidTo || obligation.pay_date <= paidTo))
    .sort((a, b) => b.pay_date.localeCompare(a.pay_date) || a.authority.localeCompare(b.authority)), [allPaid, paidFrom, paidTo]);
  const paidElsewhere = allPaid.length - paidHistory.length;
  // The server's totals cover every payroll: what is still owed, and what is
  // prepared but not paid yet. Only the paid figure follows the date range.
  const unpaidOwed = center?.totals.outstanding_amount ?? 0;
  const unpaidPrepared = Math.max((center?.totals.prepared_amount ?? 0) - (center?.totals.paid_amount ?? 0), 0);
  const paidInRange = paidHistory.reduce((sum, item) => sum + item.paid_amount, 0);

  const saveDueDate = async (
    obligation: PayrollLiabilityCenterObligation, dueDate: string, reason?: string, estimateShown?: string,
  ) => {
    setSavingKey(obligation.key);
    setActionError(null);
    try {
      const response = await payrollLiabilityCenterApi.updateDueDate({
        pay_period_id: obligation.pay_period_id,
        authority: obligation.authority,
        due_date: dueDate,
        ...(reason ? { reason } : {}),
        ...(estimateShown ? { estimate_shown_on: estimateShown } : {}),
      });
      onUpdated(response.payroll_liability_center);
      return true;
    } catch (caught) {
      setActionError(caught instanceof Error ? caught.message : 'Unable to save the due date');
      return false;
    } finally {
      setSavingKey(null);
    }
  };

  if (loading) {
    return <Card className="p-4 sm:p-6"><div className="h-6 w-56 animate-pulse rounded-lg bg-neutral-200" /><div className="mt-4 h-24 animate-pulse rounded-xl bg-neutral-100" /></Card>;
  }

  if (error) {
    return <Card className="border-danger-200 bg-danger-50 p-4 sm:p-6"><div className="flex gap-4"><AlertTriangle className="mt-2 h-5 w-5 text-danger-600" /><div><h2 className="font-semibold text-danger-900">Taxes owed couldn’t load</h2><p className="mt-2 text-sm text-danger-800">{error}</p></div></div></Card>;
  }

  if (!center) return null;

  const paydayObligations = paydayId === undefined ? [] : center.obligations.filter(row => row.pay_period_id === paydayId);
  return (
    <Card className="@container overflow-hidden">
      <RemittanceRecordingPanel key={`remittance-recording-${center.company_id}`} center={center} readOnly={readOnly} onUpdated={onUpdated}>
        {(recordAction, recordingPending) => <>
      {paydayId !== undefined && (
        <section aria-labelledby="this-payday-taxes" className="space-y-3 border-b border-neutral-200 p-4 sm:p-6">
          <h2 id="this-payday-taxes" className="text-base font-semibold text-neutral-950">
            This payday{paydayObligations[0] && ` · ${formatDate(paydayObligations[0].pay_date)}`}
          </h2>
          {paydayObligations.length ? (
            <div className="grid gap-2 @min-[36rem]:grid-cols-2">
              {paydayObligations.map(row => <Summary key={row.key} label={row.authority} value={row.calculated_amount}
                valueLabel="Taxes for this payday" detail={balanceText(row.outstanding_amount)} />)}
            </div>
          ) : <p className="text-sm text-neutral-600">No tax or withholding amounts are recorded for this payday.</p>}
        </section>
      )}
      <div className="space-y-4 border-b border-neutral-200 p-4 sm:p-6">
        <div className="grid grid-cols-1 gap-2 @min-[36rem]:grid-cols-3">
          <Summary label={unpaidOwed < 0 ? 'Overpaid' : 'Still owed'} detail="All unpaid paydays" value={Math.abs(unpaidOwed)} tone={center.totals.overdue_count > 0 ? 'danger' : 'warning'} />
          <Summary label="Prepared, not paid yet" detail="Payments waiting to be issued" value={unpaidPrepared} />
          <Summary label="Paid in this date range" detail="Listed in Paid history below" value={paidInRange} tone="success" />
        </div>
        {unpaidByMonth.length > 0 && <section aria-labelledby="owed-by-payday-month">
          <h2 id="owed-by-payday-month" className="text-sm font-semibold text-neutral-950">Balance by payday month</h2>
          <dl className="mt-2 grid gap-2 text-sm @min-[36rem]:grid-cols-2 @min-[60rem]:grid-cols-3">
            {unpaidByMonth.map(([month, cents]) => {
              const day = parseDay(`${month}-01`);
              return <div key={month} className="flex flex-wrap justify-between gap-x-3 rounded-lg bg-neutral-50 px-3 py-2">
                <dt className="text-neutral-700">{day ? paydayMonth.format(day) : month}</dt>
                <dd className="font-semibold tabular-nums text-neutral-950">{balanceText(cents / 100)}</dd>
              </div>;
            })}
          </dl>
        </section>}
        <div className="grid gap-3 text-sm leading-6 text-neutral-700 @min-[48rem]:grid-cols-2">
          <p><span className="font-semibold text-neutral-900">Guam Department of Revenue and Taxation (DRT)</span> gets the Guam income tax withheld from paychecks, paid by check to the Treasurer of Guam.</p>
          <p><span className="font-semibold text-neutral-900">United States Treasury</span> gets Social Security and Medicare (employee and employer shares), usually paid on EFTPS, the federal tax payment website.</p>
        </div>
      </div>

      {showEstimates && (
        <RemittanceEstimatePanel key={center.company_id} companyId={center.company_id} revision={center} readOnly={readOnly} onUpdated={onUpdated} onFirstPage={setFirstPage} />
      )}

      {actionError && <ActionFeedback retryKey={actionErrorFeedbackAttempt} tone="error" message={actionError} />}

      <h2 className="px-4 pt-4 text-base font-semibold text-neutral-950 sm:px-6 sm:pt-6">Unpaid <span className="font-normal text-neutral-600">· every payroll, newest first</span></h2>
      {unpaidGroups.length === 0 ? (
        <div className="p-6 text-center"><CheckCircle2 className="mx-auto h-8 w-8 text-success-600" /><p className="mt-2 font-semibold text-neutral-900">Nothing unpaid</p><p className="mt-2 text-sm text-neutral-500">{center.obligations.length === 0 ? 'Committed payrolls will appear here automatically.' : 'Every committed payroll’s taxes are paid.'}</p></div>
      ) : (
        <div className="divide-y divide-neutral-200">
          {unpaidGroups.map(({ authority, obligations }, index) => {
            // One blue button: the first agency that has paydays to prepare together.
            const isNext = unpaidGroups.findIndex((group) => preparable(group.obligations).length > 1) === index;
            const unreserved = obligations.reduce((sum, item) => sum + Math.max(item.unreserved_amount, 0), 0);
            const outstanding = obligations.reduce((sum, item) => sum + item.outstanding_amount, 0);
            const combinable = preparable(obligations);
            return (
              <section key={authority} className="p-4 sm:p-6">
                <div className="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between">
                  <div>
                    <h3 className="font-display text-lg font-bold text-neutral-950">{authority} · unpaid</h3>
                    <p className="mt-2 text-sm text-neutral-600">{balanceText(outstanding)} across all unpaid paydays.</p>
                    <AgencyDueDates obligations={obligations} estimateByObligation={estimateByObligation} hasMoreEstimates={activeFirstPage?.pagination.next_page != null} asOf={center.as_of}
                      firm={sentenceStart(firm)} settingsPath={center.remittance_estimates_enabled === false ? estimateSettingsPath : undefined} />
                  </div>
                  {!readOnly && combinable.length > 1 && <div className="lg:shrink-0 lg:text-right">
                    <Button type="button" variant={isNext ? 'primary' : 'outline'} wrap className="w-full sm:w-auto" onClick={() => onCombine(authority, combinable)}>
                      {paydayChoices(combinable).length > 1 ? 'Prepare a month or quarter' : `Prepare combined ${formatCurrency(unreserved)} payment`}
                    </Button>
                    <p className="mt-1 text-xs text-neutral-600">You check it first. Nothing is paid until you mark it paid.</p>
                  </div>}
                </div>

                <div className="@container mt-4 overflow-hidden rounded-xl border border-neutral-200">
                  {obligations.map((obligation) => {
                    return (
                      <div key={obligation.key} className="grid grid-cols-3 gap-x-4 gap-y-3 border-t border-neutral-100 bg-white p-4 first:border-t-0 @min-[72rem]:grid-cols-[minmax(12rem,1.2fr)_minmax(13rem,1.3fr)_repeat(3,minmax(7.5rem,.55fr))_minmax(14rem,.9fr)] @min-[72rem]:items-center">
                        <div className="col-span-full @min-[72rem]:col-span-1"><p className="font-semibold text-neutral-950">{formatDateRange(obligation.period_start, obligation.period_end)}</p><p className="mt-2 text-xs text-neutral-600">Payday {formatDate(obligation.pay_date)}</p><Badge className={`mt-2 ${STATUS_CLASS[obligation.status]}`}>{OBLIGATION_STATUS[obligation.status].label}</Badge>{obligation.status === 'overdue' && obligation.due_date && <span className="ml-2 text-sm font-medium text-danger-700">Was due {formatDate(obligation.due_date)}</span>}</div>
                        <div className="col-span-full @min-[72rem]:col-span-1"><p className="text-xs font-semibold text-neutral-600">What this includes</p><div className="mt-2 flex flex-wrap gap-2">{obligation.categories.map((category) => <span key={category.category} className="rounded-lg bg-neutral-100 px-2 py-1 text-xs text-neutral-700">{CATEGORY_LABELS[category.category] || category.category.replaceAll('_', ' ')} · <span className="whitespace-nowrap">{formatCurrency(category.amount)}</span></span>)}</div></div>
                        <Amount label="Calculated" value={obligation.calculated_amount} />
                        <Amount label="Paid" value={obligation.paid_amount} tone="success" />
                        <Amount label={obligation.outstanding_amount < 0 ? 'Overpaid by' : 'Still owed'} value={Math.abs(obligation.outstanding_amount)} tone={obligation.status === 'overdue' ? 'danger' : 'default'} />
                        <div className="col-span-full @min-[72rem]:col-span-1">
                          <LiabilityDueDateEditor key={center.company_id} companyId={center.company_id}
                            obligation={obligation} displayEstimate={estimateByObligation.get(`${obligation.pay_period_id}:${obligation.authority}`)}
                            readOnly={readOnly}
                            saving={savingKey === obligation.key} disabled={savingKey !== null}
                            onSave={(date, reason, estimateShown) => saveDueDate(obligation, date, reason, estimateShown)} />
                          {!readOnly && obligation.unreserved_amount > 0 && <Button type="button" size="sm" variant="outline" className="mt-2 h-auto min-h-8 w-full whitespace-normal" onClick={() => onPrepare([obligation])}><ReceiptText className="mr-2 h-4 w-4 shrink-0" />Prepare {formatCurrency(obligation.unreserved_amount)}</Button>}
                          {!readOnly && obligation.outstanding_amount > 0 && (recordAction?.(obligation)
                            // Where this client doesn't record payments here, a payment already made is saved and marked paid on Payments.
                            || (!recordingPending && obligation.unreserved_amount > 0 && <AlreadyPaidButton onClick={() => onPrepare([obligation], { paid: true })} />))}
                          {obligation.prepared_amount > obligation.paid_amount && obligation.unreserved_amount <= 0 && obligation.outstanding_amount > 0 && <p className="mt-2 text-xs leading-5 text-primary-700">Payment prepared. Mark it paid on Payments once the money has gone out.</p>}
                        </div>
                        <LinkedPayments obligation={obligation} />
                      </div>
                    );
                  })}
                </div>
              </section>
            );
          })}
        </div>
      )}


      <section aria-label="Paid history" className="border-t border-neutral-200 p-4 sm:p-6">
        <div className="flex flex-col gap-3 @min-[48rem]:flex-row @min-[48rem]:items-end @min-[48rem]:justify-between">
          <div>
            <h2 className="text-base font-semibold text-neutral-950">Paid history</h2>
            <p className="mt-1 text-sm text-neutral-600">Paydays whose tax is fully paid. The dates change only this list. Unpaid amounts always show above.</p>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <label className="flex items-center gap-2 text-sm text-neutral-700"><span>Paid from</span>
              <input type="date" aria-label="Paid history from" value={paidFrom} onChange={(event) => setPaidFrom(event.target.value)} className="h-11 rounded-xl border border-neutral-300 bg-white px-3 text-base shadow-sm sm:h-10 sm:text-sm" />
            </label>
            <label className="flex items-center gap-2 text-sm text-neutral-700"><span>through</span>
              <input type="date" aria-label="Paid history through" value={paidTo} onChange={(event) => setPaidTo(event.target.value)} className="h-11 rounded-xl border border-neutral-300 bg-white px-3 text-base shadow-sm sm:h-10 sm:text-sm" />
            </label>
          </div>
        </div>
        {paidElsewhere > 0 && (
          <p className="mt-3 flex flex-wrap items-center gap-x-2 gap-y-1 text-sm text-neutral-800" role="status">
            {paidElsewhere === 1 ? '1 paid tax is outside these dates.' : `${paidElsewhere} paid taxes are outside these dates.`}
            <Button type="button" size="sm" variant="outline" onClick={() => { setPaidFrom(''); setPaidTo(''); }}>Show all paid taxes</Button>
          </p>
        )}
        {paidHistory.length === 0 ? (
          <p className="mt-4 rounded-xl border border-dashed border-neutral-300 p-4 text-center text-sm text-neutral-600">{paidElsewhere > 0 ? 'Nothing paid in these dates.' : 'No taxes are marked paid yet.'}</p>
        ) : (
          <ul className="mt-4 divide-y divide-neutral-100 overflow-hidden rounded-xl border border-neutral-200">
            {paidHistory.map((obligation) => (
              <li key={obligation.key} className="grid gap-2 bg-white p-4 @min-[48rem]:grid-cols-[minmax(0,1.4fr)_minmax(0,1fr)_minmax(0,1.4fr)] @min-[48rem]:items-start">
                <div>
                  <p className="font-semibold text-neutral-950">{obligation.authority}</p>
                  <p className="text-sm text-neutral-600">{formatDateRange(obligation.period_start, obligation.period_end)} · Payday {formatDate(obligation.pay_date)}</p>
                </div>
                <p className="text-sm"><Badge className={STATUS_CLASS.paid}>{OBLIGATION_STATUS.paid.label}</Badge> <span className="font-semibold text-success-700">{formatCurrency(obligation.paid_amount)}</span></p>
                <LinkedPayments obligation={obligation} compact />
              </li>
            ))}
          </ul>
        )}
      </section>

        </>}
      </RemittanceRecordingPanel>
      <div className="flex gap-2 border-t border-neutral-200 bg-neutral-50 p-4 text-xs leading-5 text-neutral-600 sm:px-6"><CalendarClock className="mt-2 h-4 w-4 shrink-0" /><p>If you void a payment, its tax shows as owed again. The voided payment stays in the history.</p></div>
    </Card>
  );
}

function Summary({ label, detail, value, valueLabel, tone = 'default' }: { label: string; detail: string; value: number; valueLabel?: string; tone?: 'default' | 'success' | 'warning' | 'danger' }) {
  const valueClass = { default: 'text-neutral-950', success: 'text-success-700', warning: 'text-warning-800', danger: 'text-danger-700' }[tone];
  return <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4"><p className="text-xs font-semibold text-neutral-700">{label}</p>{valueLabel && <p className="mt-2 text-xs text-neutral-600">{valueLabel}</p>}<p className={`mt-1 whitespace-nowrap font-display text-lg font-bold tabular-nums ${valueClass}`}>{formatCurrency(value)}</p><p className="mt-1 text-xs text-neutral-600">{detail}</p></div>;
}

const paydayMonth = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', month: 'long', year: 'numeric' });

function AgencyDueDates({ obligations, estimateByObligation, hasMoreEstimates, asOf, firm, settingsPath }: {
  obligations: PayrollLiabilityCenterObligation[];
  estimateByObligation: Map<string, RemittanceEstimateRow>;
  hasMoreEstimates: boolean;
  asOf: string;
  firm: string;
  settingsPath?: string;
}): ReactElement | null {
  if (obligations.every(row => row.outstanding_amount <= 0)) return null;

  const typedDates: string[] = [];
  const estimatedDates: string[] = [];
  const draftDates: string[] = [];
  let hasDraft = false;
  let missingEstimates = false;
  let undated = 0;
  for (const row of obligations) {
    if (row.outstanding_amount <= 0) continue;
    const estimate = estimateByObligation.get(`${row.pay_period_id}:${row.authority}`);
    const deposit = estimate?.tax_deposit_date;
    // The date staff set replaces the estimate for that same payment.
    if (row.due_date) {
      typedDates.push(row.due_date);
      continue;
    }
    undated += 1;
    if (hasMoreEstimates && !estimate) missingEstimates = true;
    if (deposit?.draft) {
      hasDraft = true;
      if (deposit.status === 'deposit_due') draftDates.push(deposit.due_on);
    } else {
      const estimated = deposit?.status === 'deposit_due' ? deposit.due_on : estimate?.estimated_latest_on;
      if (estimated) estimatedDates.push(estimated);
    }
  }

  typedDates.sort();
  estimatedDates.sort();
  const nextTyped = typedDates.find(date => date >= asOf);
  const nextEstimated = estimatedDates.find(date => date >= asOf);
  const late = typedDates.filter(date => date < asOf);
  const pastEstimates = estimatedDates.filter(date => date < asOf);
  const useEstimate = nextEstimated && (!nextTyped || nextEstimated < nextTyped);
  const nextDate = useEstimate ? nextEstimated : nextTyped;
  const draft = draftDates.sort()[0];
  return <>
    {nextDate && <p className="mt-1 text-sm font-medium text-neutral-950">
      {useEstimate ? 'Next estimated due date' : 'Next due date'} {formatDate(nextDate)}
    </p>}
    {late.length > 0 && <p className="mt-1 text-sm font-semibold text-danger-700">
      {late.length === 1 ? `1 payday is late. It was due ${formatDate(late[0])}.` : `${late.length} paydays are late. The earliest was due ${formatDate(late[0])}.`}
    </p>}
    {pastEstimates.length > 0 && <p className="mt-1 text-sm text-neutral-700">
      {pastEstimates.length > 1 ? 'Earliest estimated due date' : 'The estimated due date of'} {formatDate(pastEstimates[0])} has passed.
    </p>}
    {undated > 0 && <p className="mt-1 text-sm text-neutral-700">
      {typedDates.length === 0 ? 'No due date entered.' : `No due date entered for ${undated} payday${undated === 1 ? '' : 's'}.`} {firm} staff set it on each payday below.
      {settingsPath && <> <Link to={settingsPath} className="font-semibold text-primary-700 underline">Turn on estimated due dates</Link>.</>}
    </p>}
    {hasDraft && <p className="mt-1 text-sm text-warning-900">
      {draft ? `Draft due date ${formatDate(draft)}. ` : ''}Guam DRT hasn’t confirmed the draft rule yet.
    </p>}
    {missingEstimates && <p className="mt-1 text-sm text-neutral-600">Some paydays’ estimates aren’t shown here. Open Due-date estimates and check its other pages.</p>}
  </>;
}

/** What one combined payment covers, before anything is prepared. */
function CombinedPaymentDialog({ obligations, choices, choice, onChoose, checking, changed, onClose, onContinue }: {
  obligations: PayrollLiabilityCenterObligation[];
  /** The months, quarters and everything a payment can cover. One means no choice to make. */
  choices: ReturnType<typeof paydayChoices>;
  choice: string;
  onChoose: (choice: string) => void;
  /** The figures are loading again: nothing continues until they are in. */
  checking: boolean;
  /** The paydays or amounts are not the ones the window opened with. */
  changed: boolean;
  onClose: () => void;
  onContinue: () => void;
}) {
  const total = obligations.reduce((sum, item) => sum + item.unreserved_amount, 0);
  return (
    <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>One payment for {obligations.length} payday{obligations.length === 1 ? '' : 's'}</DialogTitle>
          <DialogDescription>To {obligations[0].authority}. Nothing is saved yet; the next step opens the payment to check.</DialogDescription>
        </DialogHeader>
        {changed && <p role="alert" className="mt-4 rounded-xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-900">
          The taxes owed changed while this was open. These are the new paydays and amounts. Check them before you continue.
        </p>}
        {choices.length > 1 && <div className="mt-4">
          <Select label="Pay for" value={choice} onChange={(event) => onChoose(event.target.value)}>
            {choices.map((item) => <option key={item.value} value={item.value}>{item.label} · {formatCurrency(item.amount)}</option>)}
          </Select>
          {choice === ALL_PAYDAYS && spansQuarters(obligations) && <p className="mt-2 text-sm text-warning-900">
            These paydays are in more than one quarter. Tax offices credit a payment to one quarter, so pay each quarter separately unless they told you otherwise.
          </p>}
        </div>}
        <ul aria-label="Paydays covered" className="mt-4 divide-y divide-neutral-200 rounded-xl border border-neutral-200 text-sm">
          {obligations.map((item) => (
            <li key={item.key} className="flex items-baseline justify-between gap-4 px-4 py-3">
              <span>
                <span className="font-medium text-neutral-950">Payday {formatDate(item.pay_date)}</span>
                <span className="block text-neutral-600">{formatDateRange(item.period_start, item.period_end)}</span>
                {item.status === 'overdue' && item.due_date && <span className="block font-medium text-danger-700">Late. Was due {formatDate(item.due_date)}</span>}
              </span>
              <span className="whitespace-nowrap font-semibold tabular-nums text-neutral-950">{formatCurrency(item.unreserved_amount)}</span>
            </li>
          ))}
        </ul>
        <p className="mt-3 flex justify-between gap-4 px-4 text-base font-semibold text-neutral-950"><span>Total</span><span className="whitespace-nowrap tabular-nums">{formatCurrency(total)}</span></p>
        <DialogFooter className="mt-4">
          <Button type="button" variant="outline" onClick={onClose}>Not now</Button>
          <Button type="button" onClick={onContinue} loading={checking} loadingLabel="Checking the amounts…">{changed ? 'Continue with the new amounts' : 'Continue to the payment'}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function balanceText(amount: number): string {
  return amount < 0 ? `Overpaid by ${formatCurrency(-amount)}` : `Still owed ${formatCurrency(amount)}`;
}

/** Everything not fully paid, by agency. */
function unpaidByAgency(center: PayrollLiabilityCenterData) {
  return groupByAuthority(center.obligations.filter((obligation) => obligation.status !== 'paid'));
}

/** Each agency's unpaid payrolls, newest payday first. */
function groupByAuthority(obligations: PayrollLiabilityCenterObligation[]) {
  const grouped = new Map<string, PayrollLiabilityCenterObligation[]>();
  obligations.forEach((obligation) => grouped.set(obligation.authority, [...(grouped.get(obligation.authority) || []), obligation]));
  return Array.from(grouped.entries()).map(([authority, items]) => ({
    authority,
    obligations: [...items].sort((a, b) => b.pay_date.localeCompare(a.pay_date) || b.period_end.localeCompare(a.period_end)),
  }));
}

/** The payments prepared or paid against an obligation, each opening on Payments. */
function LinkedPayments({ obligation, compact = false }: { obligation: PayrollLiabilityCenterObligation; compact?: boolean }) {
  const payments = obligation.payments ?? [];
  if (payments.length === 0) return compact ? <p className="text-sm text-neutral-600">No payment recorded in the app</p> : null;
  return (
    <div className={compact ? '' : 'col-span-full'}>
      {!compact && <p className="text-xs font-semibold text-neutral-600">Payments</p>}
      <ul className={compact ? 'space-y-1 text-sm' : 'mt-1 flex flex-wrap gap-2 text-sm'}>
        {payments.map((payment) => (
          <li key={payment.id}>
            <Link to={paymentLinkPath(payment.id)} className="inline-flex min-h-9 items-center gap-1 rounded-lg px-1 font-medium text-primary-800 underline underline-offset-2">
              {payment.check_number ? `Check #${payment.check_number}` : payment.payment_method === 'check' ? 'Check, no number' : payment.payment_method.toUpperCase()}
              <span className="font-normal text-neutral-600 no-underline">· {formatCurrency(payment.amount)} · {PAYMENT_STATUS[payment.status]?.label ?? payment.status}</span>
            </Link>
          </li>
        ))}
      </ul>
    </div>
  );
}

function Amount({ label, value, tone = 'default' }: { label: string; value: number; tone?: 'default' | 'success' | 'danger' }) {
  const valueClass = { default: 'text-neutral-950', success: 'text-success-700', danger: 'text-danger-700' }[tone];
  // On a phone each amount has a line of its own, so a six-figure one never breaks.
  return <div className="col-span-full flex items-baseline justify-between gap-4 @min-[36rem]:col-span-1 @min-[36rem]:block @min-[72rem]:text-right"><p className="text-xs font-semibold text-neutral-600">{label}</p><p className={`whitespace-nowrap font-display text-lg font-bold tabular-nums @min-[36rem]:mt-2 ${valueClass}`}>{formatCurrency(value)}</p></div>;
}

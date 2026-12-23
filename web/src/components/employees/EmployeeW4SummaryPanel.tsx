import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import {
  AlertTriangle,
  CalendarDays,
  CheckCircle2,
  Download,
  FileText,
  Info,
  Printer,
  RefreshCw,
  ShieldCheck,
} from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { filingStatusLabels, formatCurrency, formatDate, formatGuamDateTime } from '@/lib/utils';
import { adminClientDocumentsApi, clientDocumentsApi } from '@/services/api';
import {
  w4SummaryApi,
  type EmployeeW4Summary,
  type W4LinkedDocument,
  type W4PayDateStatus,
  type W4PayrollUsage,
  type W4SummaryAudience,
  type W4SummaryElection,
} from '@/services/w4-summary';
import { SignedW4UploadsSection } from '@/components/employees/SignedW4UploadsSection';
import './w4-summary-print.css';

interface EmployeeW4SummaryPanelProps {
  companyId: number;
  employeeId: number;
  audience: W4SummaryAudience;
  documentsHref: string;
}

const payDateStatusMeta: Record<W4PayDateStatus, { label: string; variant: 'success' | 'warning' | 'default' }> = {
  active: { label: 'In effect', variant: 'success' },
  used_by_payroll: { label: 'Used by payroll', variant: 'success' },
  calculated_not_committed: { label: 'Calculated, not committed', variant: 'warning' },
  entered_after_payroll: { label: 'Entered after payroll', variant: 'warning' },
  upcoming: { label: 'Upcoming', variant: 'warning' },
  signed_after_pay_date: { label: 'Signed after pay date', variant: 'warning' },
  superseded: { label: 'Superseded', variant: 'default' },
};

function isUncommittedPayrollUsage(payrollUsage: W4PayrollUsage | null): boolean {
  return Boolean(payrollUsage?.has_payroll_item && payrollUsage.pay_period_status && payrollUsage.pay_period_status !== 'committed');
}

function getPayDateStatusMeta(status: W4PayDateStatus, payrollUsage: W4PayrollUsage | null) {
  if (status === 'used_by_payroll' && isUncommittedPayrollUsage(payrollUsage)) {
    return payDateStatusMeta.calculated_not_committed;
  }
  return payDateStatusMeta[status];
}

function noEffectiveElectionHeading(payrollUsage: W4PayrollUsage | null): string {
  if (payrollUsage?.has_payroll_item && payrollUsage.election_id_recorded !== false) {
    if (payrollUsage.summary_label) {
      return payrollUsage.summary_label;
    }
    const uncommitted = isUncommittedPayrollUsage(payrollUsage);
    if (payrollUsage.used_election_id != null) {
      return uncommitted
        ? `Calculated, not committed — election #${payrollUsage.used_election_id} (no longer on record)`
        : `Payroll used election #${payrollUsage.used_election_id} (no longer on record)`;
    }
    return uncommitted
      ? 'Calculated, not committed — default withholding for this pay date'
      : 'Payroll used default withholding for this pay date';
  }
  return 'No recorded election in effect for this pay date';
}

function effectiveSectionLabel(summary: EmployeeW4Summary): string {
  const payrollUsage = summary.payroll_usage;
  const dateText = formatDate(summary.as_of_pay_date);
  if (payrollUsage?.has_payroll_item && payrollUsage.election_id_recorded !== false) {
    const label = payrollUsage.summary_label || noEffectiveElectionHeading(payrollUsage);
    return `${label} (${dateText})`;
  }
  return `Election in effect for ${dateText}`;
}

const EXEMPT_RELIANCE_NOTE =
  'Exempt detection relies on exempt status being recorded on the W-4 record or $0 federal withholding on 2026 W-2 paychecks; always verify against the employee’s signed Form W-4 (paper or signed online).';

function filingStatusLabel(status: string): string {
  return filingStatusLabels[status as keyof typeof filingStatusLabels] || status.replaceAll('_', ' ');
}

function formatApprovalDetail(election: W4SummaryElection, includeTimestamp = false): string {
  const actor = election.approved_by_name;
  const timestamp = includeTimestamp && election.approved_at ? formatGuamDateTime(election.approved_at) : null;

  if (!actor || election.approval_status_label.includes(actor)) {
    return timestamp ? `${election.approval_status_label} · ${timestamp}` : election.approval_status_label;
  }

  return timestamp
    ? `${election.approval_status_label} (${actor} · ${timestamp})`
    : `${election.approval_status_label} (${actor})`;
}

function exemptStatusLabel(election: W4SummaryElection): string {
  if (!election.exempt_claim.claimed) return 'No exempt claim recorded';
  switch (election.exempt_claim.renewal_status) {
    case 'overdue':
      return `Exempt (${election.exempt_claim.exempt_year}) · Renewal overdue (due ${formatDate(election.exempt_claim.renewal_due_on || '')})`;
    case 'renewal_required':
      return `Exempt (${election.exempt_claim.exempt_year}) · Paper renewal due ${formatDate(election.exempt_claim.renewal_due_on || '')}`;
    case 'lapsed':
      return `Exempt (${election.exempt_claim.exempt_year}) · Lapsed to Single after deadline`;
    case 'renewed':
      return `Exempt (${election.exempt_claim.exempt_year}) · Followed by newer W-4`;
    case 'superseded':
      return `Exempt (${election.exempt_claim.exempt_year}) · Replaced by later non-exempt W-4`;
    default:
      return 'Exempt claimed';
  }
}

export function EmployeeW4SummaryPanel({
  companyId,
  employeeId,
  audience,
  documentsHref,
}: EmployeeW4SummaryPanelProps): ReactElement {
  const [summary, setSummary] = useState<EmployeeW4Summary | null>(null);
  const [payDate, setPayDate] = useState('');
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [downloadError, setDownloadError] = useState<string | null>(null);
  const [downloadingId, setDownloadingId] = useState<number | null>(null);
  const [printElection, setPrintElection] = useState<W4SummaryElection | null>(null);
  const [printOpen, setPrintOpen] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setError(null);
    void w4SummaryApi
      .get({
        employeeId,
        audience,
        companyId,
        payDate: payDate || undefined,
        signal: controller.signal,
      })
      .then(({ data }) => {
        if (!controller.signal.aborted) {
          setSummary(data);
          setLoading(false);
        }
      })
      .catch((caught: unknown) => {
        if (!controller.signal.aborted) {
          setError(caught instanceof Error ? caught.message : 'W-4 summary could not be loaded.');
          setLoading(false);
        }
      });
    return () => controller.abort();
  }, [audience, companyId, employeeId, payDate, attempt]);

  const handleDownload = useCallback(
    async (doc: W4LinkedDocument) => {
      const docsApi = audience === 'client' ? clientDocumentsApi : adminClientDocumentsApi;
      setDownloadingId(doc.id);
      setDownloadError(null);
      try {
        const result = await docsApi.download(doc.id);
        const url = URL.createObjectURL(result.blob);
        const anchor = window.document.createElement('a');
        anchor.href = url;
        anchor.download = result.filename || doc.file_name;
        window.document.body.appendChild(anchor);
        anchor.click();
        anchor.remove();
        URL.revokeObjectURL(url);
      } catch (caught) {
        setDownloadError(caught instanceof Error ? caught.message : 'Could not download this W-4 file.');
      } finally {
        setDownloadingId(null);
      }
    },
    [audience],
  );

  const openPrintSheet = (election: W4SummaryElection | null) => {
    setPrintElection(election);
    setPrintOpen(true);
  };

  const isClientAudience = audience === 'client' || summary?.audience === 'client';
  const activePayDate = payDate || summary?.as_of_pay_date || '';
  const defaultPayDate = summary?.default_pay_date || summary?.guam_today || '';
  const defaultPayDateLabel = summary?.default_pay_date_label || 'Today';
  const effective = summary?.effective_election ?? null;
  // An online-signed W-4 shows how it came in; a paper one shows its source reference, to staff only.
  const onlineChannel = effective?.signing_channel && effective.signing_channel !== PAPER_CHANNEL ? effective.signing_channel : null;
  const showChannelTile = onlineChannel !== null;
  const upcoming = summary?.upcoming_election ?? null;
  const payrollUsage = summary?.payroll_usage ?? null;

  return (
    <section id="w4-summary" tabIndex={-1} aria-labelledby="w4-summary-heading" className="scroll-mt-24">
      <Card>
        <CardHeader className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-2">
              <CardTitle id="w4-summary-heading" className="flex items-center gap-2">
                <ShieldCheck className="h-5 w-5 shrink-0 text-emerald-700" aria-hidden="true" />
                {showChannelTile ? 'W-4 summary' : 'Paper W-4 summary'}
              </CardTitle>
              <Badge variant="outline">Read-only</Badge>
            </div>
            <p className="mt-2 text-sm leading-6 text-neutral-600">
              Evidence summary of effective-dated Form W-4 elections on file. Payroll selects the election effective on each pay date; this summary does not alter withholding calculation.
            </p>
          </div>
          {summary?.applicable && (
            <div className="flex shrink-0 flex-wrap gap-2">
              <Button
                type="button"
                variant="outline"
                className="min-h-11 sm:min-h-10"
                onClick={() => openPrintSheet(effective)}
              >
                <Printer className="mr-2 h-4 w-4" aria-hidden="true" />
                Print W-4 summary
              </Button>
            </div>
          )}
        </CardHeader>

        <CardContent className="space-y-5">
          {error && (
            <div className="space-y-3">
              <Alert tone="error" role="alert">{error}</Alert>
              <Button type="button" variant="outline" size="sm" onClick={() => setAttempt((value) => value + 1)}>
                <RefreshCw className="mr-2 h-4 w-4" aria-hidden="true" />
                Retry W-4 summary
              </Button>
            </div>
          )}

          {loading && !summary && (
            <p role="status" className="rounded-xl border border-dashed border-neutral-200 bg-neutral-50 px-4 py-6 text-sm text-neutral-600">
              Loading W-4 summary…
            </p>
          )}

          {summary && !summary.applicable && (
            <p className="rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-4 text-sm text-neutral-700">
              Form W-4 summary applies to W-2 employees only. 1099 contractors use Form W-9.
            </p>
          )}

          {summary?.applicable && (
            <>
              <div className="flex flex-col gap-3 rounded-2xl border border-neutral-200 bg-neutral-50/80 p-4 sm:flex-row sm:items-end sm:justify-between">
                <div className="min-w-0 flex-1 sm:max-w-xs">
                  <Input
                    id={`w4-pay-date-${employeeId}`}
                    type="date"
                    label="Effective on pay date"
                    value={activePayDate}
                    onChange={(event) => setPayDate(event.target.value)}
                    helperText={
                      !payDate || payDate === defaultPayDate
                        ? `Default: ${defaultPayDateLabel} (${formatDate(defaultPayDate)}).`
                        : 'Check which recorded W-4 election payroll uses for a specific pay date.'
                    }
                  />
                </div>
                <div className="flex flex-wrap items-center gap-2">
                  {payDate && payDate !== defaultPayDate && (
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      className="min-h-11 sm:min-h-9"
                      onClick={() => setPayDate('')}
                    >
                      Reset to {defaultPayDateLabel} ({formatDate(defaultPayDate)})
                    </Button>
                  )}
                  <span className="inline-flex items-center gap-1.5 rounded-full border border-neutral-200 bg-white px-3 py-1.5 text-xs font-medium text-neutral-700">
                    <CalendarDays className="h-3.5 w-3.5 text-neutral-500" aria-hidden="true" />
                    SSN on file: <span className="font-mono">{summary.employee.ssn_masked || 'Not recorded'}</span>
                  </span>
                </div>
              </div>

              {payrollUsage?.differs_from_current_history && payrollUsage.warning && (
                <Alert tone="warning" role="status">
                  <div className="space-y-1">
                    <p className="font-semibold">
                      {payrollUsage.summary_label ||
                        (isUncommittedPayrollUsage(payrollUsage)
                          ? `Calculated, not committed for ${formatDate(summary.as_of_pay_date)}`
                          : `Payroll used a different election for ${formatDate(summary.as_of_pay_date)}`)}
                    </p>
                    <p className="text-sm">{payrollUsage.warning}</p>
                  </div>
                </Alert>
              )}

              {payrollUsage?.note && (
                <Alert tone="info" role="status">
                  <p className="text-sm">{payrollUsage.note}</p>
                </Alert>
              )}

              {payrollUsage?.other_runs_differ && payrollUsage.other_runs_note && (
                <Alert tone="warning" role="status">
                  <p className="text-sm">{payrollUsage.other_runs_note}</p>
                </Alert>
              )}

              {summary.exempt_renewal.flagged && (
                <Alert
                  tone={summary.exempt_renewal.status === 'overdue' ? 'error' : 'warning'}
                  role="status"
                >
                  <div className="space-y-1">
                    <p className="font-semibold">
                      {summary.exempt_renewal.status === 'possible_exempt'
                        ? 'Possible exempt status — confirm on paper Form W-4'
                        : `${summary.exempt_renewal.renewal_year} exempt-status renewal ${summary.exempt_renewal.status === 'overdue' ? 'overdue' : 'required'} · Due ${summary.exempt_renewal.renewal_due_on ? formatDate(summary.exempt_renewal.renewal_due_on) : 'Feb 16, 2027'}`}
                    </p>
                    <p className="text-sm">{summary.exempt_renewal.notice}</p>
                  </div>
                </Alert>
              )}

              {upcoming && (
                <div className="rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-950">
                  <span className="font-semibold">Upcoming election after {formatDate(summary.as_of_pay_date)}:</span>{' '}
                  {filingStatusLabel(upcoming.filing_status)}, effective {formatDate(upcoming.effective_on)} (Form {upcoming.w4_form_version}).
                </div>
              )}

              <div className="rounded-2xl border border-primary-100 bg-primary-50/40 p-4 sm:p-5">
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div className="min-w-0">
                    <p className="text-xs font-bold uppercase tracking-[0.14em] text-primary-700">
                      {effectiveSectionLabel(summary)}
                    </p>
                    {effective ? (
                      <>
                        <h3 className="mt-1 font-display text-xl font-extrabold text-neutral-950">
                          {filingStatusLabel(effective.filing_status)}
                        </h3>
                        <p className="mt-1 text-sm text-neutral-700">
                          Form W-4 ({effective.w4_form_version}) · Effective {effectiveWithFirstPayroll(effective)}
                          {effective.w4_signed_on
                            ? ` · Signed ${formatDate(effective.w4_signed_on)}${effective.signed_by_label ? ` (${effective.signed_by_label})` : ''}`
                            : effective.source === 'system_exempt_lapse'
                              ? ' · Automatic lapse'
                              : ' · Signed date not recorded'}
                          {effective.received_on ? ` · Received ${formatDate(effective.received_on)}` : ''}
                        </p>
                      </>
                    ) : (
                      <h3 className="mt-1 font-display text-lg font-bold text-amber-950">
                        {noEffectiveElectionHeading(payrollUsage)}
                      </h3>
                    )}
                  </div>
                  {effective && (
                    <div className="flex flex-wrap gap-1.5">
                      {effective.status_for_pay_date === 'calculated_not_committed' ||
                      (effective.used_by_payroll && isUncommittedPayrollUsage(payrollUsage)) ? (
                        <Badge variant="warning">Calculated, not committed</Badge>
                      ) : effective.used_by_payroll ? (
                        <Badge variant="success">Used by payroll</Badge>
                      ) : null}
                      {effective.withholding_exempt && (
                        <Badge variant="warning">Exempt ({effective.exempt_tax_year ?? effective.w4_form_version})</Badge>
                      )}
                      {effective.nonresident_alien && (
                        <Badge variant="warning">Nonresident alien</Badge>
                      )}
                      <Badge variant={effective.source === 'default_withholding' ? 'warning' : 'success'}>
                        {effective.source_label}
                      </Badge>
                    </div>
                  )}
                </div>

                {effective && (
                  <>
                    <dl className="mt-4 grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
                      <SummaryDatum label="Step 2 · Multiple jobs" value={effective.w4_step2_multiple_jobs ? 'Checked (Yes)' : 'Not checked'} />
                      <SummaryDatum label="Step 3 · Dependent credit" value={formatCurrency(effective.w4_dependent_credit)} tabular />
                      <SummaryDatum label="Step 4(a) · Other income" value={formatCurrency(effective.w4_step4a_other_income)} tabular />
                      <SummaryDatum label="Step 4(b) · Deductions" value={formatCurrency(effective.w4_step4b_deductions)} tabular />
                      <SummaryDatum label="Step 4(c) · Extra withholding" value={`${formatCurrency(effective.additional_withholding)} / pay period`} tabular />
                      {effective.w4_form_version < 2020 ? (
                        <SummaryDatum label="Pre-2020 allowances" value={String(effective.allowances)} tabular />
                      ) : (
                        <SummaryDatum label="Exempt status" value={exemptStatusLabel(effective)} />
                      )}
                    </dl>

                    <dl className={`mt-4 grid gap-3 border-t border-primary-100 pt-4 sm:grid-cols-2 ${showChannelTile || !isClientAudience ? 'lg:grid-cols-3' : ''}`}>
                      <SummaryDatum
                        label="Entered by"
                        value={effective.entered_by_name ? `${effective.entered_by_name} · ${formatGuamDateTime(effective.created_at)}` : formatGuamDateTime(effective.created_at)}
                      />
                      <SummaryDatum
                        label="Approval / verification"
                        value={formatApprovalDetail(effective, true)}
                      />
                      {onlineChannel ? (
                        <SummaryDatum label="How it came in" value={onlineChannel} />
                      ) : !isClientAudience && (
                        <SummaryDatum
                          label="Paper source reference"
                          value={effective.w4_source_reference || 'Not recorded'}
                        />
                      )}
                    </dl>
                  </>
                )}

                <p className="mt-3 text-xs leading-5 text-neutral-600">{EXEMPT_RELIANCE_NOTE}</p>
              </div>

              {summary.completeness_hints.length > 0 && (
                <div className="space-y-2" aria-label="W-4 completeness hints">
                  <h4 className="text-xs font-bold uppercase tracking-[0.12em] text-neutral-500">Completeness hints</h4>
                  <ul className="space-y-2">
                    {summary.completeness_hints.map((hint) => (
                      <li
                        key={hint.code}
                        className={
                          hint.severity === 'warning'
                            ? 'flex items-start gap-2.5 rounded-xl border border-amber-200 bg-amber-50/70 px-3.5 py-2.5 text-sm text-amber-950'
                            : 'flex items-start gap-2.5 rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2.5 text-sm text-neutral-700'
                        }
                      >
                        {hint.severity === 'warning' ? (
                          <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
                        ) : (
                          <Info className="mt-0.5 h-4 w-4 shrink-0 text-neutral-500" aria-hidden="true" />
                        )}
                        <span className="[overflow-wrap:anywhere]">{hint.message}</span>
                      </li>
                    ))}
                  </ul>
                </div>
              )}

              {summary.signed_form_uploads_enabled === true && (
                <SignedW4UploadsSection
                  companyId={companyId}
                  employeeId={employeeId}
                  audience={audience}
                  guamToday={summary.guam_today}
                  elections={summary.elections}
                />
              )}

              <div className="rounded-2xl border border-neutral-200 bg-white p-4">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="min-w-0">
                    <h4 className="flex items-center gap-2 text-sm font-semibold text-neutral-950">
                      <FileText className="h-4 w-4 text-primary-700" aria-hidden="true" />
                      Documents-tab W-4 files
                    </h4>
                    <p className="mt-1 text-xs text-neutral-600">
                      W-4 files linked from this employee’s Documents tab. Paper forms remain retained by the employer.
                    </p>
                  </div>
                  <Link
                    to={documentsHref}
                    className="inline-flex min-h-11 items-center rounded-full border border-neutral-300 px-3.5 text-xs font-semibold text-primary-700 hover:border-primary-300 hover:text-primary-900 sm:min-h-9"
                  >
                    Open Documents tab
                  </Link>
                </div>

                {downloadError && <Alert tone="error" role="alert" className="mt-3">{downloadError}</Alert>}

                {summary.linked_documents.length > 0 ? (
                  <ul className="mt-3 divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                    {summary.linked_documents.map((doc) => (
                      <li key={doc.id} className="flex flex-col gap-2 px-3.5 py-3 sm:flex-row sm:items-center sm:justify-between">
                        <div className="min-w-0">
                          <div className="flex flex-wrap items-center gap-2">
                            <p className="break-words text-sm font-medium text-neutral-900">{doc.title}</p>
                            {doc.linked_to_requirement && <Badge variant="success">Pay setup linked</Badge>}
                            {!isClientAudience && !doc.visible_to_client && <Badge variant="outline">Staff only</Badge>}
                          </div>
                          <p className="mt-0.5 break-words text-xs text-neutral-500">
                            {doc.file_name} · Uploaded {formatGuamDateTime(doc.created_at)}
                            {doc.uploaded_by_name ? ` by ${doc.uploaded_by_name}` : ''}
                          </p>
                        </div>
                        <Button
                          type="button"
                          variant="outline"
                          size="sm"
                          className="min-h-11 shrink-0 sm:min-h-9"
                          disabled={downloadingId !== null}
                          onClick={() => void handleDownload(doc)}
                        >
                          <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />
                          {downloadingId === doc.id ? 'Downloading…' : 'Download'}
                        </Button>
                      </li>
                    ))}
                  </ul>
                ) : (
                  <p className="mt-3 text-sm text-neutral-600">
                    No W-4 file is matched in the Documents tab for this employee. Check the Documents tab for files with other titles.
                  </p>
                )}
              </div>

              <div className="space-y-3">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <h4 className="text-sm font-semibold text-neutral-950">
                    Election history ({summary.elections.length})
                  </h4>
                  <p className="text-xs text-neutral-500">Append-only effective-dated record</p>
                </div>

                {summary.elections.length === 0 ? (
                  <p className="rounded-xl border border-amber-200 bg-amber-50 px-4 py-4 text-sm text-amber-950">
                    No W-4 elections are recorded for this employee yet.
                  </p>
                ) : (
                  <>
                    <div className="space-y-3 sm:hidden">
                      {summary.elections.map((election) => {
                        const badge = getPayDateStatusMeta(election.status_for_pay_date, payrollUsage);
                        return (
                          <article key={election.id} className="space-y-2 rounded-2xl border border-neutral-200 bg-white p-4">
                            <div className="flex flex-wrap items-start justify-between gap-2">
                              <div className="min-w-0">
                                <p className="font-semibold text-neutral-950">Effective {formatDate(election.effective_on)}</p>
                                <p className="text-sm text-neutral-700">
                                  {filingStatusLabel(election.filing_status)} · Form {election.w4_form_version}
                                </p>
                              </div>
                              <Badge variant={badge.variant}>{badge.label}</Badge>
                            </div>
                            <p className="text-xs text-neutral-600">
                              Signed: {election.w4_signed_on ? `${formatDate(election.w4_signed_on)}${election.signed_by_label ? ` (${election.signed_by_label})` : ''}` : 'Not recorded'} · {election.source_label}
                            </p>
                            <p className="text-xs text-neutral-600">
                              Step 3: {formatCurrency(election.w4_dependent_credit)} · Extra: {formatCurrency(election.additional_withholding)}
                              {election.w4_step2_multiple_jobs ? ' · Multiple jobs' : ''}
                            </p>
                            <p className="text-xs text-neutral-600 [overflow-wrap:anywhere]">
                              Entered: {election.entered_by_name || 'Not recorded'} · {formatApprovalDetail(election)}
                            </p>
                            {election.exempt_claim.claimed && (
                              <p className="text-xs font-semibold text-amber-900">{exemptStatusLabel(election)}</p>
                            )}
                            <Button
                              type="button"
                              variant="outline"
                              size="sm"
                              className="min-h-11 w-full"
                              onClick={() => openPrintSheet(election)}
                            >
                              <Printer className="mr-1.5 h-4 w-4" aria-hidden="true" />
                              Print record
                            </Button>
                          </article>
                        );
                      })}
                    </div>

                    <div className="hidden overflow-x-auto rounded-2xl border border-neutral-200 sm:block">
                      <Table>
                        <TableHeader>
                          <TableRow>
                            <TableHead>Effective date</TableHead>
                            <TableHead>Status</TableHead>
                            <TableHead>Form & filing</TableHead>
                            <TableHead>Adjustments</TableHead>
                            <TableHead>Entered / approved</TableHead>
                            <TableHead className="text-right">Record</TableHead>
                          </TableRow>
                        </TableHeader>
                        <TableBody striped>
                          {summary.elections.map((election) => {
                            const badge = getPayDateStatusMeta(election.status_for_pay_date, payrollUsage);
                            return (
                              <TableRow key={election.id}>
                                <TableCell className="whitespace-nowrap font-semibold text-neutral-950">
                                  {formatDate(election.effective_on)}
                                  <span className="mt-0.5 block text-xs font-normal text-neutral-500">
                                    Signed {election.w4_signed_on ? formatDate(election.w4_signed_on) : '—'}
                                  </span>
                                </TableCell>
                                <TableCell>
                                  <Badge variant={badge.variant}>{badge.label}</Badge>
                                  {election.exempt_claim.claimed && (
                                    <span className="mt-1 block text-xs font-semibold text-amber-900">
                                      Exempt ({election.exempt_claim.exempt_year})
                                    </span>
                                  )}
                                </TableCell>
                                <TableCell>
                                  <p className="font-medium text-neutral-950">{filingStatusLabel(election.filing_status)}</p>
                                  <p className="text-xs text-neutral-500">Form {election.w4_form_version} · {election.source_label}</p>
                                </TableCell>
                                <TableCell className="tabular-nums text-xs text-neutral-700">
                                  <p>Step 3: {formatCurrency(election.w4_dependent_credit)}</p>
                                  <p>Extra 4(c): {formatCurrency(election.additional_withholding)}</p>
                                  {election.w4_step2_multiple_jobs && <p>Step 2: Multiple jobs</p>}
                                  {election.w4_form_version < 2020 && <p>Allowances: {election.allowances}</p>}
                                </TableCell>
                                <TableCell className="text-xs text-neutral-700">
                                  <p className="font-medium text-neutral-900">{election.entered_by_name || 'Not recorded'}</p>
                                  <p className="text-neutral-500">{formatApprovalDetail(election)}</p>
                                </TableCell>
                                <TableCell className="text-right">
                                  <Button
                                    type="button"
                                    variant="outline"
                                    size="sm"
                                    aria-label={`Print W-4 record effective ${formatDate(election.effective_on)}`}
                                    onClick={() => openPrintSheet(election)}
                                  >
                                    <Printer className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />
                                    Print
                                  </Button>
                                </TableCell>
                              </TableRow>
                            );
                          })}
                        </TableBody>
                      </Table>
                    </div>
                  </>
                )}
              </div>
            </>
          )}
        </CardContent>
      </Card>

      {summary && (
        <PrintableW4Dialog
          open={printOpen}
          summary={summary}
          selectedElection={printElection ?? effective}
          isClientAudience={isClientAudience}
          onClose={() => setPrintOpen(false)}
        />
      )}
    </section>
  );
}

function SummaryDatum({ label, value, tabular = false }: { label: string; value: string; tabular?: boolean }) {
  return (
    <div className="min-w-0 rounded-xl border border-white/80 bg-white/90 px-3 py-2.5">
      <dt className="text-xs font-semibold uppercase tracking-wide text-neutral-500">{label}</dt>
      <dd className={`mt-1 text-sm font-semibold text-neutral-950 [overflow-wrap:anywhere] ${tabular ? 'tabular-nums' : ''}`}>
        {value}
      </dd>
    </div>
  );
}

function PrintableW4Dialog({
  open,
  summary,
  selectedElection,
  isClientAudience,
  onClose,
}: {
  open: boolean;
  summary: EmployeeW4Summary;
  selectedElection: W4SummaryElection | null;
  isClientAudience: boolean;
  onClose: () => void;
}) {
  if (!open) return null;
  const hints = selectedElection && selectedElection.id !== summary.effective_election?.id
    ? selectedElection.completeness_hints
    : summary.completeness_hints;
  const payrollUsage = summary.payroll_usage;
  // Only a form that came on paper is paper evidence; an online-signed W-4 keeps its signed PDF in Payroll.
  const channel = selectedElection?.signing_channel ?? null;
  const online = Boolean(channel) && channel !== PAPER_CHANNEL;

  return (
    <Dialog open={open} onOpenChange={(nextOpen) => { if (!nextOpen) onClose(); }}>
      <DialogContent className="w4-summary-print-dialog max-h-[90dvh] max-w-3xl overflow-y-auto">
        <DialogHeader className="print:hidden">
          <DialogTitle>Printable W-4 on file summary</DialogTitle>
          <DialogDescription>
            {online
              ? 'Review this read-only W-4 summary, then print or save as PDF for employer retention.'
              : 'Review this read-only paper W-4 evidence sheet, then print or save as PDF for employer retention.'}
          </DialogDescription>
        </DialogHeader>

        <article className="w4-summary-print-sheet space-y-5 rounded-xl border border-neutral-200 bg-white p-5 text-neutral-950">
          <header className="w4-summary-print-section flex flex-wrap items-start justify-between gap-4 border-b border-neutral-300 pb-4">
            <div className="min-w-0">
              <p className="text-xs font-bold uppercase tracking-[0.14em] text-neutral-500">
                {online ? 'Form W-4 Summary · Signed online · Read-only' : 'Paper Form W-4 Evidence Summary · Read-only'}
              </p>
              <h2 className="mt-1 font-display text-xl font-extrabold text-neutral-950 [overflow-wrap:anywhere]">
                {summary.employee.full_name}
              </h2>
              <p className="mt-1 text-sm text-neutral-700 [overflow-wrap:anywhere]">
                Employer: {summary.company.name}
                {summary.employee.department_name ? ` · ${summary.employee.department_name}` : ''}
              </p>
            </div>
            <div className="text-left text-xs text-neutral-600 sm:text-right">
              <p>SSN (masked): <strong className="font-mono text-neutral-950">{summary.employee.ssn_masked || 'Not on file'}</strong></p>
              <p>Pay date checked: <strong className="text-neutral-950">{formatDate(summary.as_of_pay_date)}</strong></p>
              <p>Prepared (Guam): <strong className="text-neutral-950">{formatDate(summary.guam_today)}</strong></p>
            </div>
          </header>

          {payrollUsage?.differs_from_current_history && payrollUsage.warning && (
            <section className="w4-summary-print-section rounded-lg border border-amber-400 bg-amber-50 p-3 text-sm text-neutral-950">
              <p className="font-bold">{payrollUsage.summary_label || 'Payroll Election Notice'}</p>
              <p className="mt-1 text-xs leading-5">{payrollUsage.warning}</p>
            </section>
          )}

          {payrollUsage?.note && (
            <section className="w4-summary-print-section rounded-lg border border-neutral-300 bg-neutral-50 p-3 text-xs leading-5 text-neutral-800">
              <p>{payrollUsage.note}</p>
            </section>
          )}

          {payrollUsage?.other_runs_differ && payrollUsage.other_runs_note && (
            <section className="w4-summary-print-section rounded-lg border border-amber-400 bg-amber-50 p-3 text-xs leading-5 text-neutral-950">
              <p>{payrollUsage.other_runs_note}</p>
            </section>
          )}

          {summary.exempt_renewal.flagged && (
            <section className="w4-summary-print-section rounded-lg border border-amber-400 bg-amber-50 p-3 text-sm text-neutral-950">
              <p className="font-bold">
                {summary.exempt_renewal.status === 'possible_exempt'
                  ? 'Possible Exempt Status — Confirm on Paper Form W-4'
                  : `${summary.exempt_renewal.renewal_year} Exempt-Status Renewal Flag · Due ${summary.exempt_renewal.renewal_due_on ? formatDate(summary.exempt_renewal.renewal_due_on) : 'Feb 16, 2027'}`}
              </p>
              <p className="mt-1 text-xs leading-5">{summary.exempt_renewal.notice}</p>
            </section>
          )}

          <section className="w4-summary-print-section space-y-3">
            <h3 className="text-sm font-bold uppercase tracking-wide text-neutral-700">
              {selectedElection ? `Recorded election · Effective ${effectiveWithFirstPayroll(selectedElection)}` : 'Election in effect'}
            </h3>
            {selectedElection ? (
              <dl className="grid grid-cols-1 gap-2.5 text-sm sm:grid-cols-2">
                <PrintField label="Status for pay date" value={getPayDateStatusMeta(selectedElection.status_for_pay_date, payrollUsage).label} />
                <PrintField label="Form W-4 edition" value={`Form W-4 (${selectedElection.w4_form_version})`} />
                <PrintField label="Filing status (Step 1c)" value={filingStatusLabel(selectedElection.filing_status)} />
                <PrintField label="Effective date" value={effectiveWithFirstPayroll(selectedElection)} />
                {channel && <PrintField label="How it came in" value={channel} />}
                <PrintField
                  label="Employee signed date"
                  value={
                    selectedElection.w4_signed_on
                      ? `${formatDate(selectedElection.w4_signed_on)}${selectedElection.signed_by_label ? ` · ${selectedElection.signed_by_label}` : ''}`
                      : 'Not recorded'
                  }
                />
                <PrintField label="Step 2 · Multiple jobs" value={selectedElection.w4_step2_multiple_jobs ? 'Yes (checked)' : 'No'} />
                <PrintField label="Step 3 · Dependent credit" value={formatCurrency(selectedElection.w4_dependent_credit)} />
                <PrintField label="Step 4(a) · Other income" value={formatCurrency(selectedElection.w4_step4a_other_income)} />
                <PrintField label="Step 4(b) · Deductions" value={formatCurrency(selectedElection.w4_step4b_deductions)} />
                <PrintField label="Step 4(c) · Extra withholding" value={`${formatCurrency(selectedElection.additional_withholding)} per pay period`} />
                <PrintField label="Exempt status" value={exemptStatusLabel(selectedElection)} />
                {selectedElection.w4_form_version < 2020 && (
                  <PrintField label="Pre-2020 allowances" value={String(selectedElection.allowances)} />
                )}
                <PrintField label="Entry source" value={selectedElection.source_label} />
                {!isClientAudience && (
                  <PrintField label="Source reference" value={selectedElection.w4_source_reference || 'Not recorded'} />
                )}
                <PrintField
                  label="Entered by"
                  value={`${selectedElection.entered_by_name || 'Not recorded'} (${formatGuamDateTime(selectedElection.created_at)})`}
                />
                <PrintField
                  label="Approved / verified by"
                  value={formatApprovalDetail(selectedElection, true)}
                />
                {!isClientAudience && (
                  <PrintField label="Change reason" value={selectedElection.reason || 'Not recorded'} />
                )}
              </dl>
            ) : (
              <p className="text-sm text-neutral-700">
                {payrollUsage?.has_payroll_item && payrollUsage.election_id_recorded !== false
                  ? `${noEffectiveElectionHeading(payrollUsage)} (${formatDate(summary.as_of_pay_date)}).`
                  : `No dated Form W-4 election is in effect for ${formatDate(summary.as_of_pay_date)}.`}
              </p>
            )}
            <p className="text-xs leading-5 text-neutral-600">{EXEMPT_RELIANCE_NOTE}</p>
          </section>

          {hints.length > 0 && (
            <section className="w4-summary-print-section space-y-2 border-t border-neutral-200 pt-3">
              <h3 className="text-xs font-bold uppercase tracking-wide text-neutral-700">Completeness hints</h3>
              <ul className="list-disc space-y-1 pl-5 text-xs leading-5 text-neutral-800">
                {hints.map((hint) => (
                  <li key={hint.code}>{hint.message}</li>
                ))}
              </ul>
            </section>
          )}

          {summary.linked_documents.length > 0 && (
            <section className="w4-summary-print-section space-y-2 border-t border-neutral-200 pt-3">
              <h3 className="text-xs font-bold uppercase tracking-wide text-neutral-700">Documents-tab W-4 files on record</h3>
              <ul className="list-disc space-y-1 pl-5 text-xs leading-5 text-neutral-800">
                {summary.linked_documents.map((doc) => (
                  <li key={doc.id}>
                    {doc.title} ({doc.file_name}) · Uploaded {formatGuamDateTime(doc.created_at)}
                  </li>
                ))}
              </ul>
            </section>
          )}

          {summary.elections.length > 1 && (
            <section className="w4-summary-print-section space-y-2 border-t border-neutral-200 pt-3">
              <h3 className="text-xs font-bold uppercase tracking-wide text-neutral-700">Effective-dated election history</h3>
              <table className="w-full border-collapse text-left text-xs">
                <thead>
                  <tr className="border-b border-neutral-300 text-neutral-600">
                    <th className="py-1.5 pr-2 font-semibold">Effective</th>
                    <th className="py-1.5 pr-2 font-semibold">Signed</th>
                    <th className="py-1.5 pr-2 font-semibold">Status</th>
                    <th className="py-1.5 pr-2 font-semibold">Edition / Filing</th>
                    <th className="py-1.5 pr-2 font-semibold">Entered / Approved</th>
                  </tr>
                </thead>
                <tbody>
                  {summary.elections.map((row) => (
                    <tr key={row.id} className="border-b border-neutral-200">
                      <td className="py-1.5 pr-2 font-medium">{formatDate(row.effective_on)}</td>
                      <td className="py-1.5 pr-2">{row.w4_signed_on ? formatDate(row.w4_signed_on) : '—'}</td>
                      <td className="py-1.5 pr-2 font-medium">{getPayDateStatusMeta(row.status_for_pay_date, payrollUsage).label}</td>
                      <td className="py-1.5 pr-2">Form {row.w4_form_version} · {filingStatusLabel(row.filing_status)}</td>
                      <td className="py-1.5 pr-2">
                        {row.entered_by_name || '—'} · {formatApprovalDetail(row)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </section>
          )}

          <footer className="w4-summary-print-section flex items-center gap-2 border-t border-neutral-300 pt-3 text-xs text-neutral-600">
            <CheckCircle2 className="h-3.5 w-3.5 shrink-0 text-neutral-500" aria-hidden="true" />
            <span>
              {online
                ? 'Read-only record of the Form W-4 values on file. The employee signed this form online; Payroll keeps the signed PDF and its signing record.'
                : 'Read-only record of entered Form W-4 values on file. Retain the employee’s original signed paper Form W-4 per IRS/DRT retention rules.'}
            </span>
          </footer>
        </article>

        <DialogFooter className="print:hidden">
          <Button type="button" variant="outline" onClick={onClose}>Close</Button>
          <Button type="button" onClick={() => window.print()}>
            <Printer className="mr-2 h-4 w-4" aria-hidden="true" />
            Print
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

const PAPER_CHANNEL = 'Paper form';

/** The record's effective date, with the payroll staff chose when they applied it, so the sheet matches the review. */
function effectiveWithFirstPayroll(election: W4SummaryElection): string {
  const effective = formatDate(election.effective_on);
  return election.first_pay_date ? `${effective} · first payroll ${formatDate(election.first_pay_date)}` : effective;
}

function PrintField({ label, value }: { label: string; value: string }) {
  return (
    <div className="min-w-0 border-b border-neutral-100 pb-1.5">
      <dt className="text-[11px] font-semibold uppercase tracking-wide text-neutral-500">{label}</dt>
      <dd className="mt-0.5 font-medium text-neutral-950 [overflow-wrap:anywhere]">{value}</dd>
    </div>
  );
}

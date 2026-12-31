import { useEffect, useRef, useState, type ReactElement } from 'react';
import { AlertTriangle, Download, FileCheck2, RefreshCw } from 'lucide-react';
import { forPurpose } from '@/lib/file-purpose';
import { ActionFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { formatCurrency, formatGuamDateTime } from '@/lib/utils';
import { ApiError, clientPayPeriodsApi, payPeriodsApi, type PayrollRunReceipt } from '@/services/api';

interface PayrollCommitReceiptCardProps {
  audience: 'staff' | 'client';
  companyId: number;
  payPeriodId: number;
  status?: string;
  correctionStatus?: string | null;
  voidedAt?: string | null;
}

function amountNumber(value: string | null | undefined): number {
  const parsed = Number(value ?? 0);
  return Number.isFinite(parsed) ? parsed : 0;
}

function isNotFoundError(error: unknown): boolean {
  if (error instanceof ApiError) return error.status === 404;
  if (error !== null && typeof error === 'object' && 'status' in error) {
    return (error as { status?: unknown }).status === 404;
  }
  return false;
}

function triggerDownload(blob: Blob, filename: string): void {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = filename;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

export function PayrollCommitReceiptCard({
  audience,
  companyId,
  payPeriodId,
  status,
  correctionStatus,
  voidedAt,
}: PayrollCommitReceiptCardProps): ReactElement | null {
  const [receipt, setReceipt] = useState<PayrollRunReceipt | null>(null);
  const [loadState, setLoadState] = useState<'loading' | 'loaded' | 'not_found' | 'error'>('loading');
  const [loadError, setLoadError] = useState<string | null>(null);
  const [retryCount, setRetryCount] = useState(0);
  const [downloading, setDownloading] = useState(false);
  const [downloadError, setDownloadError, downloadErrorAttempt] = useFeedbackState<string | null>(null);
  const requestIdRef = useRef(0);
  const anchorRef = useRef<HTMLDivElement | null>(null);
  const lastPeriodIdentityRef = useRef<string | null>(null);
  const loadedPeriodIdentityRef = useRef<string | null>(null);
  const scrolledHashKeyRef = useRef<string | null>(null);

  const shouldLoad =
    (!status || status === 'committed') &&
    Number.isInteger(companyId) &&
    companyId > 0 &&
    Number.isInteger(payPeriodId) &&
    payPeriodId > 0;

  const periodIdentity = `${audience}:${companyId}:${payPeriodId}`;
  const lifecycleSignature = `${correctionStatus ?? ''}|${voidedAt ?? ''}`;

  useEffect(() => {
    const requestId = ++requestIdRef.current;
    void lifecycleSignature;
    void retryCount;
    setDownloadError(null);

    if (lastPeriodIdentityRef.current !== periodIdentity) {
      lastPeriodIdentityRef.current = periodIdentity;
      loadedPeriodIdentityRef.current = null;
      setReceipt(null);
      setLoadError(null);
      setLoadState(shouldLoad ? 'loading' : 'not_found');
    }

    if (!shouldLoad) {
      loadedPeriodIdentityRef.current = null;
      setReceipt(null);
      setLoadError(null);
      setLoadState('not_found');
      return;
    }

    const fetcher =
      audience === 'staff' ? payPeriodsApi.receipt : clientPayPeriodsApi.receipt;
    if (typeof fetcher !== 'function') {
      loadedPeriodIdentityRef.current = null;
      setReceipt(null);
      setLoadError(null);
      setLoadState('not_found');
      return;
    }

    let active = true;
    void fetcher(payPeriodId, companyId)
      .then((response) => {
        if (!active || requestIdRef.current !== requestId) return;
        const loaded = response?.receipt;
        if (loaded && loaded.pay_period_id === payPeriodId) {
          loadedPeriodIdentityRef.current = periodIdentity;
          setReceipt(loaded);
          setLoadError(null);
          setLoadState('loaded');
        } else {
          loadedPeriodIdentityRef.current = null;
          setReceipt(null);
          setLoadError(null);
          setLoadState('not_found');
        }
      })
      .catch((error: unknown) => {
        if (!active || requestIdRef.current !== requestId) return;
        if (isNotFoundError(error)) {
          loadedPeriodIdentityRef.current = null;
          setReceipt(null);
          setLoadError(null);
          setLoadState('not_found');
          return;
        }
        const message =
          error instanceof Error && error.message.trim()
            ? error.message
            : 'Could not load commit receipt. Try again.';
        setLoadError(message);
        if (loadedPeriodIdentityRef.current !== periodIdentity) {
          setReceipt(null);
          setLoadState('error');
        } else {
          setLoadState('loaded');
        }
      });

    return () => {
      active = false;
    };
  }, [audience, companyId, lifecycleSignature, payPeriodId, periodIdentity, retryCount, setDownloadError, shouldLoad]);

  useEffect(() => {
    if (!receipt) return;
    if (window.location.hash !== '#commit-receipt') return;
    const hashKey = `${companyId}:${payPeriodId}`;
    if (scrolledHashKeyRef.current === hashKey) return;
    scrolledHashKeyRef.current = hashKey;
    anchorRef.current?.scrollIntoView?.({ block: 'start' });
  }, [companyId, payPeriodId, receipt]);

  const handleRetryLoad = (): void => {
    setLoadError(null);
    if (loadedPeriodIdentityRef.current !== periodIdentity) {
      setLoadState('loading');
    }
    setRetryCount((count) => count + 1);
  };

  if (!shouldLoad || loadState === 'not_found') return null;

  if (!receipt && loadState === 'error') {
    return (
      <div id="commit-receipt" ref={anchorRef} tabIndex={-1}>
        <Card className="min-w-0 overflow-hidden border-danger-200">
          <CardContent className="p-4 sm:p-6">
            <div
              role="alert"
              className="flex flex-col gap-3 rounded-xl border border-danger-300 bg-danger-50 p-3.5 text-sm text-danger-900 sm:flex-row sm:items-center sm:justify-between"
            >
              <div className="flex min-w-0 items-start gap-3">
                <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
                <div className="min-w-0 space-y-0.5">
                  <p className="font-semibold">Could not load commit receipt</p>
                  <p className="break-words text-xs leading-5 text-danger-800">
                    {loadError || 'An unexpected error occurred while loading the receipt.'}
                  </p>
                </div>
              </div>
              <Button
                type="button"
                variant="outline"
                className="min-h-10 w-full shrink-0 sm:w-auto"
                onClick={handleRetryLoad}
              >
                <RefreshCw className="mr-2 h-4 w-4" aria-hidden="true" />
                Retry
              </Button>
            </div>
          </CardContent>
        </Card>
      </div>
    );
  }

  if (!receipt) {
    return <div id="commit-receipt" ref={anchorRef} tabIndex={-1} />;
  }

  const handleDownloadPdf = async (): Promise<void> => {
    if (downloading) return;
    const pdfFetcher =
      audience === 'staff' ? payPeriodsApi.receiptPdf : clientPayPeriodsApi.receiptPdf;
    if (typeof pdfFetcher !== 'function') return;

    setDownloading(true);
    setDownloadError(null);
    try {
      const result = await forPurpose('save', () => pdfFetcher(payPeriodId, companyId));
      triggerDownload(result.blob, result.filename || `${receipt.receipt_number}.pdf`);
    } catch (error: unknown) {
      setDownloadError(error instanceof Error ? error.message : 'Could not download receipt PDF. Try again.');
    } finally {
      setDownloading(false);
    }
  };

  const totals = receipt.totals;
  const approval = receipt.approval;
  const nonTaxable = amountNumber(totals.non_taxable_pay);
  const otherDeductions = amountNumber(totals.other_employee_deductions);
  const loanRepayments = amountNumber(totals.loan_repayments);
  const tipsPaidOut = amountNumber(totals.tips_paid_out);
  const employerContributions = amountNumber(totals.employer_contributions);
  const nonDisbursed = amountNumber(totals.non_disbursed_adjustment);
  const showNonDisbursed = receipt.run_kind === 'corrective_paycheck' || Math.abs(nonDisbursed) > 0.004;

  const totalRows: Array<{ label: string; value: string; emphasis?: boolean; detail?: string }> = [
    { label: 'Paychecks', value: String(totals.paycheck_count) },
    { label: 'Gross pay', value: formatCurrency(amountNumber(totals.gross_pay)) },
    ...(Math.abs(nonTaxable) > 0.004 ? [{ label: 'Non-taxable pay', value: formatCurrency(nonTaxable) }] : []),
    { label: 'Employee taxes', value: formatCurrency(amountNumber(totals.employee_taxes)) },
    ...(Math.abs(otherDeductions) > 0.004 ? [{ label: 'Other employee deductions', value: formatCurrency(otherDeductions) }] : []),
    ...(Math.abs(loanRepayments) > 0.004 ? [{ label: 'Loan repayments', value: formatCurrency(loanRepayments) }] : []),
    ...(Math.abs(tipsPaidOut) > 0.004 ? [{ label: 'Tips paid out', value: formatCurrency(tipsPaidOut) }] : []),
    { label: 'Net pay', value: formatCurrency(amountNumber(totals.net_pay)), emphasis: true },
    {
      label: 'Paper checks',
      value: formatCurrency(amountNumber(totals.check_disbursement_total)),
      detail: `${totals.check_count} ${totals.check_count === 1 ? 'check' : 'checks'}`,
    },
    {
      label: 'Direct deposit',
      value: formatCurrency(amountNumber(totals.direct_deposit_disbursement_total)),
      detail: `${totals.direct_deposit_count} ${totals.direct_deposit_count === 1 ? 'transfer' : 'transfers'}`,
    },
    ...(showNonDisbursed
      ? [
          {
            label: 'Non-disbursed adjustment',
            value: formatCurrency(nonDisbursed),
            detail: nonDisbursed < 0 ? 'Negative clawback / offset' : undefined,
          },
        ]
      : []),
    { label: 'Employer taxes', value: formatCurrency(amountNumber(totals.employer_taxes)) },
    ...(Math.abs(employerContributions) > 0.004
      ? [{ label: 'Employer contributions', value: formatCurrency(employerContributions) }]
      : []),
    { label: 'Total payroll cost', value: formatCurrency(amountNumber(totals.total_payroll_cost)), emphasis: true },
  ];

  const milestones: Array<{ label: string; actor: string; timestamp: string }> =
    audience === 'staff'
      ? [
          {
            label: 'Calculated',
            actor: receipt.lifecycle.calculated?.actor_name || '—',
            timestamp: receipt.lifecycle.calculated?.at_chst || '—',
          },
          {
            label: 'Staff approved',
            actor: receipt.lifecycle.staff_approved?.actor_name || '—',
            timestamp: receipt.lifecycle.staff_approved?.at_chst || '—',
          },
          {
            label: `Client approval (${approval.approval_method_label})`,
            actor: receipt.lifecycle.client_approved.approved_by_name || '—',
            timestamp: receipt.lifecycle.client_approved.at_chst || '—',
          },
          {
            label: 'Committed',
            actor: receipt.lifecycle.committed.actor_name || '—',
            timestamp: receipt.lifecycle.committed.at_chst || receipt.issued_at_chst || '—',
          },
        ]
      : [
          ...(approval.approval_method !== 'not_required'
            ? [
                {
                  label: `Client approval (${approval.approval_method_label})`,
                  actor: receipt.lifecycle.client_approved.approved_by_name || '—',
                  timestamp: receipt.lifecycle.client_approved.at_chst || '—',
                },
              ]
            : []),
          {
            label: 'Committed',
            actor: receipt.lifecycle.committed.actor_name || 'Cornerstone Payroll',
            timestamp: receipt.lifecycle.committed.at_chst || receipt.issued_at_chst || '—',
          },
        ];

  const effectiveVoided =
    audience === 'staff' &&
    Boolean(receipt.voided || correctionStatus === 'voided' || voidedAt);

  const fallbackVoidedAtChst = (() => {
    if (receipt.voided_at_chst) return receipt.voided_at_chst;
    if (!voidedAt) return null;
    const formatted = formatGuamDateTime(voidedAt, { second: undefined });
    return formatted === 'Not recorded' ? null : formatted;
  })();

  const effectiveVoidBanner =
    receipt.void_banner ||
    (fallbackVoidedAtChst ? `VOIDED on ${fallbackVoidedAtChst}` : 'VOIDED');

  return (
    <div id="commit-receipt" ref={anchorRef} tabIndex={-1}>
      <Card className="min-w-0 overflow-hidden border-primary-200">
      <CardHeader className="space-y-3 border-b border-neutral-200 bg-neutral-50/70 p-4 sm:p-6">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div className="flex min-w-0 items-start gap-3">
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-700 text-white">
              <FileCheck2 className="h-5 w-5" aria-hidden="true" />
            </div>
            <div className="min-w-0 space-y-1">
              <div className="flex flex-wrap items-center gap-2">
                <CardTitle className="break-words text-lg text-neutral-950">{receipt.title}</CardTitle>
                <Badge variant="info">{receipt.receipt_number}</Badge>
                <Badge variant="default">{receipt.run_kind_label}</Badge>
                {receipt.company.demo && <Badge variant="warning">Demo</Badge>}
              </div>
              <p className="break-words text-xs text-neutral-600 sm:text-sm">
                {receipt.company.name} · Period {formatDateRange(receipt.pay_period.start_date, receipt.pay_period.end_date)} · Pay date {formatDate(receipt.pay_period.pay_date)}
              </p>
              {receipt.issued_at_chst && (
                <p className="text-xs text-neutral-500">Issued {receipt.issued_at_chst}</p>
              )}
            </div>
          </div>
          <Button
            variant="outline"
            className="min-h-11 w-full shrink-0 sm:w-auto"
            disabled={downloading}
            onClick={() => void handleDownloadPdf()}
          >
            <Download className="mr-2 h-4 w-4" aria-hidden="true" />
            {downloading ? 'Preparing PDF…' : 'Download Receipt PDF'}
          </Button>
        </div>

        {effectiveVoided && (
          <div
            role="alert"
            className="flex items-start gap-3 rounded-xl border border-danger-300 bg-danger-50 p-3.5 text-sm text-danger-900"
          >
            <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
            <div className="min-w-0 space-y-0.5">
              <p className="font-bold">{effectiveVoidBanner}</p>
              <p className="text-xs leading-5 text-danger-800">
                This payroll run was voided after commit. This receipt is preserved as an immutable historical record.
              </p>
            </div>
          </div>
        )}

        {loadError && (
          <div
            role="alert"
            className="flex flex-col gap-3 rounded-xl border border-warning-300 bg-warning-50 p-3.5 text-sm text-warning-900 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="flex min-w-0 items-start gap-3">
              <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-warning-700" aria-hidden="true" />
              <div className="min-w-0 space-y-0.5">
                <p className="font-semibold">Could not refresh commit receipt</p>
                <p className="break-words text-xs leading-5 text-warning-800">
                  Showing the last loaded receipt. {loadError}
                </p>
              </div>
            </div>
            <Button
              type="button"
              variant="outline"
              className="min-h-10 w-full shrink-0 sm:w-auto"
              onClick={handleRetryLoad}
            >
              <RefreshCw className="mr-2 h-4 w-4" aria-hidden="true" />
              Retry
            </Button>
          </div>
        )}

        {downloadError && (
          <ActionFeedback retryKey={downloadErrorAttempt} tone="error" message={downloadError} />
        )}
      </CardHeader>

      <CardContent className="space-y-6 p-4 sm:p-6">
        <section aria-label="Reconciled payroll totals" className="space-y-3">
          <h3 className="text-xs font-semibold uppercase tracking-wide text-neutral-500">
            Reconciled totals
          </h3>
          <dl className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
            {totalRows.map((row) => (
              <div
                key={row.label}
                className={`min-w-0 rounded-xl border p-3 ${
                  row.emphasis ? 'border-primary-200 bg-primary-50/40' : 'border-neutral-200 bg-white'
                }`}
              >
                <dt className="text-xs font-medium text-neutral-600">{row.label}</dt>
                <dd className="mt-1 break-words text-base font-semibold tabular-nums text-neutral-950">
                  {row.value}
                </dd>
                {row.detail && <p className="mt-0.5 text-xs text-neutral-500">{row.detail}</p>}
              </div>
            ))}
          </dl>
        </section>

        <section aria-label="Approval and lifecycle record" className="space-y-3 border-t border-neutral-200 pt-5">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h3 className="text-xs font-semibold uppercase tracking-wide text-neutral-500">
              Approval &amp; lifecycle
            </h3>
            <div className="flex flex-wrap items-center gap-2 text-xs text-neutral-600">
              <span>Method: <strong className="text-neutral-900">{approval.approval_method_label}</strong></span>
              {receipt.review_revision != null && (
                <span>· Revision {receipt.review_revision}{receipt.review_checksum_short ? ` (${receipt.review_checksum_short})` : ''}</span>
              )}
            </div>
          </div>

          {(approval.generated_by_name ||
            approval.approved_by_name ||
            approval.approval_recorded_by_name ||
            approval.override_reason ||
            approval.approval_notes ||
            approval.approval_evidence_reference) && (
            <dl className="grid grid-cols-1 gap-2 rounded-xl border border-neutral-200 bg-neutral-50/60 p-3 text-sm sm:grid-cols-2">
              {approval.generated_by_name && (
                <div className="min-w-0">
                  <dt className="text-xs text-neutral-500">Review prepared by</dt>
                  <dd className="break-words font-medium text-neutral-900">{approval.generated_by_name}</dd>
                </div>
              )}
              {approval.approved_by_name && (
                <div className="min-w-0">
                  <dt className="text-xs text-neutral-500">Approved by</dt>
                  <dd className="break-words font-medium text-neutral-900">{approval.approved_by_name}</dd>
                </div>
              )}
              {approval.approval_recorded_by_name && approval.approval_recorded_by_name !== approval.approved_by_name && (
                <div className="min-w-0">
                  <dt className="text-xs text-neutral-500">Approval recorded by</dt>
                  <dd className="break-words font-medium text-neutral-900">{approval.approval_recorded_by_name}</dd>
                </div>
              )}
              {approval.approval_evidence_reference && (
                <div className="min-w-0">
                  <dt className="text-xs text-neutral-500">Evidence reference</dt>
                  <dd className="break-words font-medium text-neutral-900">{approval.approval_evidence_reference}</dd>
                </div>
              )}
              {approval.override_reason && (
                <div className="min-w-0 sm:col-span-2">
                  <dt className="text-xs text-neutral-500">Override reason</dt>
                  <dd className="whitespace-pre-wrap break-words text-neutral-900">{approval.override_reason}</dd>
                </div>
              )}
              {approval.approval_notes && (
                <div className="min-w-0 sm:col-span-2">
                  <dt className="text-xs text-neutral-500">Approval notes</dt>
                  <dd className="whitespace-pre-wrap break-words text-neutral-900">{approval.approval_notes}</dd>
                </div>
              )}
            </dl>
          )}

          <ol className="divide-y divide-neutral-200 rounded-xl border border-neutral-200 bg-white">
            {milestones.map((step) => (
              <li
                key={step.label}
                className="flex flex-col gap-1 px-3.5 py-2.5 text-sm sm:flex-row sm:items-center sm:justify-between"
              >
                <div className="min-w-0">
                  <p className="font-medium text-neutral-900">{step.label}</p>
                  <p className="break-words text-xs text-neutral-600">{step.actor}</p>
                </div>
                <p className="shrink-0 text-xs tabular-nums text-neutral-500">{step.timestamp}</p>
              </li>
            ))}
          </ol>
        </section>
      </CardContent>
      </Card>
    </div>
  );
}

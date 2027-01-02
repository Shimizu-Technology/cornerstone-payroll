

import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { AlertTriangle, Loader2, MailCheck, ShieldCheck } from 'lucide-react';
import { Button } from '@/components/ui/button';

import { Alert } from '@/components/ui/alert';

import type { PayPeriod, PayrollItem } from '@/types';
import { formatGuam } from '@/lib/payrollSubmissionFormat';
import { ASK_FIRM_ADMIN_TEXT, clientApprovalRecordingGuidance, FIRM_APPROVED_TEXT, hasOpenChangeRequest, staffClientApprovalStatus } from '@/lib/payrollClientCommitReason';
import { useSupportSession } from '@/lib/support-session';
import { useOptionalSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { portalAlertRecipientsApi } from '@/services/portal-notifications-api';
import { nextPayrollRateText } from '@/lib/pay-change';
import { ClientApprovalOverride } from './ClientApprovalOverride';
import { PayRunLoanScheduleCards } from './PayRunLoanScheduleCards';
import type { PayRunSectionProps } from './usePayRunController';
import { canUsePayRunClientFiles } from '@/lib/importSources';
import { PortalImportAction } from '@/components/payroll-submissions/PortalImportAction';
import { adminPayrollSubmissionsApi, type PeriodDetail } from '@/services/payrollSubmissions';

const approvalAdminList = new Intl.ListFormat('en', { type: 'disjunction' });

function ClientApprovalRecordingNote({ companyId, guidance }: { companyId?: number; guidance: string }): ReactElement {
  const canReadTeam = useOptionalSelectedCompanyCapability('manage_client_administration', companyId);
  const nameAdmins = guidance === ASK_FIRM_ADMIN_TEXT && canReadTeam;
  const [admins, setAdmins] = useState<{ companyId: number; names: string[] } | null>(null);

  useEffect(() => {
    if (!nameAdmins || !companyId) return;
    let current = true;
    void portalAlertRecipientsApi.get(companyId).then(({ data }) => {
      if (!current || data.company_id !== companyId) return;
      const names = data.eligible_users
        .filter(user => ['org_admin', 'admin', 'super_admin'].includes(user.role))
        .map(user => user.name?.trim() ?? '')
        .filter(Boolean);
      setAdmins({ companyId, names: [...new Set(names)] });
    }).catch(() => {});
    return () => { current = false; };
  }, [companyId, nameAdmins]);

  const names = nameAdmins && admins && admins.companyId === companyId ? admins.names : [];
  return <p className="mt-3 text-sm text-neutral-800">{names.length
    ? `Did the client say yes by phone or email? You can’t record it yourself. Ask ${approvalAdminList.format(names)}.`
    : guidance}</p>;
}

const CLIENT_FILE_STATUS: Record<string, string> = { waiting: 'Waiting for review', imported: 'Imported', 'set aside': 'Set aside' };

export function PayRunClientFiles({ payPeriod, canEdit = false, onApplied, onRaisesDecided, onChooseAnotherFile, onReviewClosed }: { payPeriod: PayPeriod; canEdit?: boolean; /** Approved raises changed pay, and maybe paychecks already on this payroll. */ onRaisesDecided?: () => void; onChooseAnotherFile?: () => void; onReviewClosed?: () => void; onApplied?: (updated?: PayPeriod & { payroll_items?: PayrollItem[] }) => void }) {
  const files = payPeriod.client_files;
  const [period, setPeriod] = useState<PeriodDetail | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState('');
  if (!files) return null;
  // The client's files are already linked to this run, so they open here without picking them again.
  const openFiles = async () => {
    setLoading(true); setError('');
    try { setPeriod((await adminPayrollSubmissionsApi.get(String(files.period_id))).data); }
    catch (err) { setError(err instanceof Error ? err.message : 'Could not open the client’s files'); }
    finally { setLoading(false); }
  };
  const canUse = canEdit && canUsePayRunClientFiles(payPeriod);
  return <section aria-label="Files from the client" className="space-y-2 rounded-lg border border-neutral-200 bg-white p-3 text-sm">
    {!onChooseAnotherFile && <h3 className="font-semibold">Files from the client</h3>}
    <p>{!onChooseAnotherFile && <>{CLIENT_FILE_STATUS[files.status] || files.status} · </>}Sent {formatGuam(files.submitted_at)}</p>
    <div className="flex flex-wrap items-center gap-x-4 gap-y-1">
      {canUse && !period && <Button loading={loading} loadingLabel="Opening…" onClick={() => void openFiles()}>Use the client’s files</Button>}
      {onChooseAnotherFile ? canUse && <Button variant="outline" disabled={loading} onClick={onChooseAnotherFile}>Choose another file</Button>
        : <Link className="inline-flex min-h-11 items-center text-primary-800 underline" to={`/companies/${payPeriod.company_id}/payroll-submissions/${files.period_id}#revision-${files.submission_id}`}>Open pay period files</Link>}
    </div>
    {error && <p role="alert" className="break-words text-danger-800">{error}</p>}
    {/* Files linked to another payroll are used there, never reviewed from this run;
        files that can't be linked say why instead of opening a review that can't work. */}
    {period && !period.pay_period_id && period.pay_period_link_error ? <p role="alert" className="break-words text-warning-950">{period.pay_period_link_error}</p>
      : period?.pay_period_id && period.pay_period_id !== payPeriod.id ? <p className="break-words">
      These files belong to payroll #{period.pay_period_id}. Use them there.{' '}
      <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={`/companies/${payPeriod.company_id}/pay-runs/${period.pay_period_id}`}>Open payroll #{period.pay_period_id}</Link>
    </p> : period && payPeriod.company_id && <PortalImportAction key={period.id ?? period.ref} period={{ ...period, pay_period_id: payPeriod.id }} companyId={payPeriod.company_id} autoOpen onApplied={updated => onApplied?.(updated)} onRaisesDecided={onRaisesDecided} onReviewClosed={() => { setPeriod(null); onReviewClosed?.(); }} />}
  </section>;
}

export function PayRunBlockers({
  part = 'all',
  adoptingConfirmedWorkweek,
  canEditPayPeriod,
  canImportMosa,
  canImportSpikeIntake,
  clientApprovalLoading,
  companyId,
  enabledIntakeAdapters = [],
  financialActionsHeld,
  handleAdoptConfirmedWorkweek,
  handleRunPayroll,
  hasPendingCalculationChanges,
  openClientApproval,
  openIntakeAdapter,
  processing,
  reloadClientReview,
  setClientOverrideOpen,
  loanSchedule,
  onLoanScheduleChanged,
  payPeriod,
  setImportModalOpen,
  setPayrollIntakeImportOpen
}: PayRunSectionProps<'blockers'> & { part?: 'all' | 'hours' | 'approval' | 'lifecycle' }) {
  const supportSession = useSupportSession();
  const recordingGuidance = clientApprovalRecordingGuidance(payPeriod, supportSession);
  const published = Boolean(payPeriod.payroll_review?.published_at);
  const clientApproved = published && payPeriod.payroll_review?.status === 'approved';
  const clientApproval = staffClientApprovalStatus(payPeriod);
  const ficaNote = payPeriod.annual_fica_review_note;
  const staleEmployees = payPeriod.stale_calculation_employees ?? [];
  const laterPayChanges = payPeriod.pay_changes_after_period ?? [];
  const unverifiedChanges = payPeriod.unverified_employee_changes ?? [];
  const effectiveCompanyId = companyId ?? payPeriod.company_id;
  const showLifecycle = part === 'all' || part === 'lifecycle';
  const showHours = part === 'all' || part === 'hours';
  const showApproval = part === 'all' || part === 'approval';
  return (<>
{showLifecycle && loanSchedule && (loanSchedule.enabled || (loanSchedule.cards?.length ?? 0) > 0) && (
  <PayRunLoanScheduleCards
    payPeriod={payPeriod}
    loanSchedule={loanSchedule}
    companyId={effectiveCompanyId}
    disabled={processing || financialActionsHeld || !canEditPayPeriod}
    onChanged={onLoanScheduleChanged}
  />
)}
{showLifecycle && laterPayChanges.length > 0 && (
  <Alert tone="warning">
    <p className="font-semibold">{laterPayChanges.length === 1 ? '1 employee has a pay change' : `${laterPayChanges.length} employees have pay changes`} starting after this period</p>
    <ul className="mt-1 list-disc space-y-1 pl-5">
      {laterPayChanges.map((change) => <li key={change.employee_id}>{change.employee_name} · {nextPayrollRateText(change)}</li>)}
    </ul>
  </Alert>
)}
{showLifecycle && staleEmployees.length > 0 && (payPeriod.status === 'calculated' || payPeriod.status === 'approved') && (
  <Alert id="payroll-stale-calculation" tone="error" tabIndex={-1}>
    <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
      <div className="flex items-start gap-3">
        <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
        <div>
          <p className="font-semibold">Recalculate payroll — employee details changed after calculation</p>
          <p className="mt-1 max-w-4xl text-sm leading-6 text-danger-800">
            {payPeriod.status === 'approved'
              ? 'Unapprove and recalculate this payroll before committing so every paycheck reflects current pay, withholding, tax ID, payment delivery, and status.'
              : 'Approve and commit are blocked until you recalculate this run with updated employee details.'}
          </p>
          <ul className="mt-2 list-disc space-y-1 pl-5 text-sm text-danger-900">
            {staleEmployees.map((entry) => (
              <li key={entry.payroll_item_id}>
                <span className="font-medium">{entry.name}</span> — {entry.reason}
              </li>
            ))}
          </ul>
        </div>
      </div>
      {payPeriod.status === 'calculated' && canEditPayPeriod && handleRunPayroll && (
        <Button
          type="button"
          variant="outline"
          className="shrink-0 border-danger-300 bg-white text-danger-900 hover:bg-danger-100"
          disabled={processing || financialActionsHeld}
          onClick={() => void handleRunPayroll()}
        >
          Recalculate
        </Button>
      )}
    </div>
  </Alert>
)}
{showLifecycle && unverifiedChanges.length > 0 && payPeriod.status !== 'committed' && payPeriod.correction_status !== 'voided' && (
  <Alert id="payroll-unverified-changes" tone="warning" tabIndex={-1} className="border-warning-200 bg-warning-50/70">
    <div>
      <p className="font-semibold text-warning-950">
        Changed since last payroll, not verified ({unverifiedChanges.length})
      </p>
      <p className="mt-1 text-sm leading-6 text-warning-900">
        These client-managed employee updates do not block calculating, approving, or client review. Verify them or acknowledge every item in the Commit dialog before finalizing payroll.
      </p>
      <ul className="mt-2 space-y-1.5 text-sm text-warning-950">
        {unverifiedChanges.map((item) => (
          <li key={item.id} className="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
            {effectiveCompanyId ? (
              <Link className="font-medium text-primary-800 underline" to={`/companies/${effectiveCompanyId}/employees/${item.employee_id}`}>
                {item.employee_name}
              </Link>
            ) : (
              <span className="font-medium">{item.employee_name}</span>
            )}
            <span>— {item.summary}</span>
            <span className="text-xs font-medium text-warning-800">
              ({item.status === 'returned_to_client' ? 'Sent back to client' : 'Pending verification'})
            </span>
            {effectiveCompanyId && <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline"
              to={`/companies/${effectiveCompanyId}/verifications?item_id=${item.id}`}>Review change</Link>}
          </li>
        ))}
      </ul>
    </div>
  </Alert>
)}
{showHours && payPeriod.client_files?.blocks_calculation && <Alert>
  <p>Calculate is blocked until you <Link className="text-primary-800 underline" to={`/companies/${payPeriod.company_id}/payroll-submissions/${payPeriod.client_files.period_id}#revision-${payPeriod.client_files.submission_id}`}>review this revision</Link> and import it or record why it is set aside.</p>
</Alert>}
{showHours && hasPendingCalculationChanges && (
          <Alert>
            <p className="font-semibold">Recalculate to include your changes</p>
            <p className="mt-1 text-sm leading-6 text-warning-800">
              The values below have changed, but the calculated payroll and client review still reflect the previous amounts. Recalculate before approval.
            </p>
          </Alert>
        )}
{showApproval && payPeriod.payroll_review && (payPeriod.client_payroll_approval_required || payPeriod.payroll_review.published_at) && (
          <Alert id="payroll-client-review" tabIndex={-1} tone={clientApproved ? 'success' : 'warning'} className={clientApproved ? 'border-success-200 bg-success-50/70' : 'border-warning-200 bg-warning-50/70'}>
            <div className="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between">
              <div className="flex items-start gap-3">
                <div className={`mt-0.5 flex h-9 w-9 shrink-0 items-center justify-center rounded-xl ${clientApproved ? 'bg-success-100 text-success-700' : 'bg-warning-100 text-warning-800'}`}>
                  {clientApproved ? <ShieldCheck className="h-5 w-5" /> : <MailCheck className="h-5 w-5" />}
                </div>
                <div>
                  <p className="font-semibold text-neutral-950">
                    {clientApproval ? `${clientApproval} · ${FIRM_APPROVED_TEXT}` : <>Client review revision {payPeriod.payroll_review.revision} · {clientApproved ? 'Approved' : payPeriod.payroll_review.status === 'changes_requested' ? 'Changes requested' : payPeriod.status === 'committed' ? 'Payroll finalized' : payPeriod.client_payroll_approval_required && !published ? 'Not sent to the client yet' : payPeriod.status === 'approved' ? 'Client review disabled' : 'Approve payroll to publish preview'}</>}
                  </p>
                  <p className="mt-1 text-sm leading-6 text-neutral-700">
                    Review ID <span className="font-mono font-semibold">{payPeriod.payroll_review.checksum_short}</span>. This ID changes whenever payroll inputs, source evidence, or calculation results change.
                  </p>
                  {(() => {
                    // The same payroll shared again after the client took back their request.
                    const current = payPeriod.payroll_review;
                    const takenBack = payPeriod.payroll_review_history?.find(entry => entry.change_request_withdrawn_at && entry.revision === current.revision - 1);
                    // Only while the firm's approval stands and the client's approval is needed.
                    const waiting = payPeriod.status === 'approved' && payPeriod.client_payroll_approval_required === true;
                    return takenBack && waiting && !hasOpenChangeRequest(current) && current.status === 'pending' && <div role="status" className="mt-3 space-y-1 text-neutral-900">
                      <p className="font-semibold">{takenBack.change_request_withdrawn_by_name} took back their change request</p>
                      <p>{takenBack.change_request_withdrawn_at && formatGuam(takenBack.change_request_withdrawn_at)}. The same payroll is waiting for the client’s approval again. You don’t need to change anything.</p>
                    </div>;
                  })()}
                  {hasOpenChangeRequest(payPeriod.payroll_review) && <div role="status" className="mt-3 space-y-1 text-warning-950">
                    <p className="font-semibold">{payPeriod.payroll_review.changes_requested_by_name} requested changes</p>
                    <p className="whitespace-pre-wrap break-words">{payPeriod.payroll_review.change_request_note}</p>
                    <p>{payPeriod.payroll_review.changes_requested_at && formatGuam(payPeriod.payroll_review.changes_requested_at)}</p>
                    <p className="font-semibold">Unapprove to make changes, recalculate, then approve to publish a new revision.</p>
                  </div>}
                  {payPeriod.payroll_review.approval_method === 'cornerstone_override' ? (
                    <div className="mt-1 text-sm text-success-800">
                      <p>Approved by your firm for the client: {payPeriod.payroll_review.approved_by_name}, {payPeriod.payroll_review.approved_at && formatGuam(payPeriod.payroll_review.approved_at)}</p>
                      <p className="whitespace-pre-wrap break-words">{payPeriod.payroll_review.override_reason}</p>
                    </div>
                  ) : clientApproved ? (
                    <p className="mt-1 text-sm text-success-800">
                      Approved by {payPeriod.payroll_review.approved_by_name} via {payPeriod.payroll_review.approval_method === 'client_portal' ? 'client portal' : 'email attestation'}.
                    </p>
                  ) : (
                    <p className="mt-1 text-sm text-warning-900">{payPeriod.status === 'committed' ? 'Payroll is finalized. This review is retained as history.' : payPeriod.payroll_review.status === 'changes_requested' ? "Resolve the client's change request before committing (unapprove to make changes)." : payPeriod.client_payroll_approval_required === false ? 'Client review is disabled. This preview is retained as history; staff can commit without a client decision.' : payPeriod.status === 'approved' && published ? 'Your firm approved this payroll and sent it to the client. The client approves it in their portal, then you can commit.' : payPeriod.client_payroll_approval_required === true ? '“Approve and send to client” approves this payroll for your firm and sends the preview to the client to approve.' : 'Staff approval publishes the preview for the client to review.'}</p>
                  )}
                </div>
              </div>
            </div>
            {(() => {
              if (recordingGuidance) return <ClientApprovalRecordingNote key={payPeriod.company_id} companyId={payPeriod.company_id} guidance={recordingGuidance} />;
              const review = payPeriod.payroll_review;
              const waiting = payPeriod.status === 'approved' && review.status === 'pending' &&
                payPeriod.client_payroll_approval_required && published && !hasOpenChangeRequest(review);
              if (!waiting) return null;
              const canOverride = Boolean(payPeriod.company_id && payPeriod.can_override_client_approval);
              const canRecord = Boolean(payPeriod.can_record_client_approval);
              if (!canOverride && !canRecord) return null;
              return <div className="mt-4 space-y-3 border-t border-warning-200 pt-3">
                <p className="text-sm font-semibold text-neutral-950">Did the client say yes outside the portal?</p>
                <div className="grid gap-3 lg:grid-cols-2">
                  {canRecord && <div className="space-y-2 rounded-lg bg-white/70 p-3">
                    <Button type="button" variant="outline" onClick={() => void openClientApproval()} disabled={clientApprovalLoading} className="bg-white">
                      {clientApprovalLoading ? 'Loading…' : 'Record Email Approval'}
                    </Button>
                    <p className="text-sm text-neutral-700">Use this when a client manager with a portal login said yes in writing. Choose the manager and say where to find the message. This counts as the client’s approval.</p>
                  </div>}
                  {canOverride && payPeriod.company_id && <div className="space-y-2 rounded-lg bg-white/70 p-3">
                    <ClientApprovalOverride key={review.id} companyId={payPeriod.company_id} periodId={payPeriod.id}
                      revisionId={review.id} onDone={reloadClientReview} onOpenChange={setClientOverrideOpen} />
                    <p className="text-sm text-neutral-700">Use this when the client said yes by phone or in person. Your firm approves for the client. The client can see the reason you give.</p>
                  </div>}
                </div>
              </div>;
            })()}
          </Alert>
        )}
{showApproval && payPeriod.payroll_review_history?.some(entry => entry.superseded_at && entry.change_request_note) && <details className="rounded-lg border border-neutral-200 bg-white p-4 text-sm">
  <summary className="min-h-11 cursor-pointer font-semibold">Earlier client change requests</summary>
  {payPeriod.payroll_review_history.filter(entry => entry.superseded_at && entry.change_request_note).map(entry => <div key={entry.id} className="mt-3 space-y-1 border-t pt-3">
    <p className="font-semibold">Revision {entry.revision} · {entry.changes_requested_by_name}</p>
    <p className="whitespace-pre-wrap break-words">{entry.change_request_note}</p>
    {entry.changes_requested_at && <p>{formatGuam(entry.changes_requested_at)}</p>}
    {entry.change_request_withdrawn_at && <p>Taken back by {entry.change_request_withdrawn_by_name} · {formatGuam(entry.change_request_withdrawn_at)}</p>}
  </div>)}
</details>}
{showHours && payPeriod.intake_stale_at && (
          <Alert tone="error">
            <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
              <div className="flex items-start gap-3">
                <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
                <div>
                  <p className="font-semibold">This payroll is stale because the source changed</p>
                  <p className="mt-1 max-w-4xl text-sm leading-6 text-danger-800">{payPeriod.intake_stale_reason}</p>
                  <p className="mt-1 text-sm text-danger-800">Review and apply the current source package. Payroll cannot be approved or committed until that revision is applied.</p>
                </div>
              </div>
              {(enabledIntakeAdapters.length > 0 || canImportMosa || canImportSpikeIntake) && (
                <Button
                  type="button"
                  variant="outline"
                  className="shrink-0 border-danger-300 bg-white text-danger-900 hover:bg-danger-100"
                  onClick={() => {
                    const preferred = enabledIntakeAdapters.find((adapter) => adapter.tracks_reviewed_hours) || enabledIntakeAdapters[0];
                    if (preferred) openIntakeAdapter(preferred.key);
                    else if (canImportMosa) setImportModalOpen(true);
                    else setPayrollIntakeImportOpen(true);
                  }}
                >
                  Review current source
                </Button>
              )}
            </div>
          </Alert>
        )}
        {part !== 'lifecycle' && payPeriod.compensation_warnings?.map((warning) => (
          <Alert key={warning}>
            <p className="max-w-4xl leading-6"><span className="font-semibold">Mid-period pay change.</span> {warning}</p>
          </Alert>
        ))}
        {showHours && payPeriod.compliance_warnings?.filter((warning) => warning !== ficaNote).map((warning) => (
          <Alert key={warning}>
            <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
              <p className="max-w-4xl leading-6">
                <span className="font-semibold">
                  {payPeriod.confirmed_workweek_adoption?.available ? 'Confirmed workweek ready for this run:' : 'This run’s workweek needs attention:'}
                </span>{' '}{warning}
              </p>
              <div className="flex shrink-0 flex-wrap items-center gap-2">
                <Link
                  to="/pay-schedule-settings"
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex min-h-9 items-center justify-center rounded-full border border-warning-300 bg-white px-4 py-2 text-xs font-semibold text-warning-950 transition-colors hover:bg-warning-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-warning-400 focus-visible:ring-offset-2"
                >
                  Review settings
                </Link>
                {payPeriod.confirmed_workweek_adoption?.available && (
                  <Button
                    type="button"
                    size="sm"
                    onClick={() => void handleAdoptConfirmedWorkweek()}
                    disabled={adoptingConfirmedWorkweek}
                  >
                    {adoptingConfirmedWorkweek ? (
                      <><Loader2 className="mr-2 h-4 w-4 animate-spin" />Applying…</>
                    ) : 'Use confirmed workweek'}
                  </Button>
                )}
              </div>
            </div>
            {payPeriod.confirmed_workweek_adoption?.available && (
              <p className="mt-2 max-w-4xl text-xs leading-5 text-warning-800">
                A matching employer-confirmed workweek is available. Applying it keeps entered hours and does not alter completed runs.
                {payPeriod.calculated_at ? ' Because this run was already calculated, you will need to select Calculate Payroll again.' : ''}
              </p>
            )}
          </Alert>
        ))}
  </>);
}

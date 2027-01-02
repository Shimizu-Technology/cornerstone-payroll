import { clientApprovalRecordingGuidance, payrollClientCommitReason } from '@/lib/payrollClientCommitReason';
import { anyCorrectablePaycheck } from '@/lib/correctablePaycheck';

import { PayrollPreviewCard } from '@/components/payroll/PayrollPreviewCard';
import { needsSourceCoverageAcknowledgement } from '@/lib/payroll-source-coverage';

import { Link, useLocation } from 'react-router';
import { MoreHorizontal } from 'lucide-react';
import { useEffect, useRef } from 'react';
import { Button } from '@/components/ui/button';
import { BusyStatus } from '@/components/ui/busy-status';


import { payRunPath } from '@/lib/routes';
import { intakeMenuLabel } from '@/lib/importSources';

import type { PayRunSectionProps } from './usePayRunController';

type ProcessingProps = PayRunSectionProps<'processing'>;

function primaryFileForEmptyDraft({ isDraft, payPeriod, payrollItems, enabledIntakeAdapters }: ProcessingProps) {
  if (!isDraft || payrollItems.length > 0) return undefined;
  return enabledIntakeAdapters?.find(adapter => adapter.key === payPeriod.hours_sources?.primary.key);
}

function payrollFinancialReason(props: ProcessingProps) {
  if (props.savedImportReloadRequired) return 'Reload the saved payroll before continuing';
  if (props.correctionCalculationHeld) return 'Review retained source evidence and pay setup before continuing';
  if (props.isVoided) return 'This payroll is voided; review its corrections';
  if (props.financialActionsHeld) return 'Resolve the payroll hold before continuing';
}

function PayrollCalculateAction({ props, primary = false, compact = false, describedBy }: {
  props: ProcessingProps; primary?: boolean; compact?: boolean; describedBy?: string;
}) {
  const { payPeriod, isDraft, processing, processingAction, financialActionsHeld, hasManualHours, payrollItems, handleRunPayroll } = props;
  const calculating = processing && processingAction === 'calculate';
  const missingInputs = needsSourceCoverageAcknowledgement(payPeriod) && !hasManualHours;
  const reason = payrollFinancialReason(props) || (missingInputs
    ? 'Add source hours or enter manual hours before calculating. Missing time tracking coverage still requires acknowledgement.'
    : undefined);
  const employeeCount = payrollItems.filter(item => item.payroll_included !== false).length;
  const status = `${isDraft ? 'Calculating' : 'Recalculating'} payroll${employeeCount ? ` for ${employeeCount} ${employeeCount === 1 ? 'employee' : 'employees'}` : ''}… This can take a few seconds.`;
  const button = <Button variant={primary ? 'primary' : 'outline'} loading={calculating}
    loadingLabel={isDraft ? 'Calculating…' : 'Recalculating…'} onClick={() => void handleRunPayroll()}
    disabled={processing || financialActionsHeld || missingInputs} title={reason} aria-describedby={reason ? describedBy : undefined}>
    {isDraft ? 'Calculate Payroll' : 'Recalculate'}
  </Button>;

  if (compact && !(reason && describedBy)) return button;
  if (compact) return <div>{button}<p id={describedBy} className="mt-1 text-xs text-neutral-600">{reason}</p></div>;
  return <div>{button}<BusyStatus className="mt-1 max-w-xl" busy={calculating}>{status}</BusyStatus>
    {reason && describedBy && <p id={describedBy} className="mt-1 max-w-xl text-sm text-neutral-600">{reason}</p>}
  </div>;
}

export function PayRunProcessingActions(props: PayRunSectionProps<'processing'>) {
  const {
  canEditPayPeriod,
  canImportTimeTracking,
  canLinkAireRecord,
  companyId,
  enabledIntakeAdapters = [],
  handleUnapprove,
  hasLinkedAireRecord,
  hasPendingCalculationChanges,
  hasStagedWorksheetChanges,
  isApproved,
  isCalculated,
  isCommitted,
  isDraft,
  isVoided,
  openIntakeAdapter,
  openPayDateCorrection,
  payPeriod,
  payRunId,
  payrollItems,
  processing,
  processingAction,
  returnTo,
  savedImportReloadRequired,
  setAireRecordsOpen,
  setRefreshBaseSalary,
  setRefreshRecurring,
  setRefreshSetupOpen,
  setTimeTrackingAutoPreview,
  setTimeTrackingImportOpen,
} = props;
  const menu = useRef<HTMLDetailsElement>(null);
  useEffect(() => {
    const closeOutside = (event: PointerEvent) => { if (!menu.current?.contains(event.target as Node)) menu.current?.removeAttribute('open'); };
    document.addEventListener('pointerdown', closeOutside);
    return () => document.removeEventListener('pointerdown', closeOutside);
  }, []);
  const unapprove = () => {
    menu.current?.removeAttribute('open');
    menu.current?.querySelector('summary')?.focus();
    handleUnapprove();
  };
  const connectedPaused = payPeriod.time_tracking?.connected_payroll?.enabled === false;
  const needsHours = isDraft && canImportTimeTracking && needsSourceCoverageAcknowledgement(payPeriod);
  const primarySource = payPeriod.hours_sources?.primary.key;
  const primaryFile = primaryFileForEmptyDraft(props);
  const showConnectedInHeader = needsHours || (isDraft && primarySource === 'connected_app' && canImportTimeTracking && !payrollItems.length);
  const draftOrInProgress = !isCommitted && !isVoided;
  const menuIntakeAdapters = draftOrInProgress ? enabledIntakeAdapters.filter(adapter => adapter !== primaryFile) : [];
  const showMenuTimeImport = draftOrInProgress && canImportTimeTracking && !showConnectedInHeader;
  const showMenuRecalculate = draftOrInProgress && isCalculated && canEditPayPeriod;
  const showMenuRefresh = canEditPayPeriod && payrollItems.length > 0;
  const showMenuPayDate = isCommitted && !isVoided;
  const showMenuCorrections = isCommitted || isVoided || payPeriod.run_purpose === 'correction';
  const hasMenuActions = hasLinkedAireRecord || showMenuPayDate || showMenuRecalculate || menuIntakeAdapters.length > 0
    || showMenuTimeImport || showMenuRefresh || isApproved || showMenuCorrections;
  const recalculationIsNext = isCalculated &&
    (hasPendingCalculationChanges || (payPeriod.stale_calculation_employees?.length ?? 0) > 0);
  const recalculating = processing && processingAction === 'calculate';
  const openHours = () => { setTimeTrackingAutoPreview(false); setTimeTrackingImportOpen(true); };
  const route = (tab: 'work' | 'checks' | 'activity', hash = '') => `${payRunPath(companyId, payRunId, tab, { returnTo })}${hash}`;
  // Same conditions as "Fix one person’s pay" in PayRunCorrections: Correct is on employees' rows in Results.
  const fixesOnePerson = isCommitted && !isVoided && !!companyId && anyCorrectablePaycheck(payPeriod, payrollItems);
  const goToResults = () => {
    const target = document.getElementById('payroll-results');
    for (let parent = target; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
    target?.scrollIntoView?.({ block: 'start' }); target?.focus({ preventScroll: true });
  };
  return <section title={connectedPaused ? 'Connected payroll is paused' : undefined} className="flex w-full max-w-full flex-wrap items-start gap-2 sm:w-auto sm:max-w-md" aria-label="Payroll processing actions">
    <div className={recalculationIsNext ? 'contents' : 'contents [&_button]:min-w-0 [&_button]:flex-1 max-sm:[&_button]:min-w-fit'}>{isVoided
      ? <Link className="inline-flex min-h-11 items-center justify-center rounded-full bg-primary-700 px-4 text-sm font-semibold text-white" to={route('activity', '#payroll-corrections')}>Review corrections</Link>
      : <>
        {recalculationIsNext && <PayrollCalculateAction props={props} primary compact describedBy="payroll-header-recalculate-reason" />}
        <PayRunStepAction {...props} step={isDraft ? 'hours' : isCalculated || isCommitted ? 'results' : 'commit'} header secondary={recalculationIsNext} />
      </>}</div>
    {fixesOnePerson && <Link className="inline-flex min-h-11 items-center px-1 text-sm font-semibold text-primary-800 underline" to={route('work', '#payroll-results')} onClick={goToResults}>Fix one person’s pay</Link>}
    {isCalculated && <BusyStatus className={recalculating ? 'order-last w-full' : 'sr-only'} busy={recalculating}>Recalculating payroll… This can take a few seconds.</BusyStatus>}
    {isApproved && payPeriod.payroll_review?.status === 'changes_requested' && <Button variant="outline" disabled={processing || savedImportReloadRequired} loading={processing && processingAction === 'unapprove'} loadingLabel="Unapproving…" onClick={() => void handleUnapprove(payPeriod.payroll_review?.id)}>Unapprove to make changes</Button>}
    {isApproved && <BusyStatus className="order-last w-full" busy={processing && processingAction === 'unapprove'}>Unapproving payroll…</BusyStatus>}
    <div className="flex min-w-0 max-w-full items-start gap-2 max-sm:grow max-sm:justify-end">
    <PayrollPreviewCard key={payPeriod.id} payPeriod={payPeriod} compact onDownloaded={props.onPreviewDownloaded} />
    {hasMenuActions && <details ref={menu} className="relative shrink-0" onKeyDown={event => { if (event.key === 'Escape') { event.preventDefault(); menu.current?.removeAttribute('open'); menu.current?.querySelector('summary')?.focus(); } }}>
      <summary aria-label="More payroll actions" className="flex min-h-11 min-w-11 cursor-pointer list-none items-center justify-center rounded-full border border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50 focus-visible:outline-2 focus-visible:outline-primary-700 [&::-webkit-details-marker]:hidden"><MoreHorizontal className="h-5 w-5" aria-hidden="true" /></summary>
      <div className="absolute right-0 top-full z-30 mt-2 flex max-h-[70vh] w-72 max-w-[calc(100vw-2rem)] flex-col items-stretch gap-2 overflow-y-auto rounded-xl border border-neutral-200 bg-white p-3 shadow-lg" onClick={event => { if ((event.target as HTMLElement).closest('button:not(:disabled), a') && !(event.target as HTMLElement).closest('[data-payroll-unapprove]')) { menu.current?.removeAttribute('open'); menu.current?.querySelector('summary')?.focus(); } }}>
        {hasLinkedAireRecord && <Button variant="outline" onClick={() => setAireRecordsOpen(true)}>View linked time record</Button>}
        {showMenuPayDate && <>
          {canLinkAireRecord && !hasLinkedAireRecord && <Button variant="outline" onClick={openHours}>Link time tracking record</Button>}
          <Button variant="outline" onClick={openPayDateCorrection}>Correct pay date</Button>
        </>}
          {showMenuRecalculate && <PayrollCalculateAction props={props} compact describedBy="payroll-menu-recalculate-reason" />}
          {menuIntakeAdapters.map((adapter) => (
            <Button key={adapter.key} variant="outline" onClick={() => openIntakeAdapter(adapter.key)}
              aria-description={payPeriod.hours_sources ? (payPeriod.hours_sources.primary.key === adapter.key ? 'Primary hours source' : 'Secondary hours source') : undefined}>
              {intakeMenuLabel(adapter)}{payPeriod.hours_sources && (
                <span aria-hidden="true" className="ml-auto text-xs text-neutral-600">{payPeriod.hours_sources.primary.key === adapter.key ? 'Primary' : 'Secondary'}</span>
              )}
            </Button>
          ))}
          {showMenuTimeImport && <Button variant="outline" disabled={connectedPaused} onClick={openHours}
            aria-description={payPeriod.hours_sources ? (payPeriod.hours_sources.primary.key === 'connected_app' ? 'Primary hours source' : 'Secondary hours source') : undefined}>
            Import time tracking{payPeriod.hours_sources && (
              <span aria-hidden="true" className="ml-auto text-xs text-neutral-600">{payPeriod.hours_sources.primary.key === 'connected_app' ? 'Primary' : 'Secondary'}</span>
            )}
          </Button>}
        {showMenuRefresh && <div>
          <Button className="w-full" variant="outline" disabled={processing || savedImportReloadRequired || hasStagedWorksheetChanges} title={hasStagedWorksheetChanges ? 'Calculate your worksheet edits first so they are saved.' : undefined} onClick={() => { setRefreshRecurring(payPeriod.includes_recurring_items); setRefreshBaseSalary(payPeriod.includes_base_salary); setRefreshSetupOpen(true); }}>Refresh current setup</Button>
          {hasStagedWorksheetChanges && <p className="mt-1 text-xs text-neutral-600">Calculate your worksheet edits first, then refresh current setup.</p>}
        </div>}
        {isApproved && <Button data-payroll-unapprove variant="outline" loading={processing && processingAction === 'unapprove'} loadingLabel="Unapproving…" onClick={() => void unapprove()} disabled={processing || savedImportReloadRequired}>Roll back approval</Button>}
        {showMenuCorrections && <Link className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 px-4 text-sm font-semibold text-neutral-700" to={route('activity', '#payroll-corrections')}>Payroll corrections</Link>}
      </div>
    </details>}
    </div>
    {isApproved && payPeriod.run_purpose === 'regular' && !!payPeriod.excluded_employee_ids?.length && <div className="order-2 flex w-full flex-wrap items-center gap-2 text-sm text-neutral-600"><p>{payPeriod.excluded_employee_ids.length} removed from this run. Unapprove to add someone back.</p><Button variant="outline" disabled={processing || savedImportReloadRequired} loading={processing && processingAction === 'unapprove'} loadingLabel="Unapproving…" onClick={() => void handleUnapprove()}>Unapprove to add someone back</Button></div>}
  </section>;
}

export function PayRunStepAction({ step, header = false, secondary = false, ...props }: ProcessingProps & { step: 'hours' | 'results' | 'commit'; header?: boolean; secondary?: boolean }) {
  const { payPeriod, isDraft, isCalculated, isApproved, isCommitted, processing, processingAction, financialActionsHeld, savedImportReloadRequired, calculationFailures, payrollItems, hasPendingCalculationChanges, standaloneLoanConflicts, handleApprove, setCommitPeriodId, canImportTimeTracking, setTimeTrackingAutoPreview, setTimeTrackingImportOpen } = props;
  // On the Paychecks tab, a button to the Paychecks tab is one more thing to read.
  const onChecksTab = useLocation().pathname.endsWith('/checks');
  const approving = processing && processingAction === 'approve';
  const committing = processing && processingAction === 'commit';
  const needsHours = isDraft && canImportTimeTracking && needsSourceCoverageAcknowledgement(payPeriod);
  const variant = header && !secondary ? 'primary' : 'outline';
  const staleCalculation = (payPeriod.stale_calculation_employees?.length ?? 0) > 0;
  const staleReason = staleCalculation ? 'Recalculate payroll with the updated employee details' : undefined;
  const financialReason = payrollFinancialReason(props);
  const reason = financialReason || staleReason || (calculationFailures.length ? 'Resolve the employee calculation errors and calculate again before approval' : !payrollItems.length ? 'Enter pay for at least one employee before approval'
    : standaloneLoanConflicts.length ? 'Clear the standalone one-time deduction and use the linked loan repayment, then recalculate'
    : hasPendingCalculationChanges ? 'Recalculate the staged payroll changes before approval' : undefined);
  const expectedReason = payPeriod.ineligible_workers?.length ? 'Resolve ineligible workers: ' + payPeriod.ineligible_workers.map(worker => worker.reason).join('; ') : payPeriod.expected_entries?.outstanding.length ? `${payPeriod.expected_entries.outstanding.length === 1 ? '1 entry is' : `${payPeriod.expected_entries.outstanding.length} entries are`} still to settle: ` + payPeriod.expected_entries.outstanding.join('; ') : undefined;
  const approvalReason = expectedReason || reason;
  const clientCommitReason = payrollClientCommitReason(payPeriod);
  // Approving also sends the preview when the client must approve it.
  const sendsToClient = payPeriod.client_payroll_approval_required === true;
  const recordingGuidance = !payPeriod.payroll_review ? clientApprovalRecordingGuidance(payPeriod, false) : undefined;
  const commitReason = props.sourceHold || expectedReason || financialReason || clientCommitReason || staleReason || (payPeriod.parallel_run ? 'Parallel comparison · cannot commit.' : !isApproved ? 'Approve the reviewed payroll before commitment.' : undefined);
  const fixTarget = props.sourceHold && step === 'commit' ? ['payroll-source-freshness', 'Review time check']
    : expectedReason
    ? payPeriod.ineligible_workers?.length ? ['payroll-ineligible-workers', 'Review ineligible workers'] : ['expected-payroll-entries', 'Settle what’s missing']
    : financialReason ? savedImportReloadRequired ? ['payroll-feedback', 'Review saved payroll'] : ['payroll-blockers', 'Review payroll requirements']
    : clientCommitReason && step === 'commit' ? ['payroll-client-review', 'See the client approval status']
    : calculationFailures.length ? ['payroll-feedback', 'Review payroll errors']
    : standaloneLoanConflicts.length ? ['payroll-loan-inputs', 'Review loan inputs']
    : staleCalculation ? ['payroll-stale-calculation', 'Review changed employee details']
    : hasPendingCalculationChanges || !payrollItems.length ? ['payroll-hours-and-pay', 'Review hours and pay']
    : step === 'commit' && !isApproved && !payPeriod.parallel_run ? ['payroll-results', 'Review and approve payroll']
    : ['payroll-blockers', 'Review payroll requirements'];
  const visibleReason = (message: string, kind: 'approval' | 'commit') => <p id={`${header ? 'header-' : ''}${kind}-required-reason`} className={`${header ? 'order-1 w-full' : 'mt-1'} break-words text-sm font-normal text-neutral-600`}>
    {message}{kind === 'commit' && recordingGuidance && !props.sourceHold && message === clientCommitReason ? ` ${recordingGuidance}` : ''}{' '}{!processing && <Link className="ml-1 font-semibold text-primary-700 underline" to={`${payRunPath(props.companyId, payPeriod.id, 'work', { returnTo: props.returnTo })}#${fixTarget[0]}`} onClick={() => {
      const target = document.getElementById(fixTarget[0]);
      for (let parent = target; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
      target?.scrollIntoView?.({ block: 'start' }); target?.focus({ preventScroll: true });
    }}>{fixTarget[1]}</Link>}
  </p>;
  const primarySource = payPeriod.hours_sources?.primary.key;
  const primaryFile = header ? primaryFileForEmptyDraft(props) : undefined;
  const reviewPrimaryConnection = isDraft && primarySource === 'connected_app' && canImportTimeTracking && !payrollItems.length;
  const reviewConnection = (header || !primarySource) && (needsHours || reviewPrimaryConnection);
  if (step === 'hours') return <div className="flex flex-wrap items-start gap-2">
    {primaryFile && <Button variant={variant} aria-description="Primary hours source"
      disabled={processing || savedImportReloadRequired} onClick={() => props.openIntakeAdapter(primaryFile.key)}>
      {intakeMenuLabel(primaryFile)}
    </Button>}
    {reviewConnection && <Button variant={!primarySource || primarySource === 'connected_app' ? variant : 'outline'} onClick={() => { setTimeTrackingAutoPreview(false); setTimeTrackingImportOpen(true); }} disabled={processing || savedImportReloadRequired || payPeriod.time_tracking?.connected_payroll?.enabled === false} title={payPeriod.time_tracking?.connected_payroll?.enabled === false ? 'Connected payroll is paused' : undefined}>{needsHours ? 'Review & add hours' : 'Import time tracking'}
      {primarySource && primarySource !== 'connected_app' && <span className="ml-1 text-xs">Secondary</span>}
    </Button>}
    {payPeriod.time_tracking?.connected_payroll?.enabled === false && <p role="status" className="text-sm">Connected payroll is paused. You can enter manual hours and calculate payroll.</p>}
    {(!header || !reviewConnection || (primarySource && primarySource !== 'connected_app')) && (isDraft || isCalculated) && <PayrollCalculateAction props={props} primary={header && !primaryFile && !reviewPrimaryConnection && (!needsHours || Boolean(primarySource && primarySource !== 'connected_app'))} describedBy={header ? undefined : 'hours-required-reason'} />}
  </div>;
  // The header already has Paychecks, and says why Approve has to wait.
  if (step === 'results' && !header && (isCommitted || (isCalculated && approvalReason))) return null;
  if (step === 'results') return isCalculated ? <div className={header ? 'contents' : undefined}><Button variant={variant} loading={approving} loadingLabel={sendsToClient ? 'Approving and sending…' : 'Approving…'} onClick={handleApprove} disabled={processing || financialActionsHeld || !!standaloneLoanConflicts.length || !!approvalReason} title={approvalReason} aria-describedby={approvalReason ? `${header ? 'header-' : ''}approval-required-reason` : undefined}>{sendsToClient ? 'Approve and send to client' : 'Approve'}</Button><BusyStatus className={header ? 'order-last w-full' : 'mt-1'} busy={approving}>{sendsToClient ? 'Approving payroll and sending it to the client…' : 'Approving payroll…'}</BusyStatus>{approvalReason && visibleReason(approvalReason, 'approval')}</div> : isCommitted ? header && onChecksTab ? null : <Link className={`inline-flex min-h-11 items-center justify-center rounded-full px-4 text-sm font-semibold ${header ? 'bg-primary-700 text-white' : 'border border-neutral-300 text-neutral-700 hover:bg-neutral-50'}`} to={payRunPath(props.companyId, payPeriod.id, 'checks', { returnTo: props.returnTo })}>Paychecks</Link> : isDraft ? <Button disabled variant="outline" title="Calculate payroll before reviewing employee results">Review results</Button> : null;
  const commitUnavailable = !!props.sourceHold || !!clientCommitReason || !!expectedReason || !isApproved
    || financialActionsHeld || payPeriod.parallel_run || props.isVoided || staleCalculation;
  const showCommitHelp = header && !isCommitted && !commitUnavailable && !commitReason;
  const commitHelpId = 'header-commit-help';
  const commitDescription = showCommitHelp ? commitHelpId
    : commitReason && !isCommitted ? `${header ? 'header-' : ''}commit-required-reason` : undefined;
  return (
    <div className={header ? 'contents' : undefined}>
      <div className={header ? 'min-w-0 grow' : undefined}>
        <Button className={header ? 'w-full' : undefined} variant={variant} loading={committing} loadingLabel="Committing…"
          onClick={() => setCommitPeriodId(payPeriod.id)}
          disabled={processing || commitUnavailable}
          title={commitReason} aria-describedby={commitDescription}>Commit</Button>
        {showCommitHelp && <p id={commitHelpId} className="mt-1 text-sm text-neutral-600">Commit locks this payroll in.</p>}
      </div>
      <BusyStatus className={header ? 'order-last w-full' : 'mt-1'} busy={committing}>Committing payroll…</BusyStatus>
      {commitReason && !isCommitted && visibleReason(commitReason, 'commit')}
    </div>
  );
}

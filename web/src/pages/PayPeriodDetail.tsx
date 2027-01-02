import { PayRunWageWarnings } from './pay-periods/pay-run/PayRunWageWarnings';
import { PayRunSourceFreshness } from './pay-periods/pay-run/PayRunSourceFreshness';
import { PayRunSupplementalWithholding } from './pay-periods/pay-run/PayRunSupplementalWithholding';
import { PayrollCommitReceiptCard } from '@/components/payroll/PayrollCommitReceiptCard';
import { PayRunCloseoutChecklist } from '@/components/payroll/PayRunCloseoutChecklist';
import { canWriteCompany } from '@/lib/company-write-access';
import { PayrollOverrideActions } from './pay-periods/pay-run/PayrollOverrideActions';
import { UnsavedPayrollChangesGuard } from '@/components/routing/UnsavedPayrollChangesGuard';
import { Link, useLocation, useNavigate } from 'react-router';
import { lazy, Suspense, useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { payRunPath } from '@/lib/routes';
import { exclusionCountMessages, payRunExclusionCounts, payRunUnclassifiedExclusionCount } from '@/lib/time-tracking-exclusions';
import { needsSourceCoverageAcknowledgement } from '@/lib/payroll-source-coverage';
import { PayRunRecordHeader } from './pay-periods/pay-run/PayRunRecordHeader';
import { usePayRunController } from './pay-periods/pay-run/usePayRunController';
import type { PayPeriodDetailProps } from './pay-periods/pay-run/payRunSupport';
import { applySavedPayPeriodMetadata } from './pay-periods/pay-run/payRunSupport';
import { PayRunSteps } from './pay-periods/pay-run/PayRunWorkflowSteps';
import { payRunNextStep } from './pay-periods/pay-run/payRunWorkflow';
import { hasOpenChangeRequest, staffClientApprovalStatus } from '@/lib/payrollClientCommitReason';
import { SourceCoverageDialog } from './pay-periods/pay-run/SourceCoverageDialog';
import { HighHoursDialog } from '@/components/payroll/HighHoursDialog';
import { PayRunReviewDialogs } from './pay-periods/pay-run/PayRunReviewDialogs';
import { PayRunSummary } from './pay-periods/pay-run/PayRunSummary';
import { PayRunProcessingActions } from './pay-periods/pay-run/PayRunProcessingActions';
import { RefreshSetupDialog } from './pay-periods/pay-run/RefreshSetupDialog';
import { WorksheetDraftGuardDialog } from './pay-periods/pay-run/WorksheetDraftControls';
import { PayRunDialogs } from './pay-periods/pay-run/PayRunDialogs';
import { payRunErrorHasDetail } from './pay-periods/pay-run/payRunFeedbackDetail';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import type { PayRunWorkspaceTab } from '@/lib/routes';
import { paymentHoldOn } from '@/lib/payrollSourceHold';
import type { PayrollSourceFreshness } from '@/types';

// Checks, Reports and Activity load their code and data the first time they are opened.
const PayRunMetadata = lazy(() => import('./pay-periods/pay-run/PayRunMetadata').then((module) => ({ default: module.PayRunMetadata })));
const PayRunLiabilities = lazy(() => import('./pay-periods/pay-run/PayRunLiabilities').then((module) => ({ default: module.PayRunLiabilities })));
const PayRunLinkedCorrections = lazy(() => import('./pay-periods/pay-run/PayRunLinkedCorrections').then((module) => ({ default: module.PayRunLinkedCorrections })));
const PayRunChecks = lazy(() => import('./pay-periods/pay-run/PayRunChecks').then((module) => ({ default: module.PayRunChecks })));
const PayRunSupportingDetails = lazy(() => import('./pay-periods/pay-run/PayRunSupportingDetails').then((module) => ({ default: module.PayRunSupportingDetails })));
const PayRunNonEmployeeChecks = lazy(() => import('./pay-periods/pay-run/PayRunNonEmployeeChecks').then((module) => ({ default: module.PayRunNonEmployeeChecks })));
const PayRunCheckPrintDialog = lazy(() => import('./pay-periods/pay-run/PayRunCheckPrintDialog').then((module) => ({ default: module.PayRunCheckPrintDialog })));
const PayRunReports = lazy(() => import('./pay-periods/pay-run/PayRunReports').then((module) => ({ default: module.PayRunReports })));
const PayRunTimecardHistory = lazy(() => import('./pay-periods/pay-run/PayRunTimecardHistory').then((module) => ({ default: module.PayRunTimecardHistory })));
const PayRunCorrections = lazy(() => import('./pay-periods/pay-run/PayRunCorrections').then((module) => ({ default: module.PayRunCorrections })));

function DeferredTab({ opened, label, children }: { opened: boolean; label: string; children: ReactNode }) {
  return opened ? <Suspense fallback={<WorkspaceLoader label={label} minHeightClassName="min-h-[12rem]" />}>{children}</Suspense> : null;
}

export function PayPeriodDetail(props: PayPeriodDetailProps) {
  const activeTab = props.activeTab ?? 'work';
  // A tab stays mounted once opened so returning to it keeps its state.
  const [openedTabs, setOpenedTabs] = useState<ReadonlySet<PayRunWorkspaceTab>>(() => new Set([activeTab]));
  if (!openedTabs.has(activeTab)) setOpenedTabs(new Set([...openedTabs, activeTab]));
  // The Payroll and Checks time-check panels reload together when either
  // records a plan, and when the user switches tabs (p2.10).
  const [freshnessKey, setFreshnessKey] = useState(0);
  const [releaseRefreshKey, setReleaseRefreshKey] = useState(0);
  const refreshPaymentList = useCallback(() => setReleaseRefreshKey((key) => key + 1), []);
  // The last time check of this committed payroll, so Replace check can say
  // payment is on hold before anyone starts.
  const [releaseCheck, setReleaseCheck] = useState<{ payRunId: number; freshness: PayrollSourceFreshness } | null>(null);
  const shownPayRunId = useRef(0);
  const keepReleaseCheck = useCallback((freshness: PayrollSourceFreshness) => setReleaseCheck({ payRunId: shownPayRunId.current, freshness }), []);
  const freshnessTab = useRef(activeTab);
  useEffect(() => {
    if (freshnessTab.current === activeTab) return;
    freshnessTab.current = activeTab;
    setFreshnessKey((key) => key + 1);
  }, [activeTab]);
  const opened = (tab: PayRunWorkspaceTab) => openedTabs.has(tab);
  const state = usePayRunController({ ...props, loadsNonEmployeeChecks: !opened('checks') });
  const shownPayPeriod = state.status === 'ready' ? state.sections.processing.payPeriod : null;
  shownPayRunId.current = shownPayPeriod?.id ?? 0;
  const releaseFreshness = shownPayPeriod?.status === 'committed' && releaseCheck?.payRunId === shownPayPeriod.id ? releaseCheck.freshness : null;
  const paymentHold = shownPayPeriod?.correction_status !== 'voided' && paymentHoldOn(releaseFreshness);
  // With the hold rule on, check again as Replace check opens: the hold can
  // have started or cleared since this page loaded.
  const replacingId = state.status === 'ready' ? state.sections.dialogs.replacingItem?.id : undefined;
  const holdRuleOn = releaseFreshness?.hold_rule === 'on';
  useEffect(() => {
    if (replacingId && holdRuleOn) setFreshnessKey((key) => key + 1);
  }, [replacingId, holdRuleOn]);
  const { activeCompany } = useCompany();
  const auth = useOptionalAuth();
  const location = useLocation();
  const navigate = useNavigate();
  const feedbackRoute = state.status === 'ready' ? payRunPath(state.sections.processing.companyId, state.sections.processing.payPeriod.id, 'work', { returnTo: state.sections.processing.returnTo }) : null;
  const feedback = state.status === 'ready' ? state.sections.feedback : null;
  const detailedError = feedback?.error && payRunErrorHasDetail(feedback) ? feedback.error : null;
  const hasFeedback = Boolean(feedback && (detailedError || feedback.calendarRefreshError || feedback.worksheetRefreshWarning || feedback.savedImportReloadRequired || feedback.calculationFailures.length));
  const failureOutcome = feedback?.calculationFailures.length ? JSON.stringify(feedback.calculationFailures) : null;
  const feedbackOutcome = useMemo(() => [
    detailedError ? `${feedback?.errorFeedbackAttempt}:${detailedError}` : null,
    feedback?.calendarRefreshError || null,
    feedback?.worksheetRefreshWarning || null,
    feedback?.savedImportReloadRequired ? 'saved-import-reload' : null,
    failureOutcome,
  ] as const, [detailedError, feedback?.errorFeedbackAttempt, feedback?.calendarRefreshError, feedback?.worksheetRefreshWarning, feedback?.savedImportReloadRequired, failureOutcome]);
  const lastFeedback = useRef<{ route: string; outcome: typeof feedbackOutcome } | null>(null);
  const feedbackFocusPending = useRef(false);
  useEffect(() => {
    if (!feedbackRoute) { lastFeedback.current = null; feedbackFocusPending.current = false; return; }
    const previous = lastFeedback.current;
    // Only newly published feedback is an outcome. Retained notices, tab changes
    // and clearing a different message must not redirect or steal focus.
    const newOutcome = feedbackOutcome.some((value, index) => value !== null
      && (previous?.route !== feedbackRoute || previous.outcome[index] !== value));
    lastFeedback.current = { route: feedbackRoute, outcome: feedbackOutcome };
    if (!hasFeedback) { feedbackFocusPending.current = false; return; }
    if (newOutcome) feedbackFocusPending.current = true;
    if (activeTab !== 'work') {
      if (newOutcome) void navigate(feedbackRoute);
      return;
    }
    if (!feedbackFocusPending.current) return;
    // A fast API rejection can arrive before the confirmation dialog finishes
    // closing. Let its focus restoration finish before focusing the feedback.
    const observer = new MutationObserver(focusFeedback);
    function focusFeedback(): void {
      if (document.querySelector('[role="dialog"]')) return;
      const target = document.getElementById('payroll-feedback');
      if (!target) return;
      for (let parent = target.parentElement; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
      target.scrollIntoView?.({ block: 'nearest' });
      target.focus({ preventScroll: true });
      feedbackFocusPending.current = false;
      observer.disconnect();
    }
    observer.observe(document.body, { childList: true, subtree: true });
    focusFeedback();
    return () => observer.disconnect();
  }, [activeTab, feedbackRoute, feedbackOutcome, hasFeedback, navigate]);
  useEffect(() => {
    if (!location.hash || state.status !== 'ready') return;
    let fragment: string;
    try { fragment = decodeURIComponent(location.hash.slice(1)); } catch { return; }
    const target = document.getElementById(fragment);
    for (let parent = target?.parentElement; parent; parent = parent.parentElement) { if (parent instanceof HTMLDetailsElement) parent.open = true; }
    if (target instanceof HTMLDetailsElement) target.open = true;
    target?.scrollIntoView?.({ block: 'start' });
    target?.focus({ preventScroll: true });
    // Lazy panels above the target can still be loading and push it down, so
    // keep it aligned until they settle or the user starts scrolling.
    const section = target?.closest('section');
    if (!target || !section || typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(() => target.scrollIntoView?.({ block: 'start' }));
    const stop = () => observer.disconnect();
    observer.observe(section);
    const timer = window.setTimeout(stop, 3000);
    const userEvents = ['wheel', 'touchmove', 'keydown', 'pointerdown'] as const;
    userEvents.forEach((type) => window.addEventListener(type, stop, { passive: true, once: true }));
    return () => {
      window.clearTimeout(timer);
      stop();
      userEvents.forEach((type) => window.removeEventListener(type, stop));
    };
  }, [activeTab, location.hash, state.status]);
  if (state.status !== 'ready') return state.fallback;
  const sections = state.sections;
  const { payPeriod, companyId, returnTo } = sections.processing;
  const route = (tab: 'work' | 'checks' | 'reports' | 'activity', hash = '') => `${payRunPath(companyId, payPeriod.id, tab, { returnTo })}${hash}`;
  const exclusions = exclusionCountMessages(payRunExclusionCounts(payPeriod.time_tracking));
  const unclassifiedExclusions = payRunUnclassifiedExclusionCount(payPeriod.time_tracking);
  // Once approved, missing time tracking hours can't be added without
  // unapproving, so the approved next step leads.
  const coverageNote = payPeriod.status !== 'approved' && needsSourceCoverageAcknowledgement(payPeriod);
  const nextStep = coverageNote ? { text: 'Time tracking hours have not been added', hash: '#time-tracking-sync' } : payRunNextStep(payPeriod.status, sections.processing.sourceHold, payPeriod.client_payroll_approval_required === true);
  const clientApproval = staffClientApprovalStatus(payPeriod);
  const clientApprovalPending = clientApproval && payPeriod.correction_status !== 'voided' &&
    (hasOpenChangeRequest(payPeriod.payroll_review) ||
      !(payPeriod.payroll_review?.status === 'approved' && payPeriod.payroll_review.published_at));
  const preparedChecks = sections.processing.payrollItems.filter(item => !item.voided && item.effective_payment_delivery_method !== 'direct_deposit' && Number(item.net_pay) > 0 && ['prepared', 'printed'].includes(item.check_status || '')).length;
  const attention = [
    ...(payPeriod.intake_stale_at ? [{ text: 'Source changed · review required', href: route('work', '#payroll-blockers') }] : []),
    ...(payPeriod.stale_calculation_employees?.length ? [{ text: 'Recalculate required · employee details changed', href: route('work', '#payroll-stale-calculation') }] : []),
    ...(payPeriod.unverified_employee_changes?.length && payPeriod.status !== 'committed' && payPeriod.correction_status !== 'voided' ? [{ text: `Changed since last payroll, not verified (${payPeriod.unverified_employee_changes.length})`, href: route('work', '#payroll-unverified-changes') }] : []),
    ...(sections.feedback.savedImportReloadRequired ? [{ text: 'Reload the saved payroll before processing', href: route('work', '#payroll-feedback') }] : []),
    ...(sections.summary.hasCorrectionPayBasisHold ? [{ text: 'Review retained correction pay setup', href: route('work', '#pay-basis-hold') }] : []),
    ...(payPeriod.correction_status === 'voided' ? [{ text: 'Review voided payroll and correction history', href: route('activity', '#payroll-corrections') }] : []),
    ...(sections.processing.hasPendingCalculationChanges ? [{ text: 'Recalculate to include your changes', href: route('work', '#payroll-blockers') }] : []),
    ...(sections.feedback.calculationFailures.length ? [{ text: `${sections.feedback.calculationFailures.length} calculation error${sections.feedback.calculationFailures.length === 1 ? '' : 's'}`, href: route('work', '#payroll-calculation-issues') }] : []),
    ...(exclusions.action ? [{ text: exclusions.action, href: route('work', '#time-tracking-sync') }] : []),
    ...(unclassifiedExclusions ? [{ text: 'Review entries outside this payroll', href: route('work', '#time-tracking-sync') }] : []),
    ...(payPeriod.status === 'committed' && payPeriod.correction_status !== 'voided' ? [{ text: preparedChecks ? `${preparedChecks} check${preparedChecks === 1 ? '' : 's'} prepared, not issued` : 'Review check preparation and payment delivery', href: route('checks') }] : []),
    ...(payPeriod.parallel_run ? [{ text: 'Parallel comparison · cannot commit', href: route('activity') }] : []),
  ];
  if (!attention.length && (!clientApprovalPending || sections.processing.sourceHold)) {
    attention.push({
      text: clientApproval && !sections.processing.sourceHold ? 'Commit when you’re ready' : nextStep.text,
      href: route('work', nextStep.hash),
    });
  }
  if (clientApprovalPending) {
    attention.push({ text: 'See the client approval status', href: route('work', '#payroll-commit') });
  }
  const canApproveLateCorrection = auth?.hasCapability('approve_late_time_correction') === true && !!activeCompany &&
    activeCompany.id === payPeriod.company_id && canWriteCompany(activeCompany);
  // W-F: only an Organization Admin says which time a committed payroll already paid.
  const canConfirmTime = auth?.hasCapability('confirm_payroll_time_source') === true && !!activeCompany &&
    activeCompany.id === payPeriod.company_id && canWriteCompany(activeCompany);
  const onFreshnessChanged = () => {
    setFreshnessKey((key) => key + 1);
    refreshPaymentList();
    void sections.corrections.loadPayPeriod(payPeriod.id, true, true);
  };
  const paymentListRefreshToken = sections.checks.checkPrintRefreshToken + releaseRefreshKey;
  return <div>
    <UnsavedPayrollChangesGuard dirty={(sections.processing.isDraft || sections.processing.isCalculated) && sections.hours.hasUnsavedWorksheetChanges} />
    <WorksheetDraftGuardDialog {...sections.worksheetDraftGuard} />
    <SourceCoverageDialog {...sections.coverage} />
    <HighHoursDialog {...sections.highHours} />
    <PayRunReviewDialogs {...sections.reviewDialogs} />
    <RefreshSetupDialog {...sections.refreshDialog} />
    <PayRunRecordHeader payRun={payPeriod} client={activeCompany?.name} returnTo={returnTo}
      attention={attention.map((item, index) => <span key={item.text}>{index > 0 && ' · '}<Link className="underline decoration-neutral-300 underline-offset-4 hover:text-primary-800" to={item.href}>{item.text}</Link></span>)}
      information={exclusions.information.join(' · ')}
      actions={<PayRunProcessingActions {...sections.processing} />} totals={<PayRunSummary {...sections.summary} />} />
    {activeTab === 'work' && companyId && <PayrollOverrideActions key={`review-${payPeriod.id}`} companyId={companyId} periodId={payPeriod.id}
      reviewId={payPeriod.rollback_review_id} onReviewComplete={() => void sections.corrections.loadPayPeriod(payPeriod.id, true, true)} />}
    {props.navigation}
    <h2 className="sr-only">{activeTab === 'checks' ? 'Paychecks' : activeTab === 'reports' ? 'Reports' : activeTab === 'activity' ? 'Activity' : 'Payroll'}</h2>
    <div className="min-h-[24rem] space-y-4 p-4 sm:p-6 lg:px-8">
      <section hidden={activeTab !== 'work'} aria-label="Payroll workspace" className="space-y-6">
        {sections.processing.isCalculated && sections.processing.payrollItems.length === 0 && <div role="status" className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900"><p className="font-semibold">This run has no saved pay</p><p>Open Hours and use Enter pay to re-enter each employee’s hours and adjustments from your source records, then calculate payroll. Recalculating alone cannot restore missing hours.</p></div>}
        <PayRunWageWarnings payPeriod={payPeriod} canReview={auth?.hasCapability('payroll_operations') === true && !!activeCompany && activeCompany.id === payPeriod.company_id && canWriteCompany(activeCompany)}
          onEditPaycheck={sections.results.isCalculated && auth?.hasCapability('payroll_operations') === true && !!activeCompany && activeCompany.id === payPeriod.company_id && canWriteCompany(activeCompany)
            ? (itemId) => { const item = sections.results.payrollItems.find((candidate) => candidate.id === itemId); if (item) sections.results.setEditingItem(item); }
            : undefined} />
        {payPeriod.status !== 'draft' && <PayRunSourceFreshness key={`${payPeriod.id}:${payPeriod.status}`} payPeriod={payPeriod} placement="work"
          onFreshness={payPeriod.status === 'committed' ? keepReleaseCheck : sections.processing.setSourceFreshness} canApprovePlan={canApproveLateCorrection} canConfirmTime={canConfirmTime}
          refreshKey={freshnessKey} onChanged={onFreshnessChanged} />}
        <PayRunSupplementalWithholding key={payPeriod.id}
          payPeriod={payPeriod} canEdit={auth?.hasCapability('payroll_operations') === true && !!activeCompany && activeCompany.id === payPeriod.company_id && canWriteCompany(activeCompany)}
          onChanged={(saved) => {
            // The run is back in draft even if the reload below fails.
            if (saved) sections.corrections.setPayPeriod(previous => applySavedPayPeriodMetadata(previous, saved));
            return sections.corrections.loadPayPeriod(payPeriod.id, true, true);
          }} />
        <PayRunSteps sections={sections} />
        {payPeriod.status === 'committed' && (
          <PayrollCommitReceiptCard
            audience="staff"
            companyId={companyId}
            payPeriodId={payPeriod.id}
            status={payPeriod.status}
            correctionStatus={payPeriod.correction_status}
            voidedAt={payPeriod.voided_at}
          />
        )}
        {/* Committed runs, and runs reopened or voided after a commit, keep their close-out items (open ones cancelled). */}
        {companyId && (payPeriod.status === 'committed' || payPeriod.correction_status === 'voided' || payPeriod.lifecycle?.committed) && (
          <PayRunCloseoutChecklist key={`${payPeriod.id}:${payPeriod.status}:${payPeriod.correction_status ?? ''}`} companyId={companyId}
            payPeriodId={payPeriod.id} voided={payPeriod.correction_status === 'voided'} />
        )}
        {payPeriod.status === 'committed' && <p className="text-sm text-neutral-700">Check preparation, tax checks, payment holds and manual reconciliation: <Link className="font-semibold text-primary-700 underline" to={route('checks')}>Paychecks</Link></p>}
        {payPeriod.status !== 'draft' && <p className="text-sm text-neutral-700">Payroll reports, final record, sign-off and liabilities: <Link className="font-semibold text-primary-700 underline" to={route('reports')}>Reports</Link></p>}
        {(payPeriod.notes || payPeriod.correction_status || payPeriod.run_purpose === 'correction') && <p className="text-sm text-neutral-700">Run notes, history and corrections: <Link className="font-semibold text-primary-700 underline" to={route('activity')}>Activity</Link></p>}
      </section>
      <section hidden={activeTab !== 'checks'} aria-label="Paychecks workspace" className="space-y-6">
        <DeferredTab opened={opened('checks')} label="Loading checks and payments">
          <PayRunSourceFreshness payPeriod={payPeriod} placement="release" canApprovePlan={canApproveLateCorrection} canConfirmTime={canConfirmTime}
            refreshKey={freshnessKey} watchRelease={activeTab === 'checks'} onReleaseChanged={refreshPaymentList} onChanged={onFreshnessChanged} />
          {props.checksContent?.({ refreshToken: paymentListRefreshToken, searchTerm: sections.checks.searchTerm, onChecksLoaded: sections.nonEmployeeChecks.handleNonEmployeeChecksLoaded }) ?? <><PayRunChecks {...sections.checks} checkPrintRefreshToken={paymentListRefreshToken} /><PayRunNonEmployeeChecks {...sections.nonEmployeeChecks} checkPrintRefreshToken={paymentListRefreshToken} /><PayRunCheckPrintDialog {...sections.printDialog} /></>}
          <PayRunSupportingDetails {...sections.supporting} section="checks" />
        </DeferredTab>
      </section>
      <section hidden={activeTab !== 'reports'} aria-label="Reports workspace" className="space-y-6">
        <DeferredTab opened={opened('reports')} label="Loading reports">
          <PayRunReports {...sections.reports} />
          <PayRunLiabilities {...sections.liabilities} />
        </DeferredTab>
        {payPeriod.status === 'draft' && <p className="text-sm text-neutral-600">Reports are available after payroll is calculated.</p>}
      </section>
      <section hidden={activeTab !== 'activity'} aria-label="Activity workspace" className="space-y-6">
        <DeferredTab opened={opened('activity')} label="Loading activity">
          <PayRunMetadata {...sections.metadata} />
          <PayRunSupportingDetails {...sections.supporting} section="activity" />
          {activeTab === 'activity' && props.activityContent}
          <PayRunLinkedCorrections {...sections.linkedCorrections} />
          <PayRunTimecardHistory {...sections.timecardHistory} />
        </DeferredTab>
        <div id="payroll-corrections" tabIndex={-1} className="scroll-mt-4"><DeferredTab opened={opened('activity')} label="Loading corrections"><PayRunCorrections {...sections.corrections} /></DeferredTab></div>
      </section>
    </div>
    <PayRunDialogs {...sections.dialogs} paymentHold={paymentHold && payPeriod.company_id ? { companyId: payPeriod.company_id,
      canClear: (paymentHold === 'payroll_source_unconfirmed' && canConfirmTime) || (paymentHold === 'payroll_source_changed' && canApproveLateCorrection) } : undefined} />
    {/* Rarely needed, so it waits at the end of the page. */}
    {activeTab === 'work' && companyId && <PayrollOverrideActions key={`again-${payPeriod.id}`} companyId={companyId} periodId={payPeriod.id}
      canRetry={payPeriod.can_retry_payroll_job} onReviewComplete={() => undefined} />}
  </div>;
}

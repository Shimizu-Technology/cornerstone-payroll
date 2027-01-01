import { useId, useRef, useState, type FormEvent, type RefObject } from 'react';
import { ChevronDown, Clock, ShieldAlert, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { AttendanceBadge } from '@/components/timekeeping/AttendanceBadge';
import { HoursAlertSummary, WorkCategorySegments } from '@/components/timekeeping/ClockRulesReview';
import { ShiftHistory } from '@/components/timekeeping/ShiftReviewExtras';
import { formatGuamInstant } from '@/lib/guam-instant';
import { shortLunchNoteText } from '@/lib/short-lunch';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { EXPORT_CONFIRM_LABEL, isExportAcknowledgementRequired, isPeriodLocked } from '@/lib/work-line-corrections';
import { ApiError } from '@/services/api';
import {
  formatDurationWords,
  type LongBreakPreview,
  type RealBreakDrafts,
} from '@/lib/long-break-correction';
import {
  formatSecondsAsHours,
  generateReviewActionKey,
  isStaleReviewConflict,
  markShiftLunchPaid,
  timekeepingReviewsBaseFor,
  type MarkLunchPaidPayload,
  type MarkLunchPaidResponse,
  type MealReliefBasis,
  type OvertimeAuthorizationStatus,
  type ShiftDecisionStatus,
  type TimekeepingShiftReviewItem,
} from '@/services/timekeeping-reviews';
import {
  authorityKindLabel,
  BREAK_TYPE_WORDS,
  decisionReasonHelperText,
  decisionReasonLabel,
  decisionReasonPlaceholder,
  exceptionTypeLabel,
  formatBreakLabel,
  formatBreakMinutesInput,
  formatGuamClockTime,
  formatGuamDateTime,
  formatGuamTime,
  formatGuamWorkDate,
  humanizeStatus,
  isShiftStillClockedIn,
  locationCheckText,
  OT_STATUS_LABEL,
  needsReapproval,
  ownTimeLabel,
  reviewStatusLabel,
  punchSourceLabel,
  shiftExceptionBadgeLabels,
  shiftSourceLabel,
  shiftStatusBadge,
  shiftStatusLabel,
  wholeBreakMinutes,
  WEEKDAY_NAMES,
  workerDisplayName,
  workerEnteredStop,
} from './review-formatters';

export interface StaleDecisionDraft {
  shiftId: string;
  staleRevisionToken: string;
  reviewStatus: ShiftDecisionStatus;
  otStatus: OvertimeAuthorizationStatus;
  otStatusEdited: boolean;
  reason: string;
}

export interface StaleCorrectionDraft {
  shiftId: string;
  staleRevisionToken: string;
  clockIn: string;
  clockOut: string;
  paidBreakMins: string;
  unpaidBreakMins: string;
  clockInEdited: boolean;
  clockOutEdited: boolean;
  paidBreakEdited: boolean;
  unpaidBreakEdited: boolean;
  realBreaks: RealBreakDrafts;
  reason: string;
}

interface ShiftFixDrawerProps {
  open: boolean;
  onClose: () => void;
  returnFocusRef?: RefObject<HTMLElement | null>;
  /** Runs once the drawer has closed and handed focus back. */
  onAfterClose?: () => void;
  audience: 'staff' | 'supervisor' | 'client';
  canAttest: boolean;
  /** Offered while the shift is still clocked in, to a reviewer who may clock the worker out from here. */
  onClockOut?: () => void;
  shift: TimekeepingShiftReviewItem | null;
  detailLoading: boolean;
  saving: boolean;
  error: string;
  conflictMessage: string;
  refreshBlocked: boolean;
  onRetryRefresh: () => void;

  // Decision form
  decisionStatus: ShiftDecisionStatus;
  onDecisionStatusChange: (status: ShiftDecisionStatus) => void;
  otStatus: OvertimeAuthorizationStatus;
  onOtStatusChange: (status: OvertimeAuthorizationStatus) => void;
  decisionReason: string;
  onDecisionReasonChange: (value: string) => void;
  isDecisionReasonRequired: boolean;
  isDecisionSubmitDisabled: boolean;
  onDecisionSubmit: (e: FormEvent) => void;

  // Correction form
  corrClockIn: string;
  corrClockOut: string;
  corrPaidBreakMins: string;
  corrUnpaidBreakMins: string;
  corrPaidBreakEdited: boolean;
  corrUnpaidBreakEdited: boolean;
  paidBreakError?: string;
  unpaidBreakError?: string;
  hasTimeEdits: boolean;
  onCorrClockInChange: (value: string) => void;
  onCorrClockOutChange: (value: string) => void;
  onCorrPaidBreakChange: (value: string) => void;
  onCorrUnpaidBreakChange: (value: string) => void;
  realBreakDrafts: RealBreakDrafts;
  onUpdateRealBreak: (sourceBreakId: string, change: Partial<RealBreakDrafts[string]>) => void;
  correctionPreview: LongBreakPreview | null;
  /** The "saved" line beside Save time edits only; refusals go to `error` above the footer buttons. */
  correctionStatus: string | null;
  corrExportRequired?: boolean;
  corrExportConfirmed?: boolean;
  onCorrExportConfirmedChange?: (checked: boolean) => void;
  onSaveTimeEditsOnly: () => void;

  // Stale conflict drafts
  staleDecisionDraft: StaleDecisionDraft | null;
  onReapplyStaleDecision: () => void;
  onDismissStaleDecision: () => void;
  staleCorrectionDraft: StaleCorrectionDraft | null;
  realBreaksStaleEdited: boolean;
  onReapplyStaleCorrection: () => void;
  onDismissStaleCorrection: () => void;

  // Employer confirmation (staff only)
  attestType: 'meal_waiver' | 'split_shift_emergency';
  onAttestTypeChange: (value: 'meal_waiver' | 'split_shift_emergency') => void;
  attestWorkDate: string;
  onAttestWorkDateChange: (value: string) => void;
  attestRelatedShiftId: string;
  onAttestRelatedShiftIdChange: (value: string) => void;
  attestReason: string;
  onAttestReasonChange: (value: string) => void;
  attestEvidence: string;
  onAttestEvidenceChange: (value: string) => void;
  onAttestSubmit: (e: FormEvent) => void;

  // Locked-period override (p2.09)
  canCorrectLocked?: boolean;
  lockAcknowledged?: boolean;
  onLockAcknowledgedChange?: (checked: boolean) => void;
  lockBlocked?: boolean;

  isMutationBlocked: boolean;

  /**
   * "Mark lunch paid (worked)" (W-B1). Defaults to this audience's lunch_paid route; a page or
   * test may pass its own. After a save the page takes the saved shift in place (onLunchPaid);
   * on a stale shift or a new lock it reloads the shift without clearing the drawer
   * (onRefreshShiftInPlace). Without them the drawer falls back to onRetryRefresh.
   */
  markLunchPaid?: (shiftId: string, payload: MarkLunchPaidPayload) => Promise<MarkLunchPaidResponse>;
  onLunchPaid?: (shift: TimekeepingShiftReviewItem) => void;
  onRefreshShiftInPlace?: (options: { hydrate: boolean }) => void;
}

/** One finished unpaid lunch the reviewer can mark paid, with any worker report on it. */
interface LunchRow {
  breakId: string;
  label: string;
  startedAt: string;
  endedAt: string | null;
  durationSeconds: number | null;
  markedPaid: boolean;
  /** The worker said they worked during this lunch and no one has marked it paid yet. */
  reportWaiting: boolean;
}

/**
 * The lunches a reviewer can mark paid: W-B1's per-break `lunch_paid_sources` (with each worker
 * report), else the shift's breaks for an older payload, where a report can't be tied to a break.
 */
function lunchRows(shift: TimekeepingShiftReviewItem): LunchRow[] {
  if (shift.lunch_paid_sources) {
    return shift.lunch_paid_sources.map((source) => ({
      breakId: source.break_id,
      label: source.label,
      startedAt: source.started_at,
      endedAt: source.ended_at,
      durationSeconds: source.duration_seconds,
      markedPaid: source.marked_paid,
      reportWaiting: !source.marked_paid && source.worker_report?.status === 'waiting',
    }));
  }
  const worked = new Set(shift.effective.worked_meal_break_ids ?? []);
  const reported = shift.exceptions.some((exc) => exc.exception_type === 'meal_interruption_report');
  return shift.breaks
    .filter((brk) => brk.break_type === 'unpaid_meal' && brk.status === 'completed' && (!brk.paid || worked.has(brk.id)))
    .map((brk) => ({
      breakId: brk.id,
      label: brk.break_type_label || 'Lunch',
      startedAt: brk.started_at,
      endedAt: brk.ended_at,
      durationSeconds: brk.duration_seconds,
      markedPaid: worked.has(brk.id),
      reportWaiting: reported && !worked.has(brk.id),
    }));
}

/**
 * "Mark lunch paid (worked)" (W-B1, plan v2/v3): one tap per finished unpaid lunch, through the
 * normal correction path (lunch_paid), with an idempotent action key. Only a lunch the worker
 * reported (and no one has marked paid) is highlighted. Refusals (locked period, saved export, a
 * cross-midnight total the server can't split) say what to do; a stale shift or a new lock is
 * reloaded in place, so the message stays on screen.
 */
function LunchPaidActions({
  shift,
  blocked,
  canCorrectLocked,
  lockAcknowledged,
  markLunchPaid,
  onSaved,
  onRefresh,
}: {
  shift: TimekeepingShiftReviewItem;
  blocked: boolean;
  canCorrectLocked: boolean;
  lockAcknowledged: boolean;
  markLunchPaid: (shiftId: string, payload: MarkLunchPaidPayload) => Promise<MarkLunchPaidResponse>;
  onSaved: (shift: TimekeepingShiftReviewItem) => void;
  /** Reload the shift without clearing the drawer; `hydrate` also resets its forms (a stale shift). */
  onRefresh: (options: { hydrate: boolean }) => void;
}) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const [status, setStatus] = useState<{ tone: 'good' | 'bad'; text: string } | null>(null);
  const [exportNeeded, setExportNeeded] = useState(false);
  const [exportConfirmed, setExportConfirmed] = useState(false);
  const keysRef = useRef<Record<string, string>>({});
  const exportCheckId = useId();
  const lunches = lunchRows(shift);
  // The server's short-lunch note (under 20 minutes), shown beside the lunch's Mark paid button.
  const canMarkPaid = !shift.self_review_blocked && (!shift.period_lock || canCorrectLocked);
  const shortById = new Map((shift.short_lunches ?? []).map((lunch) => [lunch.break_id, shortLunchNoteText(lunch, canMarkPaid)]));
  if (lunches.length === 0) return null;

  const waiting = lunches.some((row) => row.reportWaiting);
  const allPaid = lunches.every((row) => row.markedPaid);
  // An older payload has no per-break report: show the report's own words.
  const legacyReports = shift.lunch_paid_sources
    ? []
    : shift.exceptions.filter((exc) => exc.exception_type === 'meal_interruption_report' && waiting);
  const lockedNeedsAck = Boolean(shift.period_lock) && (!canCorrectLocked || !lockAcknowledged);
  const lockedHint = shift.period_lock
    ? canCorrectLocked
      ? 'This pay period is locked. Confirm the locked-time change above first.'
      : 'This pay period is locked. Ask someone who can edit locked time to mark the lunch paid.'
    : null;

  const mark = async (breakId: string): Promise<void> => {
    if (busyId) return;
    // One key per lunch and shift version: a retry after a lost answer replays, never saves twice.
    const keyId = `${breakId}:${shift.source_revision.revision_token}`;
    const actionKey = keysRef.current[keyId] ?? generateReviewActionKey(`lunch-paid-${shift.id}`);
    keysRef.current[keyId] = actionKey;
    setBusyId(breakId);
    setStatus(null);
    try {
      const res = await markLunchPaid(shift.id, {
        action_key: actionKey,
        break_id: breakId,
        expected_correction_revision: shift.source_revision.correction_revision,
        expected_decision_number: shift.source_revision.decision_number,
        expected_revision_token: shift.source_revision.revision_token,
        ...(exportNeeded && exportConfirmed ? { export_acknowledged: true } : {}),
        ...(shift.period_lock && canCorrectLocked && lockAcknowledged ? { locked_period_override: true } : {}),
      });
      setStatus({ tone: 'good', text: 'Lunch marked paid. Original punches stay in history.' });
      setExportNeeded(false);
      onSaved(res.shift);
    } catch (err) {
      if (isExportAcknowledgementRequired(err)) {
        delete keysRef.current[keyId];
        setExportNeeded(true);
        setStatus({ tone: 'bad', text: 'This time is in a saved hours export. Confirm below, then mark the lunch paid again.' });
      } else if (isPeriodLocked(err)) {
        delete keysRef.current[keyId];
        setStatus({ tone: 'bad', text: (err as ApiError).message || 'This pay period was just locked.' });
        onRefresh({ hydrate: false });
      } else if (isStaleReviewConflict(err)) {
        delete keysRef.current[keyId];
        setStatus({ tone: 'bad', text: 'This shift changed since you opened it. It has been reloaded; check it and try again.' });
        onRefresh({ hydrate: true });
      } else if (err instanceof ApiError) {
        delete keysRef.current[keyId];
        setStatus({ tone: 'bad', text: err.message || "Couldn't mark the lunch paid." });
      } else {
        setStatus({ tone: 'bad', text: "We don't know if that saved. Try again: it won't be saved twice." });
      }
    } finally {
      setBusyId(null);
    }
  };

  const tone = waiting
    ? 'border-warning-200 bg-warning-50'
    : allPaid
      ? 'border-success-200 bg-success-50/60'
      : 'border-neutral-200 bg-neutral-50/60';
  return (
    <div
      data-testid="lunch-paid-panel"
      data-reported={waiting ? 'true' : undefined}
      data-state={waiting ? 'waiting' : allPaid ? 'paid' : 'open'}
      className={`min-w-0 space-y-2 rounded-xl border p-3 ${tone}`}
    >
      <p className="text-sm font-semibold text-neutral-900">
        {waiting ? 'The worker says they worked during lunch' : allPaid ? 'Lunch marked paid' : 'Unpaid lunch'}
      </p>
      {legacyReports.map((exc) => (
        <p key={exc.id} className="break-words text-xs text-neutral-700">{exc.evidence_summary}</p>
      ))}
      <ul className="space-y-2">
        {lunches.map((row) => (
          <li key={row.breakId} data-lunch-break={row.breakId} className="flex min-w-0 flex-wrap items-center justify-between gap-2">
            <span className="min-w-0 text-sm text-neutral-800">
              {row.label}{' '}
              {formatGuamTime(row.startedAt)}
              {row.endedAt ? ` – ${formatGuamTime(row.endedAt)}` : ''}
              {row.durationSeconds != null ? ` · ${formatDurationWords(row.durationSeconds)}` : ''}
              {row.reportWaiting && shift.lunch_paid_sources ? (
                <span className="block text-xs font-medium text-warning-800">Worker reported working through this lunch</span>
              ) : null}
              {shortById.has(row.breakId) && !row.markedPaid ? (
                <span data-testid="short-lunch-note" className="block text-xs font-medium text-neutral-700">
                  {shortById.get(row.breakId)}
                </span>
              ) : null}
            </span>
            {row.markedPaid ? (
              <Badge variant="success">Marked paid</Badge>
            ) : (
              <Button
                type="button"
                variant={row.reportWaiting ? 'primary' : 'outline'}
                disabled={blocked || busyId !== null || lockedNeedsAck || (exportNeeded && !exportConfirmed)}
                aria-busy={busyId === row.breakId}
                onClick={() => void mark(row.breakId)}
              >
                {busyId === row.breakId ? 'Saving…' : 'Mark lunch paid (worked)'}
              </Button>
            )}
          </li>
        ))}
      </ul>
      {lockedHint && !allPaid && <p className="text-xs text-neutral-600">{lockedHint}</p>}
      {exportNeeded && (
        <label htmlFor={exportCheckId} className="flex items-start gap-2 text-xs text-neutral-800">
          <input id={exportCheckId} type="checkbox" className="mt-0.5" checked={exportConfirmed} onChange={(e) => setExportConfirmed(e.target.checked)} />
          <span>{EXPORT_CONFIRM_LABEL}</span>
        </label>
      )}
      <p
        role="status"
        aria-live="polite"
        data-testid="lunch-paid-status"
        className={`min-h-4 text-xs ${status?.tone === 'bad' ? 'text-danger-700' : 'text-success-700'}`}
      >
        {status?.text ?? ''}
      </p>
    </div>
  );
}

/**
 * Every button, field and select in the drawer is 44px tall at every width, set here once so no
 * control (or one added later) picks its own height.
 */
const ONE_CONTROL_HEIGHT =
  '[&_button]:min-h-11 [&_select]:h-11 [&_input:not([type=checkbox]):not([type=radio])]:h-11';

const SUBMIT_VARIANT: Partial<Record<ShiftDecisionStatus, 'success' | 'warning' | 'danger'>> = {
  approved: 'success',
  needs_correction: 'warning',
  denied: 'danger',
};

export function ShiftFixDrawer({
  open,
  onClose,
  returnFocusRef,
  onAfterClose,
  audience,
  canAttest,
  onClockOut,
  shift,
  detailLoading,
  saving,
  error,
  conflictMessage,
  refreshBlocked,
  onRetryRefresh,
  decisionStatus,
  onDecisionStatusChange,
  otStatus,
  onOtStatusChange,
  decisionReason,
  onDecisionReasonChange,
  isDecisionReasonRequired,
  isDecisionSubmitDisabled,
  onDecisionSubmit,
  corrClockIn,
  corrClockOut,
  corrPaidBreakMins,
  corrUnpaidBreakMins,
  corrPaidBreakEdited,
  corrUnpaidBreakEdited,
  paidBreakError,
  unpaidBreakError,
  hasTimeEdits,
  onCorrClockInChange,
  onCorrClockOutChange,
  onCorrPaidBreakChange,
  onCorrUnpaidBreakChange,
  realBreakDrafts,
  onUpdateRealBreak,
  correctionPreview,
  correctionStatus,
  corrExportRequired = false,
  corrExportConfirmed = false,
  onCorrExportConfirmedChange,
  onSaveTimeEditsOnly,
  staleDecisionDraft,
  onReapplyStaleDecision,
  onDismissStaleDecision,
  staleCorrectionDraft,
  realBreaksStaleEdited,
  onReapplyStaleCorrection,
  onDismissStaleCorrection,
  attestType,
  onAttestTypeChange,
  attestWorkDate,
  onAttestWorkDateChange,
  attestRelatedShiftId,
  onAttestRelatedShiftIdChange,
  attestReason,
  onAttestReasonChange,
  attestEvidence,
  onAttestEvidenceChange,
  onAttestSubmit,
  canCorrectLocked = false,
  lockAcknowledged = false,
  onLockAcknowledgedChange,
  lockBlocked = false,
  isMutationBlocked,
  markLunchPaid,
  onLunchPaid,
  onRefreshShiftInPlace,
}: ShiftFixDrawerProps) {
  const noteId = useId();
  const timeEditsHintId = useId();
  const enteredStopId = useId();
  const formId = useId();
  const statusRadioName = useId();

  const stillClockedIn = shift ? isShiftStillClockedIn(shift) : false;
  const enteredStop = shift ? workerEnteredStop(shift) : null;
  const shiftNotCompleted = shift ? shift.status !== 'completed' : false;
  const effectiveTimeEdits = Boolean(shift && shift.status === 'completed' && hasTimeEdits);
  const longBreakSources = shift?.long_break_corrections ?? [];
  const breakTotalsFromPreview = Boolean(
    correctionPreview && (correctionPreview.usingRealBreaks || correctionPreview.clearing),
  );
  const showOvertimeSelector = Boolean(
    shift && (shift.compensable_time.overtime_flagged || otStatus !== 'not_applicable'),
  );
  const showAttestation = Boolean(
    shift
      && canAttest
      && (Boolean(shift.policy_summary.meal_waiver_pending_employer_attestation)
        || Boolean(shift.policy_summary.split_shift_emergency_pending_approval)),
  );

  const displayedWorkedSeconds =
    shift && (hasTimeEdits || breakTotalsFromPreview) && correctionPreview
      ? correctionPreview.workedSeconds
      : shift?.compensable_time.known_compensable_worked_seconds ?? 0;

  const displayedUnpaidSeconds =
    shift && (hasTimeEdits || breakTotalsFromPreview) && correctionPreview
      ? correctionPreview.unpaidSeconds
      : shift?.effective.unpaid_break_seconds ?? 0;

  const historyCount = shift
    ? 1 + shift.decisions.length + shift.corrections.length + shift.exceptions.length + shift.recovery_events.length
    : 0;

  const submitLabel =
    decisionStatus === 'approved'
      ? hasTimeEdits
        ? 'Save & approve'
        : 'Save & approve'
      : decisionStatus === 'needs_correction'
        ? 'Needs a fix'
        : 'Deny shift';

  const hasInvalidBreakMinutes = Boolean(paidBreakError || unpaidBreakError);

  const canSaveTimeEditsOnly = Boolean(
    shift
      && shift.status === 'completed'
      && hasTimeEdits
      && !isMutationBlocked
      && !lockBlocked
      && !(staleCorrectionDraft && staleCorrectionDraft.shiftId === shift.id)
      && corrClockIn
      && corrClockOut
      && !hasInvalidBreakMinutes
      && decisionReason.trim().length > 0
      && correctionPreview?.valid !== false,
  );

  return (
    <Dialog
      open={open}
      dismissOnEscape={!saving}
      returnFocusRef={returnFocusRef}
      onAfterClose={onAfterClose}
      onOpenChange={(nextOpen) => {
        if (!nextOpen && !saving) onClose();
      }}
      placement="right"
    >
      <DialogContent
        variant="drawer"
        className={`flex h-full w-full flex-col overflow-x-hidden overflow-y-hidden bg-white p-0 shadow-2xl ${ONE_CONTROL_HEIGHT}`}
        data-testid="shift-fix-drawer"
      >
        {/* Fixed Header */}
        <div className="flex shrink-0 items-start justify-between gap-3 border-b border-neutral-200 bg-white px-4 py-4 sm:px-6">
          <div className="min-w-0">
            <DialogTitle className="break-words text-lg font-semibold leading-snug text-neutral-900">
              {shift ? workerDisplayName(shift) : 'Shift details'}
            </DialogTitle>
            {shift ? (
              <DialogDescription className="mt-1 break-words text-xs text-neutral-500">
                {formatGuamWorkDate(shift.effective.clock_in_work_date)}
                {' · '}
                {shift.review_group?.name || 'Unassigned'}
                {' · '}
                {shiftSourceLabel(shift)}
              </DialogDescription>
            ) : (
              <DialogDescription className="mt-1 text-xs text-neutral-500">
                Guam time
              </DialogDescription>
            )}
          </div>
          <button
            type="button"
            aria-label="Close shift details"
            disabled={saving}
            onClick={() => {
              if (!saving) onClose();
            }}
            className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl border border-neutral-200 bg-white text-neutral-600 transition hover:bg-neutral-50 hover:text-neutral-900 disabled:cursor-not-allowed disabled:opacity-50"
          >
            <X className="h-5 w-5" aria-hidden="true" />
          </button>
        </div>

        {/* Vertically Scrolling Body */}
        <div
          data-testid="shift-fix-drawer-body"
          className="min-w-0 flex-1 space-y-5 overflow-x-hidden overflow-y-auto px-4 py-4 sm:px-6"
        >
          {detailLoading ? (
            <p role="status" className="py-10 text-center text-sm text-neutral-500">
              Loading shift details…
            </p>
          ) : !shift ? (
            <div className="space-y-3 py-6">
              {error ? (
                <Alert tone="error">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <span>{error}</span>
                    {refreshBlocked && (
                      <Button
                        type="button"
                        variant="outline"
                        onClick={onRetryRefresh}
                        disabled={detailLoading}
                      >
                        Retry
                      </Button>
                    )}
                  </div>
                </Alert>
              ) : (
                <p className="text-center text-sm text-neutral-500">
                  Select a shift to review its times, breaks, and history.
                </p>
              )}
            </div>
          ) : (
            <>
              {/* Status & flag strip */}
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex flex-wrap items-center gap-2" data-testid="shift-flag-badges">
                  <Badge variant={shiftStatusBadge(shift)}>
                    {shiftStatusLabel(shift)}
                  </Badge>
                  {stillClockedIn && <Badge variant="warning">Still clocked in</Badge>}
                  {shift.stuck && <Badge variant="danger">Stuck (12+ hrs)</Badge>}
                  {shift.auto_closure && <Badge variant="warning">Closed automatically</Badge>}
                  {shift.period_lock && <Badge variant="outline">Locked period</Badge>}
                  {shift.hours_alert?.triggered && <Badge variant="warning">Hours alert</Badge>}
                  {(shift.work_category?.switches.length ?? 0) > 0 && <Badge variant="outline">Switched work</Badge>}
                  {shift.effective.corrected && (
                    <Badge variant="outline">
                      Edited (revision {shift.source_revision.correction_revision})
                    </Badge>
                  )}
                  {shift.location_flagged && <Badge variant="warning">Location check</Badge>}
                  {shift.compensable_time.overtime_flagged && (
                    <Badge variant="warning">
                      {OT_STATUS_LABEL[shift.compensable_time.overtime_authorization_status]}
                    </Badge>
                  )}
                  {shiftExceptionBadgeLabels(shift).map((label) => (
                    <Badge key={label} variant="warning">
                      {label}
                    </Badge>
                  ))}
                </div>
              </div>

              {shift.attendance && (
                <div className="flex flex-wrap items-center gap-2" data-testid="shift-attendance">
                  <span className="text-xs font-medium uppercase text-neutral-500">Attendance</span>
                  <AttendanceBadge attendance={shift.attendance} />
                  <span className="text-xs text-neutral-600">
                    {shift.attendance.status === 'unscheduled'
                      ? (shift.attendance.unscheduled_review_required
                        ? 'No shift was scheduled. Confirm this time was approved before approving the shift.'
                        : 'No shift was scheduled; the worker has Flexible hours, so no schedule review is needed.')
                      : shift.attendance.minutes_from_scheduled_start !== null
                        ? `${Math.abs(shift.attendance.minutes_from_scheduled_start)} min ${shift.attendance.minutes_from_scheduled_start < 0 ? 'before' : 'after'} the scheduled start`
                        : ''}
                  </span>
                </div>
              )}

              {needsReapproval(shift) && shift.reapproval_reason && (
                <Alert tone="warning">
                  <div data-testid="shift-reapproval-callout" className="space-y-1">
                    <p className="font-semibold">Needs re-approval</p>
                    <p>{shift.reapproval_reason.summary}</p>
                  </div>
                </Alert>
              )}

              {shift.auto_approved && shift.current_decision && (
                <Alert tone="info">
                  <div data-testid="shift-auto-approved-callout" className="space-y-2">
                    <p className="font-semibold">Auto-approved</p>
                    <p>
                      Approved automatically as an ordinary shift on {formatGuamDateTime(shift.current_decision.decided_at)}.
                      {shift.current_decision.reason ? ` ${shift.current_decision.reason}` : ''}
                    </p>
                  </div>
                </Alert>
              )}

              {conflictMessage && (
                <Alert tone="warning">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <span>{conflictMessage}</span>
                    {refreshBlocked && (
                      <Button
                        type="button"
                        variant="outline"
                        onClick={onRetryRefresh}
                        disabled={detailLoading}
                      >
                        Retry refresh
                      </Button>
                    )}
                  </div>
                </Alert>
              )}

              {shift.self_review_blocked && (
                <Alert tone="warning">
                  <div className="flex items-start gap-2">
                    <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
                    <span>
                      You cannot review your own shift. Another authorized reviewer in this group must approve or edit it.
                    </span>
                  </div>
                </Alert>
              )}

              {stillClockedIn && (
                <Alert tone="warning">
                  <div className="flex items-start gap-2">
                    <Clock className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
                    <div className="min-w-0 space-y-2">
                      <p>
                        This employee is still clocked in since {formatGuamInstant(shift.effective.clocked_in_at)}.
                        Shifts must be clocked out before they can be approved.
                      </p>
                      {onClockOut && !shift.self_review_blocked && (
                        <Button type="button" variant="outline" size="sm" onClick={onClockOut}>
                          Clock out {workerDisplayName(shift)}
                        </Button>
                      )}
                    </div>
                  </div>
                </Alert>
              )}

              {shift.stuck && (
                <Alert tone="warning">
                  {onClockOut && !shift.self_review_blocked
                    ? 'Open more than 12 hours without a clock-out. Clock the worker out above at the time they stopped, or the system closes it into review at the 12-hour mark.'
                    : <>Open more than 12 hours without a clock-out. The system closes it into review at the 12-hour mark, or a reviewer can clock the worker out on Who&apos;s working.</>}
                </Alert>
              )}

              {shift.auto_closure && (
                <Alert tone="warning">
                  <p className="font-medium">Closed automatically by the system</p>
                  <p className="mt-0.5">
                    Open {shift.auto_closure.threshold_hours} hours without a clock-out, so it was closed at {formatGuamInstant(shift.auto_closure.closed_at)} (Guam time) for review.
                    Correct it to the time the worker actually stopped.
                  </p>
                  {shift.auto_closure.required_details_missing && (shift.auto_closure.missing_details?.length ?? 0) > 0 && (
                    <p className="mt-1">
                      It is missing its {(shift.auto_closure.missing_details ?? []).join(' and ')}, so it is also listed in Work details &amp; Unassigned.
                    </p>
                  )}
                </Alert>
              )}

              {shift.hours_alert && <HoursAlertSummary alert={shift.hours_alert} />}
              {shift.work_category && shift.work_category.switches.length > 0 && (
                <WorkCategorySegments workCategory={shift.work_category} />
              )}

              {shift.period_lock && (
                <Alert tone="warning">
                  <p>
                    This shift is in the locked period {shift.period_lock.starts_on} to {shift.period_lock.ends_on}.
                    {canCorrectLocked
                      ? ' Acknowledge the lock below to make an authorized correction.'
                      : ' Ask an organization admin to correct it or unlock the period.'}
                  </p>
                  {canCorrectLocked && (
                    <label className="mt-2 flex items-start gap-2 text-sm font-medium text-neutral-900">
                      <input
                        type="checkbox"
                        className="mt-0.5 h-4 w-4 shrink-0"
                        checked={lockAcknowledged}
                        disabled={isMutationBlocked}
                        onChange={(e) => onLockAcknowledgedChange?.(e.target.checked)}
                      />
                      <span>I am making an authorized change to locked time. It is recorded with my name and reason.</span>
                    </label>
                  )}
                </Alert>
              )}

              {staleDecisionDraft && staleDecisionDraft.shiftId === shift.id && (
                <Alert tone="warning">
                  <div className="space-y-2 text-xs">
                    <p className="font-semibold">
                      This shift was updated while you were reviewing it. Check the latest times before saving.
                    </p>
                    <p>
                      Saved draft: {reviewStatusLabel(staleDecisionDraft.reviewStatus)} ·{' '}
                      {OT_STATUS_LABEL[staleDecisionDraft.otStatus]}
                      {staleDecisionDraft.reason ? ` · Note: ${staleDecisionDraft.reason}` : ''}
                    </p>
                    <div className="flex flex-wrap gap-2">
                      <Button
                        type="button"
                        variant="outline"
                        onClick={onReapplyStaleDecision}
                        disabled={isMutationBlocked}
                      >
                        Reapply my decision draft
                      </Button>
                      <Button
                        type="button"
                        variant="outline"
                        onClick={onDismissStaleDecision}
                      >
                        Dismiss
                      </Button>
                    </div>
                  </div>
                </Alert>
              )}

              {staleCorrectionDraft && staleCorrectionDraft.shiftId === shift.id && (
                <Alert tone="warning">
                  <div className="space-y-2 text-xs">
                    <p className="font-semibold">
                      This shift changed before your time edit was saved. Check the latest times below before reapplying.
                    </p>
                    <p>
                      Note: {staleCorrectionDraft.reason}
                      {staleCorrectionDraft.clockInEdited ? ` · Clock in: ${staleCorrectionDraft.clockIn}` : ''}
                      {staleCorrectionDraft.clockOutEdited ? ` · Clock out: ${staleCorrectionDraft.clockOut}` : ''}
                      {staleCorrectionDraft.paidBreakEdited ? ` · Paid break: ${staleCorrectionDraft.paidBreakMins}m` : ''}
                      {staleCorrectionDraft.unpaidBreakEdited ? ` · Unpaid lunch: ${staleCorrectionDraft.unpaidBreakMins}m` : ''}
                      {realBreaksStaleEdited ? ' · Real break time edited' : ''}
                    </p>
                    <div className="flex flex-wrap gap-2">
                      <Button
                        type="button"
                        variant="outline"
                        onClick={onReapplyStaleCorrection}
                        disabled={isMutationBlocked}
                      >
                        Reapply my time edit
                      </Button>
                      <Button
                        type="button"
                        variant="outline"
                        onClick={onDismissStaleCorrection}
                      >
                        Dismiss
                      </Button>
                    </div>
                  </div>
                </Alert>
              )}

              {/* Compact Summary Strip */}
              <div className="grid grid-cols-3 gap-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                <div className="min-w-0">
                  <p className="text-[11px] font-medium text-neutral-500">Worked total</p>
                  <p className="mt-0.5 text-base font-bold tabular-nums text-neutral-900">
                    {formatSecondsAsHours(displayedWorkedSeconds)}
                  </p>
                </div>
                <div className="min-w-0">
                  <p className="text-[11px] font-medium text-neutral-500">Unpaid lunch</p>
                  <p className="mt-0.5 text-base font-bold tabular-nums text-neutral-900">
                    {wholeBreakMinutes(displayedUnpaidSeconds)} min
                  </p>
                </div>
                <div className="min-w-0">
                  <p className="text-[11px] font-medium text-neutral-500">
                    {shift.compensable_time.weekly_totals_scope === 'review_group_scoped'
                      ? 'Week (your groups)'
                      : 'This week'}
                  </p>
                  <p className="mt-0.5 text-base font-bold tabular-nums text-neutral-900">
                    {formatSecondsAsHours(shift.compensable_time.weekly_worked_seconds)}
                  </p>
                  {shift.compensable_time.weekly_overtime_seconds > 0 && (
                    <p className="text-[11px] font-semibold tabular-nums text-warning-800">
                      +{formatSecondsAsHours(shift.compensable_time.weekly_overtime_seconds)} OT
                    </p>
                  )}
                </div>
              </div>

              {shift.compensable_time.weekly_totals_scope === 'review_group_scoped' && (
                <p className="-mt-3 text-xs text-neutral-500">
                  Weekly total only includes shifts in your assigned groups.
                </p>
              )}

              {/* Primary Fix & Review Form */}
              <form id={formId} className="min-w-0 space-y-5" onSubmit={onDecisionSubmit}>
                {/* Shift Times & Breaks (completed shifts) */}
                {shift.status === 'completed' && (
                  <section aria-label="Shift times and breaks" className="min-w-0 space-y-3">
                    <div className="flex items-center justify-between gap-2">
                      <h3 className="text-sm font-semibold text-neutral-900">Shift times &amp; breaks</h3>
                      <span className="text-xs text-neutral-500">Guam time</span>
                    </div>

                    <LunchPaidActions
                      key={shift.id}
                      shift={shift}
                      blocked={isMutationBlocked || saving}
                      canCorrectLocked={canCorrectLocked}
                      lockAcknowledged={lockAcknowledged}
                      markLunchPaid={markLunchPaid ?? ((shiftId, payload) => markShiftLunchPaid(timekeepingReviewsBaseFor(audience), shiftId, payload))}
                      onSaved={(saved) => {
                        if (onLunchPaid) onLunchPaid(saved);
                        else onRetryRefresh();
                      }}
                      onRefresh={(options) => {
                        if (onRefreshShiftInPlace) onRefreshShiftInPlace(options);
                        else onRetryRefresh();
                      }}
                    />

                    {/* Stacked on phone (<640px) so datetime-local never overflows at 320px/390px; 2-up on sm+ */}
                    <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                      <div className="min-w-0">
                        <Input
                          type="datetime-local"
                          step={1}
                          label="Clock in"
                          aria-label="Clock in"
                          className="min-w-0 w-full max-w-full box-border"
                          value={corrClockIn}
                          disabled={isMutationBlocked}
                          onChange={(e) => onCorrClockInChange(e.target.value)}
                        />
                      </div>
                      <div className="min-w-0">
                        <Input
                          type="datetime-local"
                          step={1}
                          label="Clock out"
                          aria-label="Clock out"
                          aria-describedby={enteredStop ? enteredStopId : undefined}
                          className="min-w-0 w-full max-w-full box-border"
                          value={corrClockOut}
                          disabled={isMutationBlocked}
                          onChange={(e) => onCorrClockOutChange(e.target.value)}
                        />
                        {enteredStop && (
                          <p id={enteredStopId} className="mt-1.5 text-xs font-medium text-warning-800">
                            Worker entered {formatGuamClockTime(enteredStop.statedAt)} as their stop time (recorded at {enteredStop.recordedLabel})
                          </p>
                        )}
                      </div>
                      <div className="min-w-0">
                        <Input
                          type="number"
                          min={0}
                          step={1}
                          label="Lunch, unpaid (minutes)"
                          aria-label="Lunch, unpaid (minutes)"
                          error={unpaidBreakError}
                          className="min-w-0 w-full max-w-full box-border"
                          value={
                            breakTotalsFromPreview && correctionPreview && (correctionPreview.usingRealBreaks || !corrUnpaidBreakEdited)
                              ? formatBreakMinutesInput(correctionPreview.unpaidSeconds)
                              : corrUnpaidBreakMins
                          }
                          readOnly={Boolean(correctionPreview?.usingRealBreaks)}
                          title={correctionPreview?.usingRealBreaks ? 'Set by the real break time below' : undefined}
                          disabled={isMutationBlocked}
                          onChange={(e) => onCorrUnpaidBreakChange(e.target.value)}
                        />
                      </div>
                      <div className="min-w-0">
                        <Input
                          type="number"
                          min={0}
                          step={1}
                          label="Paid breaks (minutes)"
                          aria-label="Paid breaks (minutes)"
                          error={paidBreakError}
                          className="min-w-0 w-full max-w-full box-border"
                          value={
                            breakTotalsFromPreview && correctionPreview && (correctionPreview.usingRealBreaks || !corrPaidBreakEdited)
                              ? formatBreakMinutesInput(correctionPreview.paidSeconds)
                              : corrPaidBreakMins
                          }
                          readOnly={Boolean(correctionPreview?.usingRealBreaks)}
                          title={correctionPreview?.usingRealBreaks ? 'Set by the real break time below' : undefined}
                          disabled={isMutationBlocked}
                          onChange={(e) => onCorrPaidBreakChange(e.target.value)}
                        />
                      </div>
                    </div>

                    {/* Long-break real meal interval correction (spec 8.13) */}
                    {longBreakSources.length > 0 && correctionPreview && (
                      <fieldset className="min-w-0 space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/70 p-3" aria-describedby="real-break-help">
                        <legend className="px-1 text-sm font-semibold text-neutral-900">Real break time</legend>
                        <p id="real-break-help" className="text-xs text-neutral-600">
                          This break ran past its limit, so it was saved as paid. If the worker really took an unpaid lunch,
                          enter when it started and ended. The rest of the break counts as work. If they worked through it,
                          or it was a paid break, choose Keep this break paid. Each flagged break needs one answer before
                          you approve.
                        </p>
                        {longBreakSources.map((source, index) => {
                          const draft = realBreakDrafts[source.source_break_id];
                          if (!draft) return null;
                          const label = BREAK_TYPE_WORDS[source.break_type] ?? 'Break';
                          const fieldsDisabled = isMutationBlocked || !draft.enabled;
                          const problem = correctionPreview.problems[source.source_break_id];
                          const nameSuffix = longBreakSources.length > 1 ? `, break ${index + 1}` : '';
                          const fieldName = (visible: string) => (nameSuffix ? `${visible}${nameSuffix}` : visible);
                          const titleId = `real-break-${source.source_break_id}-title`;
                          return (
                            <div
                              key={source.source_break_id}
                              role="group"
                              aria-labelledby={titleId}
                              className="min-w-0 space-y-2"
                              data-testid={`real-break-${source.source_break_id}`}
                            >
                              <label className="flex items-start gap-2 text-sm text-neutral-800">
                                <input
                                  type="checkbox"
                                  className="mt-1 h-4 w-4 shrink-0"
                                  checked={draft.enabled}
                                  disabled={isMutationBlocked}
                                  onChange={(e) => onUpdateRealBreak(source.source_break_id, { enabled: e.target.checked })}
                                />
                                <span id={titleId} className="min-w-0 break-words">
                                  Take the real lunch off this {label.toLowerCase()}: recorded {formatGuamTime(source.started_at)} to{' '}
                                  {formatGuamTime(source.ended_at)} ({formatDurationWords(source.duration_seconds)})
                                </span>
                              </label>
                              <label className="flex items-start gap-2 text-sm text-neutral-800">
                                <input
                                  type="checkbox"
                                  className="mt-1 h-4 w-4 shrink-0"
                                  aria-label={fieldName('Keep this break paid')}
                                  checked={draft.keepPaid}
                                  disabled={isMutationBlocked}
                                  onChange={(e) => onUpdateRealBreak(source.source_break_id, { keepPaid: e.target.checked })}
                                />
                                <span className="min-w-0 break-words">
                                  Keep this break paid: the worker worked through it, or it was a paid break. Hours stay as they are.
                                </span>
                              </label>
                              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                                <div className="min-w-0">
                                  <Input
                                    type="datetime-local"
                                    step={1}
                                    label="Real break start"
                                    aria-label={fieldName('Real break start (Pacific/Guam)')}
                                    className="min-w-0 w-full max-w-full box-border"
                                    value={draft.start}
                                    disabled={fieldsDisabled}
                                    onChange={(e) => onUpdateRealBreak(source.source_break_id, { start: e.target.value })}
                                  />
                                </div>
                                <div className="min-w-0">
                                  <Input
                                    type="datetime-local"
                                    step={1}
                                    label="Real break end"
                                    aria-label={fieldName('Real break end (Pacific/Guam)')}
                                    className="min-w-0 w-full max-w-full box-border"
                                    value={draft.end}
                                    disabled={fieldsDisabled}
                                    onChange={(e) => onUpdateRealBreak(source.source_break_id, { end: e.target.value })}
                                  />
                                </div>
                                <div className="min-w-0 sm:col-span-2">
                                  <Select
                                    label="How you know they did no work"
                                    aria-label={fieldName('How you know they did no work')}
                                    value={draft.reliefBasis}
                                    disabled={fieldsDisabled}
                                    onChange={(e) => onUpdateRealBreak(source.source_break_id, { reliefBasis: e.target.value as MealReliefBasis })}
                                  >
                                    <option value="confirmed_with_worker">I confirmed it with the worker</option>
                                    <option value="worker_answer_at_kiosk" disabled={!source.worker_said_relieved}>
                                      {source.worker_said_relieved
                                        ? 'The worker said so at the time clock'
                                        : 'The worker said so at the time clock (not recorded)'}
                                    </option>
                                  </Select>
                                </div>
                              </div>
                              <p
                                className="min-h-9 text-xs text-danger-700"
                                aria-live="polite"
                                data-testid={`real-break-problem-${source.source_break_id}`}
                              >
                                {draft.enabled ? (problem ?? '') : ''}
                              </p>
                            </div>
                          );
                        })}
                        <dl className="grid grid-cols-3 gap-2 rounded-lg bg-white p-2.5 text-sm border border-neutral-200" data-testid="correction-preview">
                          <div className="min-w-0">
                            <dt className="text-xs text-neutral-500">Paid breaks</dt>
                            <dd className="font-semibold tabular-nums">{formatDurationWords(correctionPreview.paidSeconds)}</dd>
                          </div>
                          <div className="min-w-0">
                            <dt className="text-xs text-neutral-500">Unpaid lunches</dt>
                            <dd className="font-semibold tabular-nums">{formatDurationWords(correctionPreview.unpaidSeconds)}</dd>
                          </div>
                          <div className="min-w-0">
                            <dt className="text-xs text-neutral-500">Worked</dt>
                            <dd className="font-semibold tabular-nums">{formatDurationWords(correctionPreview.workedSeconds)}</dd>
                          </div>
                        </dl>
                      </fieldset>
                    )}

                    {/* Standalone save time edits action + reserved status line (UI-07) */}
                    <div className="space-y-1.5">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <p id={timeEditsHintId} className="text-xs text-neutral-500">
                          {hasTimeEdits
                            ? 'Changes will be saved when you click below, or save times only without deciding yet.'
                            : decisionReason.trim()
                              ? 'No time or break changed yet. A note alone is saved with your review decision.'
                              : 'Original punches stay saved permanently in the history log.'}
                        </p>
                        <Button
                          type="button"
                          variant="outline"
                          disabled={!canSaveTimeEditsOnly}
                          aria-describedby={timeEditsHintId}
                          onClick={onSaveTimeEditsOnly}
                        >
                          Save time edits only
                        </Button>
                      </div>
                      <p
                        role="status"
                        aria-live="polite"
                        data-testid="correction-status"
                        className="min-h-10 text-xs text-success-700"
                      >
                        {correctionStatus ?? ''}
                      </p>
                    </div>
                  </section>
                )}

                {/* Review Decision Selector */}
                <section aria-label="Review decision" className="min-w-0 space-y-3 border-t border-neutral-200 pt-4">
                  <fieldset className="space-y-1.5">
                    <legend className={FIELD_LABEL}>Review status</legend>
                    <div
                      role="radiogroup"
                      aria-label="Review status"
                      className="grid grid-cols-3 gap-2"
                    >
                      {(
                        [
                          { value: 'approved', label: 'Approve', disabled: shiftNotCompleted },
                          { value: 'needs_correction', label: 'Needs a fix', disabled: false },
                          { value: 'denied', label: 'Deny', disabled: false },
                        ] as const
                      ).map((option) => {
                        const active = decisionStatus === option.value;
                        const optionDisabled = isMutationBlocked || option.disabled;
                        const activeClasses =
                          option.value === 'approved'
                            ? 'border-success-600 bg-success-50 text-success-900 ring-1 ring-success-600'
                            : option.value === 'needs_correction'
                              ? 'border-warning-600 bg-warning-50 text-warning-900 ring-1 ring-warning-600'
                              : 'border-danger-600 bg-danger-50 text-danger-900 ring-1 ring-danger-600';
                        return (
                          <label
                            key={option.value}
                            className={`relative flex min-h-11 items-center justify-center rounded-xl border px-2.5 py-2 text-center text-xs sm:text-sm font-semibold transition focus-within:outline-none focus-within:ring-2 focus-within:ring-primary-300 ${
                              optionDisabled ? 'cursor-not-allowed opacity-50' : 'cursor-pointer'
                            } ${
                              active
                                ? activeClasses
                                : 'border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50'
                            }`}
                          >
                            <input
                              type="radio"
                              name={statusRadioName}
                              value={option.value}
                              checked={active}
                              disabled={optionDisabled}
                              onChange={() => onDecisionStatusChange(option.value)}
                              className="absolute inset-0 m-0 h-full w-full cursor-pointer appearance-none opacity-0 disabled:cursor-not-allowed"
                            />
                            <span>{option.label}</span>
                          </label>
                        );
                      })}
                    </div>
                  </fieldset>

                  {showOvertimeSelector && (
                    <div className="min-w-0 space-y-1">
                      <Select
                        label="Overtime"
                        aria-label="Overtime authorization"
                        value={otStatus}
                        disabled={isMutationBlocked}
                        onChange={(e) => onOtStatusChange(e.target.value as OvertimeAuthorizationStatus)}
                      >
                        <option value="not_applicable">No overtime</option>
                        <option value="pending">Overtime waiting review</option>
                        <option value="approved">Overtime approved</option>
                        <option value="denied_unauthorized">Overtime unapproved (hours still paid)</option>
                      </Select>
                      <p className="text-xs text-neutral-500">
                        Worked overtime is still paid, even when marked unapproved.
                      </p>
                    </div>
                  )}

                  {/* Note for employee */}
                  <div className="min-w-0 space-y-1.5">
                    <label htmlFor={noteId} className={FIELD_LABEL}>
                      {decisionReasonLabel(isDecisionReasonRequired)}
                    </label>
                    <Textarea
                      id={noteId}
                      rows={3}
                      required={isDecisionReasonRequired}
                      placeholder={decisionReasonPlaceholder(decisionStatus, otStatus, effectiveTimeEdits)}
                      value={decisionReason}
                      disabled={isMutationBlocked}
                      onChange={(e) => onDecisionReasonChange(e.target.value)}
                    />
                    <p
                      className={`text-xs ${
                        isDecisionReasonRequired && !decisionReason.trim()
                          ? 'font-medium text-warning-800'
                          : 'text-neutral-500'
                      }`}
                    >
                      {decisionReasonHelperText(decisionStatus, otStatus, effectiveTimeEdits)}
                    </p>
                  </div>

                  {corrExportRequired && (
                    <label className="flex items-start gap-2 text-sm font-medium text-neutral-800">
                      <input
                        type="checkbox"
                        className="mt-0.5 size-4"
                        checked={corrExportConfirmed}
                        disabled={isMutationBlocked}
                        onChange={(e) => onCorrExportConfirmedChange?.(e.target.checked)}
                      />
                      {EXPORT_CONFIRM_LABEL}
                    </label>
                  )}
                </section>
              </form>

              {/* Conditional Employer Confirmation (staff only, never shown to supervisors) */}
              {showAttestation && (
                <section aria-label="Employer confirmation" className="min-w-0 space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/60 p-3.5">
                  <h3 className="text-sm font-semibold text-neutral-900">
                    Confirm meal waiver or split-shift emergency
                  </h3>
                  <form className="min-w-0 space-y-3" onSubmit={onAttestSubmit}>
                    <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                      <div className="min-w-0">
                        <Select
                          label="Exception type"
                          aria-label="Attestation exception type"
                          value={attestType}
                          disabled={isMutationBlocked}
                          onChange={(e) => onAttestTypeChange(e.target.value as 'meal_waiver' | 'split_shift_emergency')}
                        >
                          <option value="meal_waiver">Meal waiver</option>
                          <option value="split_shift_emergency">Split-shift emergency</option>
                        </Select>
                      </div>
                      <div className="min-w-0">
                        {attestType === 'meal_waiver' ? (
                          <Input
                            label="Guam work date"
                            aria-label="Attestation work date"
                            className="min-w-0 w-full max-w-full box-border"
                            value={attestWorkDate}
                            disabled={isMutationBlocked}
                            onChange={(e) => onAttestWorkDateChange(e.target.value)}
                          />
                        ) : (
                          <Input
                            label="Paired shift ID"
                            aria-label="Attestation paired shift ID"
                            className="min-w-0 w-full max-w-full box-border"
                            value={attestRelatedShiftId}
                            disabled={isMutationBlocked}
                            onChange={(e) => onAttestRelatedShiftIdChange(e.target.value)}
                          />
                        )}
                      </div>
                    </div>
                    <Input
                      label="Confirmation note"
                      aria-label="Attestation reason"
                      required
                      placeholder="Explain why the employer confirms this exception"
                      value={attestReason}
                      disabled={isMutationBlocked}
                      onChange={(e) => onAttestReasonChange(e.target.value)}
                    />
                    <Input
                      label="Supporting evidence"
                      aria-label="Attestation evidence summary"
                      required
                      placeholder="Supporting form or log reference"
                      value={attestEvidence}
                      disabled={isMutationBlocked}
                      onChange={(e) => onAttestEvidenceChange(e.target.value)}
                    />
                    <Button
                      type="submit"
                      variant="outline"
                      disabled={isMutationBlocked || lockBlocked || !attestReason.trim() || !attestEvidence.trim()}
                    >
                      Save employer confirmation
                    </Button>
                  </form>
                </section>
              )}

              {/* Collapsible History & Audit Log */}
              <details
                key={shift.id}
                className="group min-w-0 rounded-xl border border-neutral-200 bg-neutral-50/50"
              >
                <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-2 px-3.5 py-3 text-sm font-semibold text-neutral-800 [&::-webkit-details-marker]:hidden">
                  <span>History &amp; audit log ({historyCount})</span>
                  <ChevronDown
                    className="h-4 w-4 shrink-0 text-neutral-500 transition-transform group-open:rotate-180"
                    aria-hidden="true"
                  />
                </summary>
                <div className="space-y-4 border-t border-neutral-200 px-3.5 py-3 text-xs text-neutral-700">
                  {/* Full chronological timeline (p2.09) */}
                  {shift.history && <ShiftHistory events={shift.history} embedded />}

                  {/* Original punch */}
                  <section aria-label="Original punch" className="space-y-1">
                    <h4 className="font-semibold text-neutral-900">Original punch (saved permanently)</h4>
                    <p title={shift.original.clocked_in_at}>
                      In: {formatGuamDateTime(shift.original.clocked_in_at)}
                    </p>
                    <p title={shift.original.clocked_out_at ?? undefined}>
                      Out:{' '}
                      {shift.original.clocked_out_at
                        ? formatGuamDateTime(shift.original.clocked_out_at)
                        : stillClockedIn
                          ? 'Still clocked in'
                          : humanizeStatus(shift.status)}
                      {enteredStop && ` · Worker-entered (recorded at ${enteredStop.recordedLabel})`}
                    </p>
                    <p>
                      Worked: {formatSecondsAsHours(shift.original.worked_seconds)} · {shiftSourceLabel(shift)}
                      {shift.effective.corrected && (
                        <> · Edited (revision {shift.source_revision.correction_revision})</>
                      )}
                    </p>
                  </section>

                  {/* Individual punches */}
                  <section aria-label="Original punches" className="space-y-1">
                    <h4 className="font-semibold text-neutral-900">Punches</h4>
                    {shift.punches.length === 0 ? (
                      <p className="text-neutral-500">No punches recorded.</p>
                    ) : (
                      <ul className="divide-y divide-neutral-200">
                        {shift.punches.map((punch) => (
                          <li key={punch.id} className="py-1.5">
                            {enteredStop && punch.punch_type === 'clock_out' && punch.worker_entered_at ? (
                              <span className="font-medium">
                                Worker-entered clock-out (recorded at {enteredStop.recordedLabel})
                              </span>
                            ) : (
                              <span className="font-medium capitalize">
                                {punch.punch_type.replaceAll('_', ' ')} ({punchSourceLabel(punch)})
                              </span>
                            )}
                            <time dateTime={punch.occurred_at} title={punch.occurred_at} className="ml-2 text-neutral-500">
                              {formatGuamDateTime(punch.occurred_at)}
                            </time>
                            {punch.notes && <p className="mt-0.5 break-words">{punch.notes}</p>}
                            {punch.location_check && (
                              <p className={punch.location_check.decision === 'allowed_flagged' ? 'text-warning-800' : 'text-neutral-500'}>
                                {locationCheckText(punch.location_check)}
                                {punch.location_check.decision === 'allowed_flagged' && ' · flagged for review'}
                              </p>
                            )}
                          </li>
                        ))}
                      </ul>
                    )}
                  </section>

                  {(shift.location_block_attempts?.length ?? 0) > 0 && (
                    <section aria-label="Refused clock-ins" className="space-y-1">
                      <h4 className="font-semibold text-neutral-900">Clock-ins the location rules refused</h4>
                      <ul className="divide-y divide-neutral-200">
                        {shift.location_block_attempts!.map((attempt, index) => (
                          <li key={`${attempt.attempted_at}:${attempt.code}:${index}`} className="py-1.5">
                            <time dateTime={attempt.attempted_at} title={attempt.attempted_at}>
                              {formatGuamDateTime(attempt.attempted_at)}
                            </time>
                            {attempt.location_check && (
                              <p className="text-neutral-500">{locationCheckText(attempt.location_check)}</p>
                            )}
                          </li>
                        ))}
                      </ul>
                    </section>
                  )}

                  {/* Recorded breaks */}
                  <section aria-label="Original breaks" className="space-y-1">
                    <h4 className="font-semibold text-neutral-900">Breaks</h4>
                    {shift.breaks.length === 0 ? (
                      <p className="text-neutral-500">No breaks recorded.</p>
                    ) : (
                      <ul className="divide-y divide-neutral-200">
                        {shift.breaks.map((shiftBreak) => (
                          <li key={shiftBreak.id} className="py-1.5">
                            <p className="font-medium text-neutral-900">
                              {formatBreakLabel(shiftBreak)}
                            </p>
                            <p className="text-neutral-500">
                              <time dateTime={shiftBreak.started_at} title={shiftBreak.started_at}>
                                {formatGuamDateTime(shiftBreak.started_at)}
                              </time>
                              {' → '}
                              {shiftBreak.ended_at ? (
                                <time dateTime={shiftBreak.ended_at} title={shiftBreak.ended_at}>
                                  {formatGuamDateTime(shiftBreak.ended_at)}
                                </time>
                              ) : (
                                humanizeStatus(shiftBreak.status)
                              )}
                            </p>
                            {shiftBreak.notes && <p className="mt-0.5 break-words">{shiftBreak.notes}</p>}
                          </li>
                        ))}
                      </ul>
                    )}
                  </section>

                  {/* Exceptions */}
                  {shift.exceptions.length > 0 && (
                    <section aria-label="Recorded exceptions" className="space-y-1">
                      <h4 className="font-semibold text-neutral-900">Flagged notes &amp; exceptions</h4>
                      <ul className="space-y-1.5">
                        {shift.exceptions.map((exc) => (
                          <li key={exc.id} className="rounded-lg border border-neutral-200 bg-white p-2 break-words">
                            <span className="font-semibold text-neutral-900">
                              {exceptionTypeLabel(exc.exception_type)}
                            </span>{' '}
                            ({authorityKindLabel(exc.authority_kind)}) — {exc.reason}
                            <span className="mt-0.5 block text-neutral-500">
                              Evidence: {exc.evidence_summary} · By: {exc.actor_name ?? exc.actor_label ?? 'Unknown'}
                            </span>
                          </li>
                        ))}
                      </ul>
                    </section>
                  )}

                  {/* Recovery events */}
                  {shift.recovery_events.length > 0 && (
                    <section aria-label="Original recovery events" className="space-y-1">
                      <h4 className="font-semibold text-neutral-900">Recovery events</h4>
                      <ul className="divide-y divide-neutral-200">
                        {shift.recovery_events.map((event) => (
                          <li key={event.id} className="py-1.5 break-words">
                            <span className="font-medium">
                              {humanizeStatus(event.recovery_kind)} ({humanizeStatus(event.recovery_source)})
                            </span>
                            <time dateTime={event.occurred_at} title={event.occurred_at} className="ml-2 text-neutral-500">
                              {formatGuamDateTime(event.occurred_at)}
                            </time>
                            <p className="mt-0.5">{event.reason}</p>
                            <p className="text-neutral-500">Recorded by user {event.actor_user_id}</p>
                          </li>
                        ))}
                      </ul>
                    </section>
                  )}

                  {/* Prior decisions */}
                  <section aria-label="Prior reviews" className="space-y-1">
                    <h4 className="font-semibold text-neutral-900">
                      Review history ({shift.decisions.length})
                    </h4>
                    {shift.decisions.length === 0 ? (
                      <p className="text-neutral-500">No review decisions recorded yet.</p>
                    ) : (
                      <ul className="space-y-1.5">
                        {shift.decisions.map((dec) => (
                          <li key={dec.id} className="rounded-lg border border-neutral-200 bg-white p-2 break-words">
                            <span className="font-semibold text-neutral-900">
                              {reviewStatusLabel(dec.review_status)}
                            </span>
                            {dec.decision_source === 'auto_approval' && ' (auto-approved)'}
                            {dec.decision_source === 'bulk_batch' && dec.review_batch_id && ` (batch #${dec.review_batch_id})`}
                            {dec.decision_source === 'batch_undo' && dec.review_batch_id && ` (undo batch #${dec.review_batch_id})`}
                            {ownTimeLabel(dec) && <> <Badge variant="warning" className="self-start shrink-0">{ownTimeLabel(dec)}</Badge></>}
                            {' · '}
                            {formatSecondsAsHours(dec.compensable_worked_seconds)}
                            {' · '}
                            <span>rev {dec.target_source_revision}</span>
                            {dec.overtime_authorization_status !== 'not_applicable' && (
                              <> · {OT_STATUS_LABEL[dec.overtime_authorization_status]}</>
                            )}
                            <span className="mt-0.5 block text-neutral-500">
                              {dec.reason ? `Note: ${dec.reason} · ` : ''}
                              By {dec.actor_name || (dec.decision_source === 'auto_approval' ? 'System (auto-approval)' : `User #${dec.actor_user_id}`)} on {formatGuamDateTime(dec.decided_at)}
                            </span>
                          </li>
                        ))}
                      </ul>
                    )}
                  </section>

                  {/* Prior time edits */}
                  {shift.corrections.length > 0 && (
                    <section aria-label="Time edit history" className="space-y-1">
                      <h4 className="font-semibold text-neutral-900">
                        Time edits ({shift.corrections.length})
                      </h4>
                      <ul className="space-y-1.5">
                        {shift.corrections.map((corr) => (
                          <li key={corr.id} className="rounded-lg border border-neutral-200 bg-white p-2 break-words">
                            <span className="font-semibold text-neutral-900">
                              Edited (revision {corr.revision_number})
                            </span>
                            {ownTimeLabel(corr) && <> <Badge variant="warning" className="self-start shrink-0">{ownTimeLabel(corr)}</Badge></>}
                            {' — '}
                            {formatSecondsAsHours(corr.corrected_worked_seconds)} (
                            {formatGuamDateTime(corr.corrected_clocked_in_at)} → {formatGuamDateTime(corr.corrected_clocked_out_at)})
                            <span className="mt-0.5 block text-neutral-500">
                              Note: {corr.reason} · By {corr.actor_name || `User #${corr.actor_user_id}`} on{' '}
                              {formatGuamDateTime(corr.recorded_at)}
                            </span>
                          </li>
                        ))}
                      </ul>
                    </section>
                  )}

                  {/* Pay-policy context */}
                  <section aria-label="Pay-policy details" className="space-y-1 border-t border-neutral-200 pt-2 text-neutral-500">
                    {shift.compensable_time.notice && (
                      <p className="text-neutral-600">{shift.compensable_time.notice}</p>
                    )}
                    <p>
                      Workweek starts: {WEEKDAY_NAMES[shift.pay_policy.workweek.starts_on_weekday] ?? 'Sunday'} ({shift.pay_policy.workweek.workweek_started_on}, {humanizeStatus(shift.pay_policy.workweek.confirmation_status)})
                    </p>
                    <p>
                      {audience === 'supervisor' || shift.pay_policy.work_profile.overtime_review_applies !== undefined ? (
                        <>
                          Overtime review: {shift.pay_policy.work_profile.overtime_review_applies ? 'Applies' : 'Not required'} ({humanizeStatus(shift.pay_policy.work_profile.confirmation_status)})
                        </>
                      ) : (
                        <>
                          Work profile: {shift.pay_policy.work_profile.pay_basis || 'unconfirmed'} · Overtime status: {humanizeStatus(shift.pay_policy.work_profile.overtime_status)} ({humanizeStatus(shift.pay_policy.work_profile.confirmation_status)})
                        </>
                      )}
                    </p>
                  </section>
                </div>
              </details>
            </>
          )}
        </div>

        {/* Sticky Footer */}
        {shift && !detailLoading && (
          <div className="shrink-0 space-y-2 border-t border-neutral-200 bg-neutral-50 px-4 py-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] sm:px-6">
            {/* A refused save says why here, beside the buttons and always in view, not at the top of the scrolled body. */}
            {error && (
              <Alert tone="error" className="max-h-40 overflow-y-auto px-3 py-2" data-testid="shift-fix-drawer-error">
                {error}
              </Alert>
            )}
            {staleCorrectionDraft && staleCorrectionDraft.shiftId === shift.id ? (
              <p className="text-xs font-medium text-warning-800">
                Reapply or dismiss your pending time edit above before saving a review decision.
              </p>
            ) : (
              isDecisionReasonRequired && !decisionReason.trim() && (
                <p className="text-xs font-medium text-warning-800">
                  Add a note for the employee above before saving.
                </p>
              )
            )}
            <div className="flex items-center justify-end gap-2">
              <Button type="button" variant="outline" onClick={onClose} disabled={saving}>
                Cancel
              </Button>
              <Button
                type="submit"
                form={formId}
                loading={saving}
                loadingLabel="Saving…"
                disabled={isDecisionSubmitDisabled}
                variant={SUBMIT_VARIANT[decisionStatus] ?? 'primary'}
              >
                {submitLabel}
              </Button>
            </div>
          </div>
        )}
      </DialogContent>
    </Dialog>
  );
}

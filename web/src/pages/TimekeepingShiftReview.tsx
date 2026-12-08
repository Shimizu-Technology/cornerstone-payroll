import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { AttendanceBadge } from '@/components/timekeeping/AttendanceBadge';
import { BulkReviewDialog, PeriodLocksPanel, ReviewBatchesPanel, ShiftHistory } from '@/components/timekeeping/ShiftReviewExtras';
import { formatGuamInstant } from '@/lib/guam-instant';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import {
  formatDurationWords,
  initialRealBreakDrafts,
  previewLongBreakCorrection,
  type RealBreakDrafts,
} from '@/lib/long-break-correction';
import {
  formatSecondsAsHours,
  generateReviewActionKey,
  reviewErrorCode,
  timekeepingReviewsApi,
  type TimekeepingReviewsApi,
  type OvertimeAuthorizationStatus,
  type MealReliefBasis,
  type ReviewQueueFlag,
  type ReviewQueueSort,
  type ShiftDecisionStatus,
  type TimekeepingHoursAlert,
  type TimekeepingLocationCheck,
  type TimekeepingReviewWorkspace,
  type TimekeepingShiftAutoClosure,
  type TimekeepingShiftExceptionItem,
  type TimekeepingShiftReviewItem,
  type TimekeepingShiftWorkCategory,
} from '@/services/timekeeping-reviews';

const REVIEW_STATUS_BADGE: Record<string, 'default' | 'success' | 'warning' | 'danger'> = {
  pending: 'warning',
  approved: 'success',
  denied: 'danger',
  needs_correction: 'warning',
};

const OT_STATUS_LABEL: Record<OvertimeAuthorizationStatus, string> = {
  not_applicable: 'Not applicable',
  pending: 'OT pending review',
  approved: 'OT authorized',
  denied_unauthorized: 'OT unauthorized (still compensable)',
};

const FLAG_OPTIONS: { value: ReviewQueueFlag; label: string }[] = [
  { value: 'all', label: 'All shifts' },
  { value: 'stuck', label: 'Stuck (open 12+ hours)' },
  { value: 'auto_closed', label: 'Closed automatically' },
  { value: 'unscheduled', label: 'Unscheduled work' },
  { value: 'staff_assisted', label: 'Staff-assisted punches' },
  { value: 'exceptions', label: 'Exceptions' },
  { value: 'overtime', label: 'Overtime' },
  { value: 'hours_alert', label: 'Hours alert' },
];

const WEEKDAY_NAMES = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];

function toGuamLocalInput(iso: string | null): string {
  if (!iso) return '';
  // ISO strings returned by the backend are already in Pacific/Guam (+10:00)
  // Preserve seconds when present so editing another field never truncates them.
  const secMatch = iso.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})/);
  if (secMatch) return secMatch[1];
  const minMatch = iso.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})/);
  return minMatch ? minMatch[1] : '';
}

function fromGuamLocalInput(localValue: string): string {
  if (!localValue) return '';
  if (/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/.test(localValue)) {
    return `${localValue}+10:00`;
  }
  return `${localValue}:00+10:00`;
}

function formatBreakMinutesInput(seconds: number): string {
  if (seconds % 60 === 0) return String(seconds / 60);
  return String(Number((seconds / 60).toFixed(4)));
}

// Review exceptions read as words; a kiosk row is "By: Kiosk (tablet)" (kiosk spec 8.14).
const REVIEW_EXCEPTION_LABELS: Record<string, string> = {
  long_break_review: 'Long break',
  stale_shift_review: 'Forgotten clock-out',
  late_delivery_review: 'Late delivery',
};

function exceptionTypeLabel(type: TimekeepingShiftExceptionItem['exception_type']): string {
  return REVIEW_EXCEPTION_LABELS[type] ?? type;
}

function breakMinutesToSeconds(minutes: string): number {
  return Math.max(0, Math.round(Number(minutes || '0') * 60));
}

const BREAK_TYPE_WORDS: Record<string, string> = {
  unpaid_meal: 'Meal break',
  on_duty_meal: 'On-duty meal',
  paid_rest: 'Rest break',
};

function formatGuamTime(iso: string): string {
  return new Date(iso).toLocaleString('en-US', {
    timeZone: 'Pacific/Guam', weekday: 'short', hour: 'numeric', minute: '2-digit',
  });
}

function derivePairedShiftId(
  exc: { shift_id?: string | null; related_shift_id?: string | null },
  selectedShiftId: string,
): string {
  const anchorId = exc.shift_id?.trim() || '';
  const relatedId = exc.related_shift_id?.trim() || '';
  if (anchorId && anchorId !== selectedShiftId && relatedId === selectedShiftId) {
    return anchorId;
  }
  if (relatedId && relatedId !== selectedShiftId && (!anchorId || anchorId === selectedShiftId)) {
    return relatedId;
  }
  return '';
}

function findPendingSplitPairedShiftId(shift: TimekeepingShiftReviewItem): string {
  const attestedPairs = new Set(
    shift.exceptions
      .filter((exc) => exc.exception_type === 'split_shift_emergency' && exc.authority_kind === 'employer_attestation')
      .map((exc) => derivePairedShiftId(exc, shift.id))
      .filter(Boolean),
  );
  const workerReports = shift.exceptions.filter(
    (exc) => exc.exception_type === 'split_shift_emergency' && exc.authority_kind === 'worker_report',
  );
  const unattested = workerReports.find((exc) => {
    const otherId = derivePairedShiftId(exc, shift.id);
    return Boolean(otherId) && !attestedPairs.has(otherId);
  });
  const candidate = unattested ?? workerReports.find((exc) => Boolean(derivePairedShiftId(exc, shift.id)));
  return candidate ? derivePairedShiftId(candidate, shift.id) : '';
}

interface StaleDecisionDraft {
  shiftId: string;
  staleRevisionToken: string;
  reviewStatus: ShiftDecisionStatus;
  otStatus: OvertimeAuthorizationStatus;
  reason: string;
}

interface StaleCorrectionDraft {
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

function locationCheckText(check: TimekeepingLocationCheck): string {
  const site = check.site_name ?? 'the site';
  const accuracy = check.accuracy_meters !== null ? `, phone accurate to ${check.accuracy_meters} m` : '';
  switch (check.result) {
    case 'inside': return `Location: at ${site} (${check.distance_meters ?? 0} m from the pin${accuracy})`;
    case 'outside': return `Location: about ${check.distance_meters ?? '?'} m from ${site}, radius ${check.radius_meters ?? '?'} m${accuracy}`;
    case 'refused': return 'Location: the worker did not share it';
    case 'unavailable': return `Location: unavailable${check.reason ? ` (${check.reason.replaceAll('_', ' ')})` : ''}`;
    default: return 'Location: not checked (site has no pin)';
  }
}

function OriginalShiftEvidence({ shift }: { shift: TimekeepingShiftReviewItem }) {
  return (
    <details className="rounded-md border p-3">
      <summary className="cursor-pointer font-medium">Original punches, breaks and recovery</summary>
      <div className="mt-3 grid gap-3 text-xs">
        <section aria-label="Original punches">
          <h3 className="font-medium">Punches</h3>
          {shift.punches.length === 0 ? <p className="text-muted-foreground">No punches recorded.</p> : (
            <ul className="divide-y">
              {shift.punches.map((punch) => (
                <li key={punch.id} className="py-1.5">
                  <span className="capitalize">{punch.punch_type.replaceAll('_', ' ')} ({punch.capture_channel.replaceAll('_', ' ')})</span>
                  <time dateTime={punch.occurred_at} className="ml-2 text-muted-foreground">{punch.occurred_at}</time>
                  {punch.notes && <p>{punch.notes}</p>}
                  {punch.location_check && (
                    <p className={punch.location_check.decision === 'allowed_flagged' ? 'text-warning-800' : 'text-muted-foreground'}>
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
          <section aria-label="Refused clock-ins">
            <h3 className="font-medium">Clock-ins the location rules refused</h3>
            <ul className="divide-y">
              {shift.location_block_attempts!.map((attempt, index) => (
                <li key={`${attempt.attempted_at}:${attempt.code}:${index}`} className="py-1.5">
                  <time dateTime={attempt.attempted_at}>{attempt.attempted_at}</time>
                  {attempt.location_check && <p className="text-muted-foreground">{locationCheckText(attempt.location_check)}</p>}
                </li>
              ))}
            </ul>
          </section>
        )}
        <section aria-label="Original breaks">
          <h3 className="font-medium">Breaks</h3>
          {shift.breaks.length === 0 ? <p className="text-muted-foreground">No breaks recorded.</p> : (
            <ul className="divide-y">
              {shift.breaks.map((shiftBreak) => (
                <li key={shiftBreak.id} className="py-1.5">
                  <p>
                    <span className="capitalize">{shiftBreak.break_type.replaceAll('_', ' ')}</span>
                    {' · '}{shiftBreak.paid ? 'Paid' : 'Unpaid'}
                    {shiftBreak.qualifying_unpaid_meal && ' · Qualifying unpaid meal'}
                  </p>
                  <p className="text-muted-foreground">
                    <time dateTime={shiftBreak.started_at}>{shiftBreak.started_at}</time>
                    {' → '}
                    {shiftBreak.ended_at
                      ? <time dateTime={shiftBreak.ended_at}>{shiftBreak.ended_at}</time>
                      : shiftBreak.status.replaceAll('_', ' ')}
                  </p>
                  {shiftBreak.notes && <p>{shiftBreak.notes}</p>}
                </li>
              ))}
            </ul>
          )}
        </section>
        <section aria-label="Original recovery events">
          <h3 className="font-medium">Recovery events</h3>
          {shift.recovery_events.length === 0 ? <p className="text-muted-foreground">No recovery events recorded.</p> : (
            <ul className="divide-y">
              {shift.recovery_events.map((event) => (
                <li key={event.id} className="py-1.5">
                  <span className="capitalize">{event.recovery_kind.replaceAll('_', ' ')} ({event.recovery_source.replaceAll('_', ' ')})</span>
                  <time dateTime={event.occurred_at} className="ml-2 text-muted-foreground">{event.occurred_at}</time>
                  <p>{event.reason}</p>
                  <p className="text-muted-foreground">Recorded by user {event.actor_user_id}</p>
                </li>
              ))}
            </ul>
          )}
        </section>
      </div>
    </details>
  );
}

/** The original clock-in and the system's close stay as recorded; the reviewed outcome sits beside them (p3.02). */
function AutoCloseOutcome({ closure }: { closure: TimekeepingShiftAutoClosure }) {
  const outcome = closure.review_outcome;
  return (
    <dl className="mt-2 grid grid-cols-1 gap-x-4 gap-y-1 sm:grid-cols-2">
      <div><dt className="text-xs text-muted-foreground">Original clock-in</dt><dd>{formatGuamInstant(closure.original_clocked_in_at)}</dd></div>
      <div><dt className="text-xs text-muted-foreground">System close</dt><dd>{formatGuamInstant(closure.closed_at)}</dd></div>
      <div>
        <dt className="text-xs text-muted-foreground">Reviewed outcome</dt>
        <dd>
          {outcome?.corrected && outcome.corrected_clocked_out_at
            ? `Corrected to ${formatGuamInstant(outcome.corrected_clocked_out_at)}${outcome.corrected_by ? ` by ${outcome.corrected_by}` : ''}`
            : 'Not corrected yet'}
        </dd>
      </div>
      <div><dt className="text-xs text-muted-foreground">Review status</dt><dd>{outcome?.review_status ?? 'pending'}</dd></div>
    </dl>
  );
}

function hoursFromMinutes(minutes: number): string {
  return formatSecondsAsHours(minutes * 60);
}

/** The worker's day and workweek against the company's hours alerts. Hours only; it never changes pay (p3.02). */
function HoursAlertSummary({ alert }: { alert: TimekeepingHoursAlert }) {
  const lines = [
    alert.daily && `Day (${alert.work_date}): ${formatSecondsAsHours(alert.daily.worked_seconds)} of ${hoursFromMinutes(alert.daily.threshold_minutes)} alert${alert.daily.exceeded ? ' — passed' : ''}`,
    alert.weekly && `Workweek (${alert.workweek_started_on} to ${alert.workweek_ends_on}): ${formatSecondsAsHours(alert.weekly.worked_seconds)} of ${hoursFromMinutes(alert.weekly.threshold_minutes)} alert${alert.weekly.exceeded ? ' — passed' : ''}`,
  ].filter((line): line is string => Boolean(line));
  const scoped = alert.daily?.scope === 'review_group_scoped' || alert.weekly?.scope === 'review_group_scoped';
  return (
    <Alert tone={alert.triggered ? 'warning' : 'info'}>
      <p className="font-medium">{alert.triggered ? 'Hours alert' : 'Hours against the alerts'}</p>
      <ul>{lines.map((line) => <li key={line}>{line}</li>)}</ul>
      {scoped && <p className="text-xs">Hours shown count only the review groups you are assigned to. Whether an alert passed counts all of the worker&apos;s time.</p>}
      <p className="text-xs">An informational alert: it doesn&apos;t change pay, overtime or the decision.</p>
    </Alert>
  );
}

/** Where the shift's worked time went after mid-shift switches; the segments add up to the shift's worked time. */
function WorkCategorySegments({ workCategory }: { workCategory: TimekeepingShiftWorkCategory }) {
  return (
    <div className="space-y-1 rounded-md border p-3">
      <p className="font-medium">Work categories</p>
      <ul className="space-y-1">
        {workCategory.segments.map((segment) => (
          <li key={`${segment.started_at}-${segment.work_category_name}`} className="flex flex-wrap justify-between gap-2">
            <span>
              {segment.work_category_name}: {formatGuamInstant(segment.started_at)} to {segment.ended_at ? formatGuamInstant(segment.ended_at) : 'now'}
            </span>
            <span>{formatSecondsAsHours(segment.worked_seconds)}</span>
          </li>
        ))}
      </ul>
      {workCategory.switches.some((entry) => entry.capture_channel === 'manual_recovery') && (
        <p className="text-xs text-muted-foreground">
          {workCategory.switches.filter((entry) => entry.capture_channel === 'manual_recovery').map((entry) => (
            `${entry.actor_name ?? 'A reviewer'} recorded the switch to ${entry.to_work_category_name}: ${entry.reason ?? ''}`
          )).join(' · ')}
        </p>
      )}
    </div>
  );
}

/**
 * Whether a shift may join a bulk review. A shift the system closed at the
 * 12-hour mark has a guessed clock-out, so it needs a reviewer's correction
 * before anyone can approve it in bulk.
 */
function isBulkEligible(shift: TimekeepingShiftReviewItem): boolean {
  const uncorrectedAutoClose = Boolean(shift.auto_closure) && !shift.effective.corrected;
  return !shift.self_review_blocked && shift.status === 'completed' && !shift.period_lock && !uncorrectedAutoClose;
}

interface TimekeepingShiftReviewProps {
  /** A company-scoped time supervisor (#874) reviews through /supervisor and never records employer attestations. */
  audience?: 'staff' | 'supervisor';
  reviewsApi?: TimekeepingReviewsApi;
}

export default function TimekeepingShiftReview({ audience = 'staff', reviewsApi = timekeepingReviewsApi }: TimekeepingShiftReviewProps = {}) {
  const canAttest = audience === 'staff';
  // Period locks and employer exception attestations stay staff-only; both staff and supervisors can bulk review and undo approval batches (p3.09).
  const isStaff = audience === 'staff';
  const [workspace, setWorkspace] = useState<TimekeepingReviewWorkspace | null>(null);
  const [selectedShift, setSelectedShift] = useState<TimekeepingShiftReviewItem | null>(null);
  const [loading, setLoading] = useState(true);
  const [detailLoading, setDetailLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [switchedOff, setSwitchedOff] = useState(false);
  const [unauthorizedMessage, setUnauthorizedMessage] = useState('');
  const [error, setError] = useState('');
  const [conflictMessage, setConflictMessage] = useState('');
  const [feedback, setFeedback] = useState('');

  // Filters
  const [groupFilter, setGroupFilter] = useState('');
  const [statusFilter, setStatusFilter] = useState('all');
  const [exceptionsOnly, setExceptionsOnly] = useState(false);
  const [flagFilter, setFlagFilter] = useState<ReviewQueueFlag>('all');
  const [sortOrder, setSortOrder] = useState<ReviewQueueSort>('newest');
  const [pageCursors, setPageCursors] = useState<(string | undefined)[]>([undefined]);
  const pageCursor = pageCursors[pageCursors.length - 1];

  // Decision form state
  const [decisionStatus, setDecisionStatus] = useState<ShiftDecisionStatus>('approved');
  const [otStatus, setOtStatus] = useState<OvertimeAuthorizationStatus>('not_applicable');
  const [decisionReason, setDecisionReason] = useState('');

  // Correction form state
  const [corrClockIn, setCorrClockIn] = useState('');
  const [corrClockOut, setCorrClockOut] = useState('');
  const [corrPaidBreakMins, setCorrPaidBreakMins] = useState('0');
  const [corrUnpaidBreakMins, setCorrUnpaidBreakMins] = useState('0');
  const [corrClockInEdited, setCorrClockInEdited] = useState(false);
  const [corrClockOutEdited, setCorrClockOutEdited] = useState(false);
  const [corrPaidBreakEdited, setCorrPaidBreakEdited] = useState(false);
  const [corrUnpaidBreakEdited, setCorrUnpaidBreakEdited] = useState(false);
  const [corrReason, setCorrReason] = useState('');
  const [realBreakDrafts, setRealBreakDrafts] = useState<RealBreakDrafts>({});
  // Shown under the save button in reserved space, so feedback never moves the button (UI-07).
  const [correctionStatus, setCorrectionStatus] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);

  // Exception attestation form state
  const [attestType, setAttestType] = useState<'meal_waiver' | 'split_shift_emergency'>('meal_waiver');
  const [attestWorkDate, setAttestWorkDate] = useState('');
  const [attestRelatedShiftId, setAttestRelatedShiftId] = useState('');
  const [attestReason, setAttestReason] = useState('');
  const [attestEvidence, setAttestEvidence] = useState('');

  const [staleDecisionDraft, setStaleDecisionDraft] = useState<StaleDecisionDraft | null>(null);
  const [staleCorrectionDraft, setStaleCorrectionDraft] = useState<StaleCorrectionDraft | null>(null);
  const [refreshBlockedShiftId, setRefreshBlockedShiftId] = useState<string | null>(null);

  // Bulk review, reversible batches, locked-period override (p2.09, p3.09)
  const [selectedIds, setSelectedIds] = useState<Set<string>>(new Set());
  const [bulkStatus, setBulkStatus] = useState<'approved' | 'needs_correction' | null>(null);
  const [batchesRefreshToken, setBatchesRefreshToken] = useState(0);
  const [canCorrectLocked, setCanCorrectLocked] = useState(false);
  const [lockAcknowledged, setLockAcknowledged] = useState(false);

  const selectedShiftIdRef = useRef<string | null>(null);
  const selectionSeqRef = useRef(0);
  const workspaceSeqRef = useRef(0);
  const detailSeqRef = useRef(0);

  const hydrateFormsFromShift = useCallback((shift: TimekeepingShiftReviewItem) => {
    const currentStatus = shift.current_decision?.review_status;
    setDecisionStatus(
      currentStatus && currentStatus !== 'pending'
        ? currentStatus
        : (shift.status === 'completed' ? 'approved' : 'needs_correction'),
    );
    setOtStatus(
      shift.current_decision?.overtime_authorization_status
      ?? (shift.compensable_time.overtime_flagged ? 'pending' : 'not_applicable'),
    );
    setDecisionReason('');
    setCorrClockIn(toGuamLocalInput(shift.effective.clocked_in_at));
    setCorrClockOut(toGuamLocalInput(shift.effective.clocked_out_at));
    setCorrPaidBreakMins(formatBreakMinutesInput(shift.effective.paid_break_seconds));
    setCorrUnpaidBreakMins(formatBreakMinutesInput(shift.effective.unpaid_break_seconds));
    setCorrClockInEdited(false);
    setCorrClockOutEdited(false);
    setCorrPaidBreakEdited(false);
    setCorrUnpaidBreakEdited(false);
    setCorrReason('');
    setRealBreakDrafts(initialRealBreakDrafts(shift));
    setAttestWorkDate(shift.effective.clock_in_work_date);
    setAttestRelatedShiftId(findPendingSplitPairedShiftId(shift));
    setAttestType(
      shift.policy_summary.split_shift_emergency_pending_approval ? 'split_shift_emergency' : 'meal_waiver',
    );
    setAttestReason('');
    setAttestEvidence('');
    setLockAcknowledged(false);
  }, []);

  // Loads the history and authorization the queue rows leave out for the shift on screen, without
  // touching what the reviewer has typed into the forms.
  const loadSelectedDetail = useCallback(async (shiftId: string, selectionAtStart: number) => {
    const seq = ++detailSeqRef.current;
    const stale = () => seq !== detailSeqRef.current || selectionAtStart !== selectionSeqRef.current || selectedShiftIdRef.current !== shiftId;
    try {
      const res = await reviewsApi.getShiftDetail(shiftId);
      if (stale()) return;
      setSelectedShift(res.shift);
      setCanCorrectLocked(res.can_correct_locked_time === true);
    } catch (err) {
      if (stale()) return;
      if (err instanceof ApiError && (err.status === 403 || err.status === 404)) {
        setSelectedShift(null);
        setRefreshBlockedShiftId(shiftId);
        setError(err.message || 'This shift is no longer accessible in your review scope.');
      } else {
        setError(err instanceof Error ? `Could not load the shift history (${err.message}).` : 'Could not load the shift history.');
      }
    }
  }, [reviewsApi]);

  const loadWorkspace = useCallback(async (opts?: { preserveSelection?: boolean }) => {
    const reqSeq = ++workspaceSeqRef.current;
    const selectionAtStart = selectionSeqRef.current;
    setLoading(true);
    setError('');
    setSwitchedOff(false);
    setUnauthorizedMessage('');
    try {
      const data = await reviewsApi.getWorkspace({
        review_group_id: groupFilter || undefined,
        status: statusFilter !== 'all' ? statusFilter : undefined,
        exceptions_only: exceptionsOnly || undefined,
        flag: flagFilter,
        sort: sortOrder,
        ...(pageCursor ? { cursor: pageCursor } : {}),
      });
      if (reqSeq !== workspaceSeqRef.current) return;
      setWorkspace(data);
      setCanCorrectLocked(data.can_correct_locked_time === true);
      // A shift that stopped being eligible (locked, corrected away, closed by the system) leaves the selection.
      setSelectedIds((current) => new Set(data.shifts.filter((shift) => current.has(shift.id) && isBulkEligible(shift)).map((shift) => shift.id)));
      if (selectionAtStart !== selectionSeqRef.current) return;
      const currentId = opts?.preserveSelection ? selectedShiftIdRef.current : null;
      const nextShift = (currentId ? data.shifts.find((s) => s.id === currentId) : null) ?? data.shifts[0] ?? null;
      selectedShiftIdRef.current = nextShift?.id ?? null;
      setSelectedShift(nextShift);
      setStaleDecisionDraft(null);
      setStaleCorrectionDraft(null);
      setRefreshBlockedShiftId(null);
      if (nextShift) {
        hydrateFormsFromShift(nextShift);
        // The queue rows carry no history, so load the full detail for the shift now showing.
        void loadSelectedDetail(nextShift.id, selectionAtStart);
      }
    } catch (err) {
      if (reqSeq !== workspaceSeqRef.current) return;
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else if (err instanceof ApiError && err.status === 403) {
        setUnauthorizedMessage(err.message || 'You are not assigned to a review group for this company.');
      } else {
        setError(err instanceof Error ? err.message : 'Failed to load shift review queue.');
      }
    } finally {
      if (reqSeq === workspaceSeqRef.current) {
        setLoading(false);
      }
    }
  }, [exceptionsOnly, flagFilter, groupFilter, hydrateFormsFromShift, loadSelectedDetail, pageCursor, reviewsApi, sortOrder, statusFilter]);

  useEffect(() => {
    void loadWorkspace({ preserveSelection: true });
  }, [loadWorkspace]);

  const changeQueuePage = (cursors: (string | undefined)[]) => {
    ++workspaceSeqRef.current;
    ++selectionSeqRef.current;
    selectedShiftIdRef.current = null;
    setSelectedShift(null);
    setDetailLoading(false);
    setConflictMessage('');
    setFeedback('');
    setCorrectionStatus(null);
    setPageCursors(cursors);
  };

  const selectShift = async (shiftId: string) => {
    const reqSeq = ++selectionSeqRef.current;
    detailSeqRef.current += 1;
    if (selectedShiftIdRef.current !== shiftId) setSelectedShift(null);
    selectedShiftIdRef.current = shiftId;
    setDetailLoading(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    setCorrectionStatus(null);
    setStaleDecisionDraft(null);
    setStaleCorrectionDraft(null);
    setRefreshBlockedShiftId(null);
    try {
      const res = await reviewsApi.getShiftDetail(shiftId);
      if (reqSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== shiftId) return;
      setSelectedShift(res.shift);
      setCanCorrectLocked(res.can_correct_locked_time === true);
      hydrateFormsFromShift(res.shift);
    } catch (err) {
      if (reqSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== shiftId) return;
      if (err instanceof ApiError && (err.status === 403 || err.status === 404)) {
        setSelectedShift(null);
        setRefreshBlockedShiftId(shiftId);
        setError(err.message || 'This shift is no longer accessible in your review scope.');
      } else {
        setRefreshBlockedShiftId(shiftId);
        setError(err instanceof Error ? err.message : 'Failed to load shift detail.');
      }
    } finally {
      if (reqSeq === selectionSeqRef.current) {
        setDetailLoading(false);
      }
    }
  };

  const refreshAfterConflict = async (
    targetShiftId: string,
    targetSeq: number,
    conflictErrMessage: string,
    onFreshLoaded?: () => void,
  ) => {
    setConflictMessage(
      conflictErrMessage || 'This shift was updated by another reviewer. Inspect the latest evidence before saving.',
    );
    try {
      const fresh = await reviewsApi.getShiftDetail(targetShiftId);
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShiftId) {
        return;
      }
      detailSeqRef.current += 1;
      setRefreshBlockedShiftId(null);
      setSelectedShift(fresh.shift);
      setCanCorrectLocked(fresh.can_correct_locked_time === true);
      hydrateFormsFromShift(fresh.shift);
      onFreshLoaded?.();
    } catch (refreshErr) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShiftId) {
        return;
      }
      setRefreshBlockedShiftId(targetShiftId);
      if (refreshErr instanceof ApiError && (refreshErr.status === 403 || refreshErr.status === 404)) {
        setSelectedShift(null);
        setError(refreshErr.message || 'This shift is no longer available in your review scope. Submission is blocked.');
      } else {
        setError(
          refreshErr instanceof Error
            ? `Unable to refresh latest shift evidence (${refreshErr.message}). Submission is blocked until refresh succeeds.`
            : 'Unable to refresh latest shift evidence. Submission is blocked until refresh succeeds.',
        );
      }
    }
  };

  // A 409 period_locked means the lock appeared after the queue loaded. Pull the shift's current lock and
  // the reviewer's override right, so the acknowledgement shows without a reload; the forms stay as typed.
  const refreshLockState = async (shiftId: string, seq: number) => {
    try {
      const fresh = await reviewsApi.getShiftDetail(shiftId);
      if (seq !== selectionSeqRef.current || selectedShiftIdRef.current !== shiftId) return;
      detailSeqRef.current += 1;
      setSelectedShift(fresh.shift);
      setCanCorrectLocked(fresh.can_correct_locked_time === true);
    } catch {
      // The error already on screen stands; the next refresh picks the lock up.
    }
  };

  const handleDecisionSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift || !decisionReason.trim()) return;
    if (refreshBlockedShiftId === selectedShift.id) return;

    const targetShift = selectedShift;
    const targetSeq = selectionSeqRef.current;
    const submittedStatus = decisionStatus;
    const submittedOtStatus = otStatus;
    const submittedReason = decisionReason.trim();

    setSaving(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    try {
      const res = await reviewsApi.createDecision(targetShift.id, {
        action_key: generateReviewActionKey(`decide-${targetShift.id}`),
        review_status: submittedStatus,
        overtime_authorization_status: submittedOtStatus,
        reason: submittedReason,
        expected_correction_revision: targetShift.source_revision.correction_revision,
        expected_decision_number: targetShift.source_revision.decision_number,
        expected_revision_token: targetShift.source_revision.revision_token,
        ...(targetShift.period_lock && lockAcknowledged ? { locked_period_override: true } : {}),
      });
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      setStaleDecisionDraft(null);
      setRefreshBlockedShiftId(null);
      setSelectedShift(res.shift);
      hydrateFormsFromShift(res.shift);
      setFeedback(`Recorded review decision #${res.decision.decision_number} (${res.decision.review_status}).`);
      await loadWorkspace({ preserveSelection: true });
    } catch (err) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      if (reviewErrorCode(err) === 'period_locked') {
        setError(err instanceof Error ? err.message : 'This shift is in a locked period.');
        await refreshLockState(targetShift.id, targetSeq);
      } else if (err instanceof ApiError && err.status === 409) {
        await refreshAfterConflict(
          targetShift.id,
          targetSeq,
          err.message,
          () => {
            setStaleDecisionDraft({
              shiftId: targetShift.id,
              staleRevisionToken: targetShift.source_revision.revision_token,
              reviewStatus: submittedStatus,
              otStatus: submittedOtStatus,
              reason: submittedReason,
            });
          },
        );
      } else {
        setError(err instanceof Error ? err.message : 'Failed to save review decision.');
      }
    } finally {
      setSaving(false);
    }
  };

  // The exact recorded clock time (microseconds kept) until the reviewer edits the field.
  const exactClockIso = (shift: TimekeepingShiftReviewItem, which: 'in' | 'out'): string => {
    const recorded = which === 'in' ? shift.effective.clocked_in_at : shift.effective.clocked_out_at;
    const edited = which === 'in' ? corrClockInEdited : corrClockOutEdited;
    return !edited && recorded ? recorded : fromGuamLocalInput(which === 'in' ? corrClockIn : corrClockOut);
  };

  const buildCorrectionPreview = (shift: TimekeepingShiftReviewItem) => previewLongBreakCorrection({
    shift,
    drafts: realBreakDrafts,
    clockInIso: exactClockIso(shift, 'in'),
    clockOutIso: exactClockIso(shift, 'out'),
    paidOverrideSeconds: corrPaidBreakEdited ? breakMinutesToSeconds(corrPaidBreakMins) : null,
    unpaidOverrideSeconds: corrUnpaidBreakEdited ? breakMinutesToSeconds(corrUnpaidBreakMins) : null,
  });

  const handleCorrectionSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift || !corrReason.trim() || !corrClockIn || !corrClockOut) return;
    if (refreshBlockedShiftId === selectedShift.id) return;

    const targetShift = selectedShift;
    const targetSeq = selectionSeqRef.current;
    const draftSnapshot: StaleCorrectionDraft = {
      shiftId: targetShift.id,
      staleRevisionToken: targetShift.source_revision.revision_token,
      clockIn: corrClockIn,
      clockOut: corrClockOut,
      paidBreakMins: corrPaidBreakMins,
      unpaidBreakMins: corrUnpaidBreakMins,
      clockInEdited: corrClockInEdited,
      clockOutEdited: corrClockOutEdited,
      paidBreakEdited: corrPaidBreakEdited,
      unpaidBreakEdited: corrUnpaidBreakEdited,
      realBreaks: realBreakDrafts,
      reason: corrReason.trim(),
    };
    const preview = buildCorrectionPreview(targetShift);
    if (!preview.valid) return;

    setSaving(true);
    setCorrectionStatus(null);
    setError('');
    setFeedback('');
    setConflictMessage('');
    try {
      const submittedClockIn = exactClockIso(targetShift, 'in');
      const submittedClockOut = exactClockIso(targetShift, 'out');
      // Saved real breaks nobody touched are left out, so the server carries them forward verbatim.
      // Otherwise real breaks set both totals on the server, and [] clears earlier real breaks.
      const breakTotals = preview.carryForward
        ? {}
        : preview.usingRealBreaks
        ? { unpaid_meal_intervals: preview.intervals }
        : preview.clearing
        ? {
          unpaid_meal_intervals: [],
          ...(corrPaidBreakEdited ? { corrected_paid_break_seconds: breakMinutesToSeconds(corrPaidBreakMins) } : {}),
          ...(corrUnpaidBreakEdited ? { corrected_unpaid_break_seconds: breakMinutesToSeconds(corrUnpaidBreakMins) } : {}),
        }
        : {
          corrected_paid_break_seconds: !corrPaidBreakEdited
            ? targetShift.effective.paid_break_seconds
            : breakMinutesToSeconds(corrPaidBreakMins),
          corrected_unpaid_break_seconds: !corrUnpaidBreakEdited
            ? targetShift.effective.unpaid_break_seconds
            : breakMinutesToSeconds(corrUnpaidBreakMins),
        };

      const res = await reviewsApi.createCorrection(targetShift.id, {
        action_key: generateReviewActionKey(`correct-${targetShift.id}`),
        corrected_clocked_in_at: submittedClockIn,
        corrected_clocked_out_at: submittedClockOut,
        ...breakTotals,
        reason: draftSnapshot.reason,
        expected_correction_revision: targetShift.source_revision.correction_revision,
        expected_decision_number: targetShift.source_revision.decision_number,
        expected_revision_token: targetShift.source_revision.revision_token,
        ...(targetShift.period_lock && lockAcknowledged ? { locked_period_override: true } : {}),
      });
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      setStaleCorrectionDraft(null);
      setRefreshBlockedShiftId(null);
      setSelectedShift(res.shift);
      hydrateFormsFromShift(res.shift);
      setCorrectionStatus({
        tone: 'success',
        message: `Recorded shift correction revision #${res.correction.revision_number}. Original capture remains preserved.`,
      });
      await loadWorkspace({ preserveSelection: true });
    } catch (err) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      if (reviewErrorCode(err) === 'period_locked') {
        setError(err instanceof Error ? err.message : 'This shift is in a locked period.');
        await refreshLockState(targetShift.id, targetSeq);
      } else if (err instanceof ApiError && err.status === 409) {
        await refreshAfterConflict(
          targetShift.id,
          targetSeq,
          err.message,
          () => {
            setStaleCorrectionDraft(draftSnapshot);
          },
        );
      } else {
        setCorrectionStatus({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to record shift correction.' });
      }
    } finally {
      setSaving(false);
    }
  };

  const handleAttestSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift || !attestReason.trim() || !attestEvidence.trim()) return;
    if (refreshBlockedShiftId === selectedShift.id) return;
    if (attestType === 'split_shift_emergency' && attestRelatedShiftId.trim() === selectedShift.id) {
      setError('Paired shift ID must be the other shift in the split-shift pair, not the selected shift itself.');
      return;
    }

    const targetShift = selectedShift;
    const targetSeq = selectionSeqRef.current;

    setSaving(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    try {
      await reviewsApi.attestException(targetShift.id, {
        action_key: generateReviewActionKey(`attest-${targetShift.id}`),
        exception_type: attestType,
        reason: attestReason.trim(),
        evidence_summary: attestEvidence.trim(),
        expected_revision_token: targetShift.source_revision.revision_token,
        work_date: attestType === 'meal_waiver' ? attestWorkDate || undefined : undefined,
        related_shift_id: attestType === 'split_shift_emergency' ? attestRelatedShiftId.trim() || undefined : undefined,
      });
      const fresh = await reviewsApi.getShiftDetail(targetShift.id);
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      setSelectedShift(fresh.shift);
      hydrateFormsFromShift(fresh.shift);
      setFeedback('Recorded employer exception attestation.');
      await loadWorkspace({ preserveSelection: true });
    } catch (err) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      if (err instanceof ApiError && err.status === 409
        && err.data && typeof err.data === 'object' && 'code' in err.data && err.data.code === 'stale_review_revision') {
        await refreshAfterConflict(
          targetShift.id,
          targetSeq,
          'The evidence changed. Review the updated shift before entering a new attestation.',
        );
      } else {
        setError(err instanceof Error ? err.message : 'Failed to record employer attestation.');
      }
    } finally {
      setSaving(false);
    }
  };

  const reapplyStaleDecisionDraft = () => {
    if (!staleDecisionDraft || !selectedShift || staleDecisionDraft.shiftId !== selectedShift.id) return;
    setDecisionStatus(staleDecisionDraft.reviewStatus);
    setOtStatus(staleDecisionDraft.otStatus);
    setDecisionReason(staleDecisionDraft.reason);
    setStaleDecisionDraft(null);
    setConflictMessage('');
  };

  const reapplyStaleCorrectionDraft = () => {
    if (!staleCorrectionDraft || !selectedShift || staleCorrectionDraft.shiftId !== selectedShift.id) return;
    if (staleCorrectionDraft.clockInEdited) {
      setCorrClockIn(staleCorrectionDraft.clockIn);
      setCorrClockInEdited(true);
    }
    if (staleCorrectionDraft.clockOutEdited) {
      setCorrClockOut(staleCorrectionDraft.clockOut);
      setCorrClockOutEdited(true);
    }
    if (staleCorrectionDraft.paidBreakEdited) {
      setCorrPaidBreakMins(staleCorrectionDraft.paidBreakMins);
      setCorrPaidBreakEdited(true);
    }
    if (staleCorrectionDraft.unpaidBreakEdited) {
      setCorrUnpaidBreakMins(staleCorrectionDraft.unpaidBreakMins);
      setCorrUnpaidBreakEdited(true);
    }
    setRealBreakDrafts((current) => {
      const next = { ...current };
      for (const [id, draft] of Object.entries(staleCorrectionDraft.realBreaks)) {
        if (draft.touched && id in next) next[id] = draft;
      }
      return next;
    });
    setCorrReason(staleCorrectionDraft.reason);
    setStaleCorrectionDraft(null);
    setConflictMessage('');
  };

  const isMutationBlocked = Boolean(
    selectedShift && (saving || selectedShift.self_review_blocked || refreshBlockedShiftId === selectedShift.id),
  );
  // A locked period blocks routine review; the authorized route needs the acknowledgement.
  const lockBlocked = Boolean(selectedShift?.period_lock && !(canCorrectLocked && lockAcknowledged));

  const eligibleOnPage = workspace?.shifts.filter(isBulkEligible) ?? [];
  const selectedItems = (workspace?.shifts ?? [])
    .filter((shift) => selectedIds.has(shift.id))
    .map((shift) => ({
      shift_id: shift.id,
      expected_correction_revision: shift.source_revision.correction_revision,
      expected_decision_number: shift.source_revision.decision_number,
      expected_revision_token: shift.source_revision.revision_token,
      label: `${shift.employee?.full_name || `Subject #${shift.clock_subject_id}`} · ${shift.effective.clock_in_work_date}`,
    }));
  const toggleSelected = (shiftId: string, checked: boolean) => {
    setSelectedIds((current) => {
      const next = new Set(current);
      if (checked) next.add(shiftId); else next.delete(shiftId);
      return next;
    });
  };

  const longBreakSources = selectedShift?.long_break_corrections ?? [];
  const correctionPreview = selectedShift ? buildCorrectionPreview(selectedShift) : null;
  const breakTotalsFromPreview = Boolean(correctionPreview && (correctionPreview.usingRealBreaks || correctionPreview.clearing));
  const realBreaksStaleEdited = Boolean(
    staleCorrectionDraft && Object.values(staleCorrectionDraft.realBreaks).some((draft) => draft.touched),
  );

  const updateRealBreak = (sourceBreakId: string, change: Partial<RealBreakDrafts[string]>) => {
    setRealBreakDrafts((current) => ({
      ...current,
      [sourceBreakId]: {
        ...current[sourceBreakId],
        ...change,
        ...('start' in change ? { startEdited: true } : {}),
        ...('end' in change ? { endEdited: true } : {}),
        touched: true,
      },
    }));
  };

  if (switchedOff) {
    return (
      <div className="space-y-4">
        <h1 className="text-2xl font-semibold">Shift review &amp; corrections</h1>
        <Alert tone="warning">
          {audience === 'supervisor'
            ? 'Team time review is not switched on for this company yet.'
            : 'Timekeeping phone clock is switched off for this company. Enable the demo switch before rehearsing manager shift review.'}
        </Alert>
      </div>
    );
  }

  if (unauthorizedMessage) {
    return (
      <div className="space-y-4">
        <h1 className="text-2xl font-semibold">Shift review &amp; corrections</h1>
        <Alert tone="error">
          {unauthorizedMessage}
        </Alert>
      </div>
    );
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 className="text-2xl font-semibold">Shift review &amp; corrections</h1>
          <p className="text-sm text-muted-foreground">
            Review assigned workers&apos; shifts and exceptions in Pacific/Guam time. Original punches and prior decisions are preserved append-only.
          </p>
        </div>
        <Button variant="outline" size="sm" onClick={() => void loadWorkspace({ preserveSelection: true })} disabled={loading || detailLoading || saving}>
          Refresh queue
        </Button>
      </div>

      {error && <Alert tone="error">{error}</Alert>}
      {conflictMessage && (
        <Alert tone="warning">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <span>{conflictMessage}</span>
            {selectedShift && refreshBlockedShiftId === selectedShift.id && (
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={() => void selectShift(selectedShift.id)}
                disabled={detailLoading}
              >
                Retry refresh
              </Button>
            )}
          </div>
        </Alert>
      )}
      {feedback && <Alert tone="success">{feedback}</Alert>}

      {workspace && (
        <>
          <section aria-label="Current page summary" className="grid grid-cols-2 gap-3 md:grid-cols-4">
            <Card>
              <CardContent className="pt-4">
                <p className="text-xs text-muted-foreground">Shifts on this page</p>
                <p className="text-2xl font-semibold">{workspace.summary.total_shifts}</p>
              </CardContent>
            </Card>
            <Card>
              <CardContent className="pt-4">
                <p className="text-xs text-muted-foreground">Pending review</p>
                <p className="text-2xl font-semibold">{workspace.summary.pending_count}</p>
              </CardContent>
            </Card>
            <Card>
              <CardContent className="pt-4">
                <p className="text-xs text-muted-foreground">Exceptions flagged</p>
                <p className="text-2xl font-semibold">{workspace.summary.exceptions_count}</p>
              </CardContent>
            </Card>
            <Card>
              <CardContent className="pt-4">
                <p className="text-xs text-muted-foreground">Overtime flagged</p>
                <p className="text-2xl font-semibold">{workspace.summary.overtime_flagged_count}</p>
              </CardContent>
            </Card>
          </section>

          {isStaff && <PeriodLocksPanel onChanged={() => void loadWorkspace({ preserveSelection: true })} />}

          <ReviewBatchesPanel
            reviewsApi={reviewsApi}
            refreshToken={batchesRefreshToken}
            onUndone={() => void loadWorkspace({ preserveSelection: true })}
          />

          <Card>
            <CardContent className="flex items-center gap-3 overflow-x-auto pt-4 [&>*]:shrink-0" data-scroll-row>
              <label className="flex items-center gap-2 text-sm">
                <span>Review group</span>
                <select
                  aria-label="Filter by review group"
                  className="h-9 rounded-md border bg-background px-2 text-sm"
                  value={groupFilter}
                  onChange={(e) => {
                    changeQueuePage([undefined]);
                    setGroupFilter(e.target.value);
                  }}
                >
                  <option value="">All assigned groups</option>
                  {workspace.assigned_review_groups.map((group) => (
                    <option key={group.id} value={String(group.id)}>
                      {group.name}
                    </option>
                  ))}
                </select>
              </label>

              <label className="flex items-center gap-2 text-sm">
                <span>Review status</span>
                <select
                  aria-label="Filter by review status"
                  className="h-9 rounded-md border bg-background px-2 text-sm"
                  value={statusFilter}
                  onChange={(e) => {
                    changeQueuePage([undefined]);
                    setStatusFilter(e.target.value);
                  }}
                >
                  <option value="all">All statuses</option>
                  <option value="pending">Pending</option>
                  <option value="approved">Approved</option>
                  <option value="denied">Denied</option>
                  <option value="needs_correction">Needs correction</option>
                </select>
              </label>

              <label className="flex items-center gap-2 text-sm">
                <input
                  type="checkbox"
                  checked={exceptionsOnly}
                  onChange={(e) => {
                    changeQueuePage([undefined]);
                    setExceptionsOnly(e.target.checked);
                  }}
                />
                <span>Exceptions only</span>
              </label>

              <label className="flex items-center gap-2 text-sm">
                <span>Show</span>
                <select
                  aria-label="Filter by flag"
                  className="h-9 rounded-md border bg-background px-2 text-sm"
                  value={flagFilter}
                  onChange={(e) => {
                    changeQueuePage([undefined]);
                    setFlagFilter(e.target.value as ReviewQueueFlag);
                  }}
                >
                  {FLAG_OPTIONS.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                </select>
              </label>

              <label className="flex items-center gap-2 text-sm">
                <span>Sort</span>
                <select
                  aria-label="Sort order"
                  className="h-9 rounded-md border bg-background px-2 text-sm"
                  value={sortOrder}
                  onChange={(e) => {
                    changeQueuePage([undefined]);
                    setSortOrder(e.target.value as ReviewQueueSort);
                  }}
                >
                  <option value="newest">Newest first</option>
                  <option value="oldest">Oldest first</option>
                </select>
              </label>
            </CardContent>
          </Card>

          <div className="grid gap-6 lg:grid-cols-12">
            <Card className="lg:col-span-5">
              <CardHeader className="space-y-2">
                <CardTitle>Assigned review queue</CardTitle>
                {/* Always rendered so selecting a shift never moves the queue (UI-07). */}
                <div className="flex items-center gap-2 overflow-x-auto text-sm [&>*]:shrink-0" data-scroll-row aria-label="Bulk review">
                  <label className="flex items-center gap-2">
                    <input
                      type="checkbox"
                      aria-label="Select every eligible shift on this page"
                      checked={eligibleOnPage.length > 0 && eligibleOnPage.every((shift) => selectedIds.has(shift.id))}
                      disabled={eligibleOnPage.length === 0}
                      onChange={(e) => setSelectedIds(e.target.checked ? new Set(eligibleOnPage.map((shift) => shift.id)) : new Set())}
                    />
                    <span>{selectedIds.size} selected</span>
                  </label>
                  <Button type="button" size="sm" disabled={selectedIds.size === 0} onClick={() => setBulkStatus('approved')}>
                    Approve selected
                  </Button>
                  <Button type="button" size="sm" variant="outline" disabled={selectedIds.size === 0} onClick={() => setBulkStatus('needs_correction')}>
                    Send back selected
                  </Button>
                </div>
              </CardHeader>
              <CardContent className="space-y-2">
                {loading ? (
                  <p role="status" className="py-3 text-sm text-muted-foreground">Loading review queue…</p>
                ) : workspace.shifts.length === 0 ? (
                  <p className="text-sm text-muted-foreground">
                    {workspace.pagination?.next_cursor
                      ? `No matching shifts on this page. Check ${sortOrder === 'oldest' ? 'newer' : 'older'} shifts to continue.`
                      : 'No shifts match the current filters on this page.'}
                  </p>
                ) : (
                  <ul className="divide-y">
                    {workspace.shifts.map((shift) => {
                      const isSelected = selectedShift?.id === shift.id;
                      return (
                        <li key={shift.id} className="flex items-start gap-2 py-2">
                          <input
                            type="checkbox"
                            className="mt-3"
                            aria-label={`Select ${shift.employee?.full_name || `subject ${shift.clock_subject_id}`} on ${shift.effective.clock_in_work_date}`}
                            checked={selectedIds.has(shift.id)}
                            disabled={!isBulkEligible(shift)}
                            title={shift.auto_closure && !shift.effective.corrected ? 'Correct the automatic close before approving it in bulk.' : undefined}
                            onChange={(e) => toggleSelected(shift.id, e.target.checked)}
                          />
                          <button
                            type="button"
                            className={`w-full rounded-md p-2 text-left transition ${
                              isSelected ? 'bg-accent/50 ring-1 ring-primary' : 'hover:bg-muted/50'
                            }`}
                            onClick={() => void selectShift(shift.id)}
                          >
                            <div className="flex items-center justify-between gap-2">
                              <span className="font-medium text-sm">
                                {shift.employee?.full_name || `Subject #${shift.clock_subject_id}`}
                              </span>
                              <Badge variant={REVIEW_STATUS_BADGE[shift.current_review_status] ?? 'default'}>
                                {shift.current_review_status}
                              </Badge>
                            </div>
                            <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-muted-foreground">
                              <span>{shift.effective.clock_in_work_date}</span>
                              <span>·</span>
                              <span>{formatSecondsAsHours(shift.compensable_time.known_compensable_worked_seconds)}</span>
                              {shift.review_group && (
                                <>
                                  <span>·</span>
                                  <span>{shift.review_group.name}</span>
                                </>
                              )}
                              {shift.auto_approved && <Badge variant="info">Auto-approved</Badge>}
                              {shift.effective.corrected && <Badge variant="default">Corrected r{shift.source_revision.correction_revision}</Badge>}
                              {shift.has_exceptions && <Badge variant="warning">Exception</Badge>}
                              {shift.location_flagged && <Badge variant="warning">Location</Badge>}
                              {shift.compensable_time.overtime_flagged && <Badge variant="warning">OT</Badge>}
                              {shift.stuck && <Badge variant="danger">Stuck</Badge>}
                              {shift.auto_closure && <Badge variant="warning">Closed automatically</Badge>}
                              {shift.period_lock && <Badge variant="outline">Locked period</Badge>}
                              {shift.hours_alert?.triggered && <Badge variant="warning">Hours alert</Badge>}
                              {(shift.work_category?.switches.length ?? 0) > 0 && <Badge variant="outline">Switched work</Badge>}
                              <AttendanceBadge attendance={shift.attendance} />
                            </div>
                          </button>
                        </li>
                      );
                    })}
                  </ul>
                )}
                {(pageCursors.length > 1 || workspace.pagination?.next_cursor) && (
                  <div className="flex justify-between gap-2 border-t pt-3">
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      disabled={loading || pageCursors.length === 1}
                      onClick={() => changeQueuePage(pageCursors.slice(0, -1))}
                    >
                      {sortOrder === 'oldest' ? 'Older shifts' : 'Newer shifts'}
                    </Button>
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      disabled={loading || !workspace.pagination?.next_cursor}
                      onClick={() => {
                        const cursor = workspace.pagination?.next_cursor;
                        if (cursor) changeQueuePage([...pageCursors, cursor]);
                      }}
                    >
                      {sortOrder === 'oldest' ? 'Newer shifts' : 'Older shifts'}
                    </Button>
                  </div>
                )}
              </CardContent>
            </Card>

            <div className="space-y-4 lg:col-span-7">
              {detailLoading ? (
                <Card>
                  <CardContent className="py-8 text-center text-sm text-muted-foreground">Loading shift evidence…</CardContent>
                </Card>
              ) : !selectedShift ? (
                <Card>
                  <CardContent className="py-8 text-center text-sm text-muted-foreground">
                    Select a shift from your assigned review queue to inspect evidence and record decisions.
                  </CardContent>
                </Card>
              ) : (
                <>
                  <Card>
                    <CardHeader className="flex flex-row items-center justify-between gap-2">
                      <div>
                        <CardTitle>
                          {selectedShift.employee?.full_name || `Subject #${selectedShift.clock_subject_id}`} — Shift #{selectedShift.id}
                        </CardTitle>
                        <p className="text-xs text-muted-foreground">
                          Revision token: {selectedShift.source_revision.revision_token} · Group: {selectedShift.review_group?.name || 'Unassigned'} · Timezone: {selectedShift.effective.timezone}
                        </p>
                      </div>
                      <div className="flex items-center gap-2">
                        {selectedShift.auto_approved && <Badge variant="info">Auto-approved</Badge>}
                        <Badge variant={REVIEW_STATUS_BADGE[selectedShift.current_review_status] ?? 'default'}>
                          {selectedShift.current_review_status}
                        </Badge>
                      </div>
                    </CardHeader>
                    <CardContent className="space-y-4 text-sm">
                      {selectedShift.auto_approved && selectedShift.current_decision && (
                        <Alert tone="info">
                          Approved automatically as an ordinary shift on {formatGuamInstant(selectedShift.current_decision.decided_at)}. {selectedShift.current_decision.reason}
                        </Alert>
                      )}
                      {selectedShift.self_review_blocked && (
                        <Alert tone="warning">
                          Self-review is prohibited: another authorized reviewer in this review group must decide or correct your own shift.
                        </Alert>
                      )}

                      {selectedShift.stuck && (
                        <Alert tone="warning">
                          Open more than 12 hours without a clock-out. The system closes it into review at the 12-hour mark, or a reviewer can clock the worker out on Who&apos;s working.
                        </Alert>
                      )}
                      {selectedShift.auto_closure && (
                        <Alert tone="warning">
                          <p className="font-medium">Closed automatically by the system</p>
                          <p>
                            Open {selectedShift.auto_closure.threshold_hours} hours without a clock-out, so it was closed at {formatGuamInstant(selectedShift.auto_closure.closed_at)} (Guam time) for review.
                            Correct it to the time the worker actually stopped.
                          </p>
                          {selectedShift.auto_closure.required_details_missing && (
                            <p>It is missing its {selectedShift.auto_closure.missing_details.join(' and ')}, so it is also listed in Work details &amp; Unassigned.</p>
                          )}
                          <AutoCloseOutcome closure={selectedShift.auto_closure} />
                        </Alert>
                      )}
                      {selectedShift.hours_alert && <HoursAlertSummary alert={selectedShift.hours_alert} />}
                      {selectedShift.work_category && selectedShift.work_category.switches.length > 0 && (
                        <WorkCategorySegments workCategory={selectedShift.work_category} />
                      )}
                      {selectedShift.period_lock && (
                        <Alert tone="warning">
                          <p>
                            This shift is in the locked period {selectedShift.period_lock.starts_on} to {selectedShift.period_lock.ends_on}.
                            {canCorrectLocked ? ' Acknowledge the lock below to make an authorized correction.' : ' Ask an organization admin to correct it or unlock the period.'}
                          </p>
                          {canCorrectLocked && (
                            <label className="mt-2 flex items-center gap-2">
                              <input
                                type="checkbox"
                                checked={lockAcknowledged}
                                onChange={(e) => setLockAcknowledged(e.target.checked)}
                              />
                              <span>I am making an authorized change to locked time. It is recorded with my name and reason.</span>
                            </label>
                          )}
                        </Alert>
                      )}

                      {selectedShift.attendance && (
                        <div className="flex flex-wrap items-center gap-2" data-testid="shift-attendance">
                          <span className="text-xs font-medium uppercase text-muted-foreground">Attendance</span>
                          <AttendanceBadge attendance={selectedShift.attendance} />
                          <span className="text-xs text-muted-foreground">
                            {selectedShift.attendance.status === 'unscheduled'
                              ? (selectedShift.attendance.unscheduled_review_required
                                ? 'No shift was scheduled. Confirm this time was approved before approving the shift.'
                                : 'No shift was scheduled; the worker has Flexible hours, so no schedule review is needed.')
                              : selectedShift.attendance.minutes_from_scheduled_start !== null
                                ? `${Math.abs(selectedShift.attendance.minutes_from_scheduled_start)} min ${selectedShift.attendance.minutes_from_scheduled_start < 0 ? 'before' : 'after'} the scheduled start`
                                : ''}
                          </span>
                        </div>
                      )}

                      <div className="grid gap-3 md:grid-cols-2">
                        <div className="rounded-md border p-3">
                          <p className="font-medium text-xs uppercase text-muted-foreground">Original capture (immutable)</p>
                          <p className="mt-1">In: {selectedShift.original.clocked_in_at}</p>
                          <p>Out: {selectedShift.original.clocked_out_at || 'Still active'}</p>
                          <p>Worked: {formatSecondsAsHours(selectedShift.original.worked_seconds)}</p>
                          <p className="text-xs text-muted-foreground">
                            Source: {selectedShift.entry_source} · Work date: {selectedShift.original.clock_in_work_date}
                          </p>
                        </div>

                        <div className="rounded-md border p-3">
                          <p className="font-medium text-xs uppercase text-muted-foreground">
                            Effective compensable time {selectedShift.effective.corrected ? `(Correction r${selectedShift.source_revision.correction_revision})` : '(Original)'}
                          </p>
                          <p className="mt-1 font-semibold">
                            Known compensable worked: {formatSecondsAsHours(selectedShift.compensable_time.known_compensable_worked_seconds)}
                          </p>
                          <p>
                            {selectedShift.compensable_time.weekly_totals_scope === 'review_group_scoped'
                              ? 'Review-group workweek subtotal'
                              : 'Workweek total'}
                            {': '}{formatSecondsAsHours(selectedShift.compensable_time.weekly_worked_seconds)}
                            {selectedShift.compensable_time.weekly_overtime_seconds > 0 && (
                              <> ({formatSecondsAsHours(selectedShift.compensable_time.weekly_overtime_seconds)} OT)</>
                            )}
                          </p>
                          {selectedShift.compensable_time.weekly_totals_scope === 'review_group_scoped' && (
                            <p className="text-xs text-muted-foreground">
                              The subtotal excludes shifts outside your assigned groups.
                            </p>
                          )}
                          <p className="text-xs text-muted-foreground">
                            OT decision: {OT_STATUS_LABEL[selectedShift.compensable_time.overtime_authorization_status]}
                          </p>
                          <p className="mt-1 text-xs text-muted-foreground">{selectedShift.compensable_time.notice}</p>
                        </div>
                      </div>

                      <div className="rounded-md border p-3 text-xs space-y-1">
                        <p className="font-medium uppercase text-muted-foreground">Pay-policy facts</p>
                        <p>
                          Workweek starts: {WEEKDAY_NAMES[selectedShift.pay_policy.workweek.starts_on_weekday] ?? 'Sunday'} ({selectedShift.pay_policy.workweek.workweek_started_on}, {selectedShift.pay_policy.workweek.confirmation_status})
                        </p>
                        <p>
                          {audience === 'supervisor' || selectedShift.pay_policy.work_profile.overtime_review_applies !== undefined ? (
                            <>
                              Overtime review: {selectedShift.pay_policy.work_profile.overtime_review_applies ? 'Applies' : 'Not required'} ({selectedShift.pay_policy.work_profile.confirmation_status || 'unconfirmed'})
                            </>
                          ) : (
                            <>
                              Work profile: {selectedShift.pay_policy.work_profile.pay_basis || 'unconfirmed'} · OT status: {selectedShift.pay_policy.work_profile.overtime_status} ({selectedShift.pay_policy.work_profile.confirmation_status || 'unconfirmed'})
                            </>
                          )}
                        </p>
                      </div>

                      <OriginalShiftEvidence key={selectedShift.id} shift={selectedShift} />

                      {selectedShift.exceptions.length > 0 && (
                        <div className="rounded-md border p-3 space-y-2">
                          <p className="font-medium text-xs uppercase text-muted-foreground">Recorded exceptions &amp; attestations</p>
                          <ul className="space-y-1 text-xs">
                            {selectedShift.exceptions.map((exc) => (
                              <li key={exc.id} className="rounded bg-muted/40 p-2">
                                <span className="font-medium">{exceptionTypeLabel(exc.exception_type)}</span> ({exc.authority_kind}) — {exc.reason}
                                <span className="block text-muted-foreground">
                                  Evidence: {exc.evidence_summary} · By: {exc.actor_name ?? exc.actor_label ?? 'Unknown'}
                                </span>
                              </li>
                            ))}
                          </ul>
                        </div>
                      )}
                    </CardContent>
                  </Card>

                  <Card>
                    <CardHeader>
                      <CardTitle>Record review decision</CardTitle>
                    </CardHeader>
                    <CardContent className="space-y-3">
                      {staleDecisionDraft && staleDecisionDraft.shiftId === selectedShift.id && (
                        <Alert tone="warning">
                          <div className="space-y-2 text-xs">
                            <p className="font-medium">
                              Preserved stale decision draft (from earlier revision {staleDecisionDraft.staleRevisionToken})
                            </p>
                            <p>
                              Status: {staleDecisionDraft.reviewStatus} · OT: {staleDecisionDraft.otStatus} · Reason: {staleDecisionDraft.reason}
                            </p>
                            <p className="text-muted-foreground">
                              Review the updated shift evidence above before reapplying or entering a new decision.
                            </p>
                            <div className="flex flex-wrap gap-2">
                              <Button
                                type="button"
                                variant="outline"
                                size="sm"
                                onClick={reapplyStaleDecisionDraft}
                                disabled={isMutationBlocked}
                              >
                                Reapply decision draft to latest revision
                              </Button>
                              <Button
                                type="button"
                                variant="outline"
                                size="sm"
                                onClick={() => setStaleDecisionDraft(null)}
                              >
                                Dismiss draft
                              </Button>
                            </div>
                          </div>
                        </Alert>
                      )}
                      <form className="space-y-3" onSubmit={(e) => void handleDecisionSubmit(e)}>
                        <div className="grid gap-3 sm:grid-cols-2">
                          <label className="space-y-1 text-sm">
                            <span>Review status</span>
                            <select
                              aria-label="Review decision status"
                              className="h-9 w-full rounded-md border bg-background px-2 text-sm"
                              value={decisionStatus}
                              disabled={isMutationBlocked}
                              onChange={(e) => setDecisionStatus(e.target.value as ShiftDecisionStatus)}
                            >
                              <option value="approved">Approved</option>
                              <option value="denied">Denied</option>
                              <option value="needs_correction">Needs correction</option>
                            </select>
                          </label>

                          <label className="space-y-1 text-sm">
                            <span>Overtime authorization</span>
                            <select
                              aria-label="Overtime authorization status"
                              className="h-9 w-full rounded-md border bg-background px-2 text-sm"
                              value={otStatus}
                              disabled={isMutationBlocked}
                              onChange={(e) => setOtStatus(e.target.value as OvertimeAuthorizationStatus)}
                            >
                              <option value="not_applicable">Not applicable</option>
                              <option value="pending">Pending authorization</option>
                              <option value="approved">Authorized</option>
                              <option value="denied_unauthorized">Denied (unauthorized OT; worked time stays compensable)</option>
                            </select>
                          </label>
                        </div>

                        <label className="block space-y-1 text-sm">
                          <span>Decision reason</span>
                          <Input
                            aria-label="Decision reason"
                            placeholder="Explain the review or overtime authorization decision"
                            value={decisionReason}
                            disabled={isMutationBlocked}
                            onChange={(e) => setDecisionReason(e.target.value)}
                          />
                        </label>

                        <Button
                          type="submit"
                          disabled={isMutationBlocked || lockBlocked || !decisionReason.trim()}
                        >
                          Save decision
                        </Button>
                      </form>
                    </CardContent>
                  </Card>

                  {selectedShift.status === 'completed' && (
                    <Card>
                      <CardHeader>
                        <CardTitle>Record append-only shift correction</CardTitle>
                      </CardHeader>
                      <CardContent className="space-y-3">
                        {staleCorrectionDraft && staleCorrectionDraft.shiftId === selectedShift.id && (
                          <Alert tone="warning">
                            <div className="space-y-2 text-xs">
                              <p className="font-medium">
                                Preserved stale correction draft (from earlier revision {staleCorrectionDraft.staleRevisionToken})
                              </p>
                              <p>
                                Reason: {staleCorrectionDraft.reason}
                                {staleCorrectionDraft.clockInEdited ? ` · Clock-in: ${staleCorrectionDraft.clockIn}` : ''}
                                {staleCorrectionDraft.clockOutEdited ? ` · Clock-out: ${staleCorrectionDraft.clockOut}` : ''}
                                {staleCorrectionDraft.paidBreakEdited ? ` · Paid break: ${staleCorrectionDraft.paidBreakMins}m` : ''}
                                {staleCorrectionDraft.unpaidBreakEdited ? ` · Unpaid break: ${staleCorrectionDraft.unpaidBreakMins}m` : ''}
                                {realBreaksStaleEdited ? ' · Real break time edited' : ''}
                              </p>
                              <p className="text-muted-foreground">
                                Review the updated shift evidence above before reapplying your edited fields to the latest revision.
                              </p>
                              <div className="flex flex-wrap gap-2">
                                <Button
                                  type="button"
                                  variant="outline"
                                  size="sm"
                                  onClick={reapplyStaleCorrectionDraft}
                                  disabled={isMutationBlocked}
                                >
                                  Reapply correction draft to latest revision
                                </Button>
                                <Button
                                  type="button"
                                  variant="outline"
                                  size="sm"
                                  onClick={() => setStaleCorrectionDraft(null)}
                                >
                                  Dismiss draft
                                </Button>
                              </div>
                            </div>
                          </Alert>
                        )}
                        <form className="space-y-3" onSubmit={(e) => void handleCorrectionSubmit(e)}>
                          <div className="grid gap-3 sm:grid-cols-2">
                            <label className="space-y-1 text-sm">
                              <span>Corrected clock-in (Pacific/Guam)</span>
                              <Input
                                type="datetime-local"
                                step={1}
                                aria-label="Corrected clock-in"
                                value={corrClockIn}
                                disabled={isMutationBlocked}
                                onChange={(e) => {
                                  setCorrClockIn(e.target.value);
                                  setCorrClockInEdited(true);
                                }}
                              />
                            </label>
                            <label className="space-y-1 text-sm">
                              <span>Corrected clock-out (Pacific/Guam)</span>
                              <Input
                                type="datetime-local"
                                step={1}
                                aria-label="Corrected clock-out"
                                value={corrClockOut}
                                disabled={isMutationBlocked}
                                onChange={(e) => {
                                  setCorrClockOut(e.target.value);
                                  setCorrClockOutEdited(true);
                                }}
                              />
                            </label>
                            <label className="space-y-1 text-sm">
                              <span>Paid break minutes</span>
                              <Input
                                type="number"
                                min={0}
                                step="any"
                                aria-label="Paid break minutes"
                                value={breakTotalsFromPreview && correctionPreview && (correctionPreview.usingRealBreaks || !corrPaidBreakEdited)
                                  ? formatBreakMinutesInput(correctionPreview.paidSeconds)
                                  : corrPaidBreakMins}
                                readOnly={Boolean(correctionPreview?.usingRealBreaks)}
                                title={correctionPreview?.usingRealBreaks ? 'Set by the real break time below' : undefined}
                                disabled={isMutationBlocked}
                                onChange={(e) => {
                                  setCorrPaidBreakMins(e.target.value);
                                  setCorrPaidBreakEdited(true);
                                }}
                              />
                            </label>
                            <label className="space-y-1 text-sm">
                              <span>Unpaid break minutes</span>
                              <Input
                                type="number"
                                min={0}
                                step="any"
                                aria-label="Unpaid break minutes"
                                value={breakTotalsFromPreview && correctionPreview && (correctionPreview.usingRealBreaks || !corrUnpaidBreakEdited)
                                  ? formatBreakMinutesInput(correctionPreview.unpaidSeconds)
                                  : corrUnpaidBreakMins}
                                readOnly={Boolean(correctionPreview?.usingRealBreaks)}
                                title={correctionPreview?.usingRealBreaks ? 'Set by the real break time below' : undefined}
                                disabled={isMutationBlocked}
                                onChange={(e) => {
                                  setCorrUnpaidBreakMins(e.target.value);
                                  setCorrUnpaidBreakEdited(true);
                                }}
                              />
                            </label>
                          </div>

                          {longBreakSources.length > 0 && correctionPreview && (
                            <fieldset className="space-y-3 rounded-md border p-3" aria-describedby="real-break-help">
                              <legend className="px-1 text-sm font-medium">Real break time</legend>
                              <p id="real-break-help" className="text-xs text-muted-foreground">
                                This break ran past its limit, so it was saved as paid. If the worker really took an unpaid meal,
                                enter when it started and ended. The rest of the break counts as work.
                              </p>
                              {longBreakSources.map((source, index) => {
                                const draft = realBreakDrafts[source.source_break_id];
                                if (!draft) return null;
                                const label = BREAK_TYPE_WORDS[source.break_type] ?? 'Break';
                                const fieldsDisabled = isMutationBlocked || !draft.enabled;
                                const problem = correctionPreview.problems[source.source_break_id];
                                // With several flagged breaks, each field's name says which break it belongs to.
                                const nameSuffix = longBreakSources.length > 1 ? `, break ${index + 1}` : '';
                                const fieldName = (visible: string) => (nameSuffix ? `${visible}${nameSuffix}` : undefined);
                                const titleId = `real-break-${source.source_break_id}-title`;
                                return (
                                  <div
                                    key={source.source_break_id}
                                    role="group"
                                    aria-labelledby={titleId}
                                    className="space-y-2"
                                    data-testid={`real-break-${source.source_break_id}`}
                                  >
                                    <label className="flex items-start gap-2 text-sm">
                                      <input
                                        type="checkbox"
                                        className="mt-1 h-4 w-4"
                                        checked={draft.enabled}
                                        disabled={isMutationBlocked}
                                        onChange={(e) => updateRealBreak(source.source_break_id, { enabled: e.target.checked })}
                                      />
                                      <span id={titleId}>
                                        Take the real meal off this {label.toLowerCase()}: recorded {formatGuamTime(source.started_at)} to{' '}
                                        {formatGuamTime(source.ended_at)} ({formatDurationWords(source.duration_seconds)})
                                      </span>
                                    </label>
                                    <div className="grid gap-3 sm:grid-cols-3">
                                      <label className="space-y-1 text-sm">
                                        <span>Real break start (Pacific/Guam)</span>
                                        <Input
                                          type="datetime-local"
                                          step={1}
                                          aria-label={fieldName('Real break start (Pacific/Guam)')}
                                          value={draft.start}
                                          disabled={fieldsDisabled}
                                          onChange={(e) => updateRealBreak(source.source_break_id, { start: e.target.value })}
                                        />
                                      </label>
                                      <label className="space-y-1 text-sm">
                                        <span>Real break end (Pacific/Guam)</span>
                                        <Input
                                          type="datetime-local"
                                          step={1}
                                          aria-label={fieldName('Real break end (Pacific/Guam)')}
                                          value={draft.end}
                                          disabled={fieldsDisabled}
                                          onChange={(e) => updateRealBreak(source.source_break_id, { end: e.target.value })}
                                        />
                                      </label>
                                      <label className="space-y-1 text-sm">
                                        <span>How you know they did no work</span>
                                        <select
                                          aria-label={fieldName('How you know they did no work')}
                                          className="flex h-10 w-full rounded-md border border-input bg-background px-3 py-2 text-sm"
                                          value={draft.reliefBasis}
                                          disabled={fieldsDisabled}
                                          onChange={(e) => updateRealBreak(source.source_break_id, { reliefBasis: e.target.value as MealReliefBasis })}
                                        >
                                          <option value="confirmed_with_worker">I confirmed it with the worker</option>
                                          <option value="worker_answer_at_kiosk" disabled={!source.worker_said_relieved}>
                                            {source.worker_said_relieved
                                              ? 'The worker said so at the time clock'
                                              : 'The worker said so at the time clock (not recorded)'}
                                          </option>
                                        </select>
                                      </label>
                                    </div>
                                    <p
                                      className="min-h-9 text-xs text-red-700"
                                      aria-live="polite"
                                      data-testid={`real-break-problem-${source.source_break_id}`}
                                    >
                                      {draft.enabled ? (problem ?? '') : ''}
                                    </p>
                                  </div>
                                );
                              })}
                              <dl className="grid grid-cols-3 gap-2 rounded-md bg-muted/50 p-2 text-sm" data-testid="correction-preview">
                                <div>
                                  <dt className="text-xs text-muted-foreground">Paid breaks</dt>
                                  <dd className="font-medium">{formatDurationWords(correctionPreview.paidSeconds)}</dd>
                                </div>
                                <div>
                                  <dt className="text-xs text-muted-foreground">Unpaid meals</dt>
                                  <dd className="font-medium">{formatDurationWords(correctionPreview.unpaidSeconds)}</dd>
                                </div>
                                <div>
                                  <dt className="text-xs text-muted-foreground">Worked</dt>
                                  <dd className="font-medium">{formatDurationWords(correctionPreview.workedSeconds)}</dd>
                                </div>
                              </dl>
                            </fieldset>
                          )}

                          <label className="block space-y-1 text-sm">
                            <span>Correction reason</span>
                            <Input
                              aria-label="Correction reason"
                              placeholder="Explain why the worked interval or break totals are being corrected"
                              value={corrReason}
                              disabled={isMutationBlocked}
                              onChange={(e) => setCorrReason(e.target.value)}
                            />
                          </label>

                          <Button
                            type="submit"
                            variant="outline"
                            disabled={
                              isMutationBlocked || lockBlocked || !corrReason.trim() || !corrClockIn || !corrClockOut
                              || correctionPreview?.valid === false
                            }
                          >
                            Record correction
                          </Button>
                          <p
                            role="status"
                            aria-live="polite"
                            data-testid="correction-status"
                            className={`min-h-10 text-sm ${correctionStatus?.tone === 'error' ? 'text-red-700' : 'text-emerald-700'}`}
                          >
                            {correctionStatus?.message ?? ''}
                          </p>
                        </form>
                      </CardContent>
                    </Card>
                  )}

                  {canAttest && (Boolean(selectedShift.policy_summary.meal_waiver_pending_employer_attestation)
                    || Boolean(selectedShift.policy_summary.split_shift_emergency_pending_approval)) && (
                    <Card>
                      <CardHeader>
                        <CardTitle>Employer exception attestation</CardTitle>
                      </CardHeader>
                      <CardContent>
                        <form className="space-y-3" onSubmit={(e) => void handleAttestSubmit(e)}>
                          <div className="grid gap-3 sm:grid-cols-2">
                            <label className="space-y-1 text-sm">
                              <span>Exception type</span>
                              <select
                                aria-label="Attestation exception type"
                                className="h-9 w-full rounded-md border bg-background px-2 text-sm"
                                value={attestType}
                                disabled={isMutationBlocked}
                                onChange={(e) => setAttestType(e.target.value as 'meal_waiver' | 'split_shift_emergency')}
                              >
                                <option value="meal_waiver">Meal waiver</option>
                                <option value="split_shift_emergency">Split-shift extraordinary emergency</option>
                              </select>
                            </label>
                            {attestType === 'meal_waiver' ? (
                              <label className="space-y-1 text-sm">
                                <span>Guam work date</span>
                                <Input
                                  aria-label="Attestation work date"
                                  value={attestWorkDate}
                                  disabled={isMutationBlocked}
                                  onChange={(e) => setAttestWorkDate(e.target.value)}
                                />
                              </label>
                            ) : (
                              <label className="space-y-1 text-sm">
                                <span>Paired shift ID</span>
                                <Input
                                  aria-label="Attestation paired shift ID"
                                  value={attestRelatedShiftId}
                                  disabled={isMutationBlocked}
                                  onChange={(e) => setAttestRelatedShiftId(e.target.value)}
                                />
                              </label>
                            )}
                          </div>
                          <Input
                            aria-label="Attestation reason"
                            placeholder="Employer attestation reason"
                            value={attestReason}
                            disabled={isMutationBlocked}
                            onChange={(e) => setAttestReason(e.target.value)}
                          />
                          <Input
                            aria-label="Attestation evidence summary"
                            placeholder="Supporting documentation summary"
                            value={attestEvidence}
                            disabled={isMutationBlocked}
                            onChange={(e) => setAttestEvidence(e.target.value)}
                          />
                          <Button
                            type="submit"
                            variant="outline"
                            disabled={isMutationBlocked || !attestReason.trim() || !attestEvidence.trim()}
                          >
                            Record employer attestation
                          </Button>
                        </form>
                      </CardContent>
                    </Card>
                  )}

                  {selectedShift.history && <ShiftHistory events={selectedShift.history} />}

                  <Card>
                    <CardHeader>
                      <CardTitle>Audit trail: prior decisions &amp; corrections</CardTitle>
                    </CardHeader>
                    <CardContent className="space-y-4 text-xs">
                      <div>
                        <p className="font-medium uppercase text-muted-foreground">Review decisions ({selectedShift.decisions.length})</p>
                        {selectedShift.decisions.length === 0 ? (
                          <p className="mt-1 text-muted-foreground">No decisions recorded yet.</p>
                        ) : (
                          <ul className="mt-1 space-y-1.5">
                            {selectedShift.decisions.map((dec) => (
                              <li key={dec.id} className="rounded border p-2">
                                <span className="font-medium">Decision #{dec.decision_number}</span> — {dec.review_status}
                                {dec.decision_source === 'auto_approval' && ' (auto-approved)'}
                                {dec.decision_source === 'bulk_batch' && dec.review_batch_id && ` (batch #${dec.review_batch_id})`}
                                {dec.decision_source === 'batch_undo' && dec.review_batch_id && ` (undo batch #${dec.review_batch_id})`}
                                {' '}· OT: {dec.overtime_authorization_status} · Compensable: {formatSecondsAsHours(dec.compensable_worked_seconds)} (rev {dec.target_source_revision})
                                <span className="block text-muted-foreground">
                                  Reason: {dec.reason} · By: {dec.actor_name || (dec.decision_source === 'auto_approval' ? 'System (auto-approval)' : `User #${dec.actor_user_id}`)} at {dec.decided_at}
                                </span>
                              </li>
                            ))}
                          </ul>
                        )}
                      </div>

                      <div>
                        <p className="font-medium uppercase text-muted-foreground">Corrections ({selectedShift.corrections.length})</p>
                        {selectedShift.corrections.length === 0 ? (
                          <p className="mt-1 text-muted-foreground">No corrections recorded yet.</p>
                        ) : (
                          <ul className="mt-1 space-y-1.5">
                            {selectedShift.corrections.map((corr) => (
                              <li key={corr.id} className="rounded border p-2">
                                <span className="font-medium">Revision #{corr.revision_number}</span> — Worked: {formatSecondsAsHours(corr.corrected_worked_seconds)} ({corr.corrected_clocked_in_at} → {corr.corrected_clocked_out_at})
                                <span className="block text-muted-foreground">
                                  Reason: {corr.reason} · By: {corr.actor_name || `User #${corr.actor_user_id}`} at {corr.recorded_at}
                                </span>
                              </li>
                            ))}
                          </ul>
                        )}
                      </div>
                    </CardContent>
                  </Card>
                </>
              )}
            </div>
          </div>
        </>
      )}

      <BulkReviewDialog
        open={bulkStatus !== null}
        status={bulkStatus ?? 'approved'}
        items={selectedItems}
        reviewsApi={reviewsApi}
        onClose={(changed) => {
          setBulkStatus(null);
          if (changed) {
            setSelectedIds(new Set());
            setBatchesRefreshToken((token) => token + 1);
            void loadWorkspace({ preserveSelection: true });
          }
        }}
      />
    </div>
  );
}

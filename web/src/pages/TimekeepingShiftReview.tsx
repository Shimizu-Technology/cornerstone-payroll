import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type KeyboardEvent } from 'react';
import { useInRouterContext, useSearchParams } from 'react-router';
import { BarChart3, Check, ClipboardCheck, Clock, RefreshCw, SlidersHorizontal } from 'lucide-react';
import { ActionFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { AttendanceBadge } from '@/components/timekeeping/AttendanceBadge';
import { ShortLunchNote } from '@/components/timekeeping/ShortLunchNote';
import { BulkReviewDialog, ReviewBatchesPanel, SingleUndoNotice } from '@/components/timekeeping/ShiftReviewExtras';
import { ShiftChangeRequestsPanel } from '@/components/timekeeping/ShiftChangeRequestsPanel';
import { WhosInNowSection, WhosInNowStrip } from '@/components/timekeeping/WhosInNow';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { useOptionalSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { EXPORT_CONFIRM_MISSING, isExportAcknowledgementRequired } from '@/lib/work-line-corrections';
import {
  readReviewFilters,
  reviewFilterStorageKey,
  thisWorkweek,
  updateStoredReviewFilters,
  writeReviewFilters,
  type ReviewDateFilter,
} from '@/lib/review-filter-memory';
import { formatDateRange } from '@/lib/display-date';
import { useGuamToday } from '@/lib/useGuamToday';
import { ApiError, getActiveCompanyId } from '@/services/api';
import {
  initialRealBreakDrafts,
  keptPaidBreakIds,
  keptPaidDraftsChanged,
  previewLongBreakCorrection,
  realBreakDraftsChanged,
  type RealBreakDrafts,
} from '@/lib/long-break-correction';
import {
  formatSecondsAsHours,
  BULK_REVIEW_LIMIT,
  generateReviewActionKey,
  isStaleReviewConflict,
  reviewErrorCode,
  timekeepingReviewsApi,
  clientTimekeepingReviewsApi,
  type TimekeepingReviewBatchItem,
  type OvertimeAuthorizationStatus,
  type ReviewQueueFlag,
  type ReviewQueueSort,
  type ShiftDecisionStatus,
  type ShiftReviewStatus,
  type TimekeepingReviewsApi,
  type TimekeepingReviewWorkspace,
  type TimekeepingShiftReviewItem,
} from '@/services/timekeeping-reviews';
import {
  timekeepingWorkforceExportsApi,
  clientTimekeepingWorkforceExportsApi,
  type TimekeepingWorkforceExportsApi,
} from '@/services/timekeeping-workforce-exports';
import {
  getClientWhosWorking,
  staffTimekeepingTodayApi,
  supervisorTimekeepingTodayApi,
  type WhosWorkingBoardData,
  type WhosWorkingShiftRow,
} from '@/services/timekeeping-today';
import { clientCutoffApi, staffCutoffApi, supervisorCutoffApi, type TimekeepingCutoffApi } from '@/services/timekeeping-cutoff';
import { TimeLockPanel } from '@/components/timekeeping/TimeLockPanel';
import { ClockOutDialog } from '@/components/timekeeping/ClockOutDialog';
import { breakRulesFrom, clockOutFor, clockOutSavedMessage, clockOutTargetFrom, type ClockOutApi, type ClockOutTarget } from '@/services/timekeeping-supervisor-clock-out';
import TimekeepingWorkforceExports from './TimekeepingWorkforceExports';
import {
  ShiftFixDrawer,
  type StaleCorrectionDraft,
  type StaleDecisionDraft,
} from './timekeeping-review/ShiftFixDrawer';
import {
  breakMinutesToSeconds,
  canApproveOvertime,
  canOneClickApprove,
  decisionReasonRequired,
  endsAtWorkerEnteredStop,
  shiftExceptionBadgeLabels,
  findPendingSplitPairedShiftId,
  formatBreakMinutesInput,
  formatGuamClockTime,
  formatGuamWorkDate,
  formatShiftBreakSummary,
  formatShiftLabel,
  fromGuamLocalInput,
  humanizeStatus,
  hasUnsettledLongBreak,
  isBulkApproveEligible,
  isBreakInputChanged,
  isBulkReviewEligible,
  isClockInputChanged,
  isOvertimeWaiting,
  isShiftStillClockedIn,
  isShiftToDo,
  OT_STATUS_LABEL,
  parseValidBreakMinutes,
  needsReapproval,
  policyAttentionReasons,
  shiftStatusBadge,
  shiftStatusLabel,
  shiftNeedsAttention,
  weeklyOvertimeSummaries,
  shiftSourceLabel,
  stillClockedInNames,
  toGuamLocalInput,
  workerDisplayName,
  workerEnteredStop,
  workerAvatarTone,
  workerInitials,
} from './timekeeping-review/review-formatters';

/** Bulk review and reversible batches are optional on a custom reviews API; the page hides what it lacks. */
type ReviewBatchApiKey = 'bulkDecide' | 'listBatches' | 'undoBatch' | 'listChangeRequests' | 'approveChangeRequest' | 'rejectChangeRequest';

interface TimekeepingShiftReviewProps {
  /** A company-scoped time supervisor (#874) reviews through /supervisor and never records employer attestations. */
  audience?: 'staff' | 'supervisor' | 'client';
  reviewsApi?: Omit<TimekeepingReviewsApi, ReviewBatchApiKey> & Partial<Pick<TimekeepingReviewsApi, ReviewBatchApiKey>>;
  exportsApi?: TimekeepingWorkforceExportsApi;
  /** The active cutoff and its notice (#879); hidden while the company doesn't use cutoffs. */
  cutoffApi?: TimekeepingCutoffApi;
  /** Where "See everyone" opens the full live board. Staff get their company's Today page by default. */
  todayPath?: string;
  /** Clocks out a worker who forgot, from the shift panel or who's in now. */
  clockOut?: ClockOutApi;
}

type ReviewWorkspaceTab = 'review' | 'report';

const WORKSPACE_TABS: ReadonlyArray<{ id: ReviewWorkspaceTab; label: string }> = [
  { id: 'review', label: 'Review shifts' },
  { id: 'report', label: 'Hours report' },
];

function resolveWorkspaceTab(tabParam: string | null, allowReportTab: boolean): ReviewWorkspaceTab {
  return allowReportTab && tabParam === 'report' ? 'report' : 'review';
}

const SHIFT_REVIEW_POLL_MS = 30_000;
// Approval refusals the server words with what to do next (Timekeeping::ShiftReview#refuse_unsettled_approval!).
const UNSETTLED_REFUSAL_CODES = new Set(['unsettled_long_break', 'uncorrected_auto_closure']);

type ReviewStatusFilter = 'all' | 'needs_review' | ShiftReviewStatus;

const VALID_STATUS_FILTERS = new Set<ReviewStatusFilter>([
  'all',
  'needs_review',
  'pending',
  'needs_correction',
  'approved',
  'denied',
]);

const VALID_FLAG_FILTERS = new Set<ReviewQueueFlag>([
  'all',
  'stuck',
  'auto_closed',
  'unscheduled',
  'staff_assisted',
  'exceptions',
  'overtime',
  'hours_alert',
  'missing_category',
]);

// "To do" is everything still open (waiting, needs a fix, or approved with the overtime unanswered), the same
// shifts Today and the cutoff count; "Waiting" is only shifts nobody has decided yet.
const STATUS_FILTER_CHIPS: ReadonlyArray<{ value: ReviewStatusFilter; label: string; help: string }> = [
  { value: 'needs_review', label: 'To do', help: 'Every shift nobody has finished with.' },
  { value: 'pending', label: 'Waiting', help: 'Shifts nobody has decided yet, or that changed after they were approved.' },
  { value: 'needs_correction', label: 'Needs a fix', help: 'Shifts sent back for a fix.' },
  { value: 'approved', label: 'Approved', help: 'Shifts with approved hours. Any with overtime still waiting are in To do too.' },
  { value: 'denied', label: 'Denied', help: 'Shifts that were denied.' },
  { value: 'all', label: 'All', help: 'Every shift on this page.' },
];

// The server takes its counts before it narrows by these, and after it narrows by every other reason.
const FLAGS_APPLIED_AFTER_COUNTS: ReadonlySet<ReviewQueueFlag> = new Set(['exceptions', 'overtime', 'hours_alert']);

const FLAG_FILTER_OPTIONS: ReadonlyArray<{ value: ReviewQueueFlag; label: string }> = [
  { value: 'all', label: 'Any reason' },
  { value: 'stuck', label: 'Open more than 12 hours' },
  { value: 'auto_closed', label: 'Closed automatically' },
  { value: 'unscheduled', label: 'Not on the schedule' },
  { value: 'staff_assisted', label: 'Clocked in or out by someone else' },
  { value: 'exceptions', label: 'Has alerts' },
  { value: 'overtime', label: 'Overtime' },
  { value: 'hours_alert', label: 'Hours alert' },
  { value: 'missing_category', label: 'No job picked' },
];

/** Finished and still waiting, as the server counts it. A shift still clocked in can't be approved yet. */
const isWaitingShift = (shift: TimekeepingShiftReviewItem) =>
  shift.status === 'completed' && shift.current_review_status === 'pending';
const isOpenShift = (shift: TimekeepingShiftReviewItem) => shift.status === 'working' || shift.status === 'on_break';

/**
 * Moves one saved shift between the counts until the list reloads. The counts cover shifts a filter
 * hides, so they can't be recounted from the list on screen.
 */
function moveShiftInSummary(
  summary: TimekeepingReviewWorkspace['summary'],
  previous: TimekeepingShiftReviewItem,
  updated: TimekeepingShiftReviewItem,
): TimekeepingReviewWorkspace['summary'] {
  const moved = (count: number, belongs: (shift: TimekeepingShiftReviewItem) => boolean) =>
    Math.max(0, count + Number(belongs(updated)) - Number(belongs(previous)));
  return {
    ...summary,
    pending_count: moved(summary.pending_count, isWaitingShift),
    ...(summary.open_count === undefined ? {} : { open_count: moved(summary.open_count, isOpenShift) }),
    ...(summary.needs_attention_count === undefined ? {} : { needs_attention_count: moved(summary.needs_attention_count, shiftNeedsAttention) }),
    ...(summary.overtime_waiting_count === undefined ? {} : { overtime_waiting_count: moved(summary.overtime_waiting_count, isOvertimeWaiting) }),
    approved_count: moved(summary.approved_count, (shift) => shift.current_review_status === 'approved'),
    denied_count: moved(summary.denied_count, (shift) => shift.current_review_status === 'denied'),
    needs_correction_count: moved(summary.needs_correction_count, (shift) => shift.current_review_status === 'needs_correction'),
  };
}

/** Whether a shift belongs in a Review shifts status list, as the server picks them. */
function shiftInStatusList(shift: TimekeepingShiftReviewItem, status: ReviewStatusFilter): boolean {
  if (status === 'all') return true;
  if (status === 'needs_review') return isShiftToDo(shift);
  return shift.current_review_status === status;
}

/** What's left to do comes first. A link that names a reason (Today's) lists every shift with it. */
function defaultStatus(flag: string | null | undefined): ReviewStatusFilter {
  return flag ? 'all' : 'needs_review';
}

/** Which list a reload asks for: the filters, dates, sort and page. */
function reviewQueryKey(
  group: string, status: string, exceptionsOnly: boolean, flag: string, sort: string, cursor: string | undefined, dates = '',
): string {
  return [group, status, exceptionsOnly ? '1' : '0', flag, sort, cursor ?? '', dates].join('|');
}

export default function TimekeepingShiftReview(props: TimekeepingShiftReviewProps = {}) {
  const inRouter = useInRouterContext();
  if (inRouter) {
    return <TimekeepingShiftReviewWithRouter {...props} />;
  }
  return <TimekeepingShiftReviewStandalone {...props} />;
}

function TimekeepingShiftReviewWithRouter(props: TimekeepingShiftReviewProps) {
  const allowReportTab = props.audience !== 'supervisor';
  const [searchParams, setSearchParams] = useSearchParams();
  const activeTab = resolveWorkspaceTab(searchParams.get('tab'), allowReportTab);

  const handleSelectTab = useCallback(
    (nextTab: ReviewWorkspaceTab) => {
      if (!allowReportTab || nextTab === activeTab) return;
      setSearchParams((current) => {
        const next = new URLSearchParams(current);
        if (nextTab === 'report') {
          next.set('tab', 'report');
        } else {
          next.delete('tab');
        }
        return next;
      });
    },
    [activeTab, allowReportTab, setSearchParams],
  );

  const initialStatus = searchParams.get('status') ?? '';
  const initialFlag = searchParams.get('flag') ?? '';

  return (
    <TimekeepingShiftReviewContent
      {...props}
      activeTab={activeTab}
      onSelectTab={handleSelectTab}
      initialStatus={initialStatus}
      initialFlag={initialFlag}
    />
  );
}

function TimekeepingShiftReviewStandalone(props: TimekeepingShiftReviewProps) {
  const allowReportTab = props.audience !== 'supervisor';
  const [tab, setTab] = useState<ReviewWorkspaceTab>('review');
  const activeTab: ReviewWorkspaceTab = allowReportTab ? tab : 'review';

  const handleSelectTab = useCallback(
    (nextTab: ReviewWorkspaceTab) => {
      if (!allowReportTab || nextTab === activeTab) return;
      setTab(nextTab);
    },
    [activeTab, allowReportTab],
  );

  return (
    <TimekeepingShiftReviewContent
      {...props}
      activeTab={activeTab}
      onSelectTab={handleSelectTab}
      initialStatus=""
      initialFlag=""
    />
  );
}

interface TimekeepingShiftReviewContentProps extends TimekeepingShiftReviewProps {
  activeTab: ReviewWorkspaceTab;
  onSelectTab: (tab: ReviewWorkspaceTab) => void;
  initialStatus: string;
  initialFlag: string;
}

function TimekeepingShiftReviewContent({
  audience = 'staff',
  reviewsApi = audience === 'client' ? clientTimekeepingReviewsApi : timekeepingReviewsApi,
  exportsApi = audience === 'client' ? clientTimekeepingWorkforceExportsApi : timekeepingWorkforceExportsApi,
  cutoffApi = audience === 'supervisor' ? supervisorCutoffApi : audience === 'client' ? clientCutoffApi : staffCutoffApi,
  todayPath,
  activeTab,
  onSelectTab,
  initialStatus,
  initialFlag,
  clockOut: clockOutApi,
}: TimekeepingShiftReviewContentProps) {
  const clockOut = useMemo(() => clockOutApi ?? clockOutFor(audience), [audience, clockOutApi]);
  const [clockOutTarget, setClockOutTarget] = useState<ClockOutTarget | null>(null);
  const clockOutReturnRef = useRef<HTMLElement | null>(null);
  const canAttest = audience !== 'supervisor';
  // Period locks and employer attestations stay staff-only; every audience can bulk review and undo approval batches (p3.09).
  const canBulkReview = typeof reviewsApi.bulkDecide === 'function';
  const showReportTab = audience !== 'supervisor';
  const [workspace, setWorkspace] = useState<TimekeepingReviewWorkspace | null>(null);
  const [selectedShift, setSelectedShift] = useState<TimekeepingShiftReviewItem | null>(null);
  const [requestedShiftId, setRequestedShiftId] = useState<string | null>(null);
  const [drawerOpen, setDrawerOpen] = useState(false);
  const [loading, setLoading] = useState(true);
  const [detailLoading, setDetailLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [approvingShiftIds, setApprovingShiftIds] = useState<Set<string>>(() => new Set());
  const [switchedOff, setSwitchedOff] = useState(false);
  const [unauthorizedMessage, setUnauthorizedMessage] = useState('');
  const [unauthorizedCode, setUnauthorizedCode] = useState<string | null>(null);
  // The Time lock card said this person can't lock time after all (the server decides).
  const [timeLockUnavailable, setTimeLockUnavailable] = useState(false);
  const markTimeLockUnavailable = useCallback(() => setTimeLockUnavailable(true), []);
  const { activeCompany } = useCompany();
  // Organization admins may always lock time (Timekeeping::LockAuthority); others need a grant (can_lock_time).
  const lockTimeByRole = useOptionalSelectedCompanyCapability('manage_time_tracking_lock');
  const [error, setError] = useState('');
  const [conflictMessage, setConflictMessage] = useState('');
  const [feedback, setFeedback, feedbackAttempt] = useFeedbackState('');

  // Filters. Coming back to this page (in the same tab) brings back the last filters and scroll
  // place, unless the link itself names a filter (Today's links, emails).
  const signedInUserId = useOptionalAuth()?.user?.id ?? null;
  const filterStorageKey = reviewFilterStorageKey(audience, getActiveCompanyId(), signedInUserId);
  const [savedFilters] = useState(() => (initialStatus || initialFlag ? null : readReviewFilters(filterStorageKey)));
  const [searchQuery, setSearchQuery] = useState(savedFilters?.search ?? '');
  const [groupFilter, setGroupFilter] = useState(savedFilters?.group ?? '');
  const [statusFilter, setStatusFilter] = useState<ReviewStatusFilter>(() => {
    const requested = initialStatus || savedFilters?.status || '';
    return VALID_STATUS_FILTERS.has(requested as ReviewStatusFilter) ? (requested as ReviewStatusFilter) : defaultStatus(initialFlag);
  });
  const [exceptionsOnly, setExceptionsOnly] = useState(savedFilters?.exceptionsOnly === true);
  const [flagFilter, setFlagFilter] = useState<ReviewQueueFlag>(() => {
    const requested = initialFlag || savedFilters?.flag || '';
    return VALID_FLAG_FILTERS.has(requested as ReviewQueueFlag) ? (requested as ReviewQueueFlag) : 'all';
  });
  const [sortOrder, setSortOrder] = useState<ReviewQueueSort>(
    savedFilters?.sort === 'oldest' ? 'oldest' : 'newest',
  );
  const narrowingCount = [searchQuery.trim() !== '', groupFilter !== '', flagFilter !== 'all'].filter(Boolean).length;
  // Phones only. Opens by itself when the page starts with one on, so nobody misses why shifts are left out.
  const [filtersOpen, setFiltersOpen] = useState(narrowingCount > 0);
  const [dateFilter, setDateFilter] = useState<ReviewDateFilter>(savedFilters?.dates ?? 'all');
  const guamToday = useGuamToday();
  const [pageCursors, setPageCursors] = useState<(string | undefined)[]>([undefined]);
  const pageCursor = pageCursors[pageCursors.length - 1];
  const [workweekStartsOn, setWorkweekStartsOn] = useState(0);
  const weekRange = useMemo(() => thisWorkweek(guamToday, workweekStartsOn), [guamToday, workweekStartsOn]);
  const dateRange = dateFilter === 'this_week' ? weekRange : null;
  const datesKey = dateRange ? `${dateRange.from}..${dateRange.to}` : '';

  useEffect(() => {
    writeReviewFilters(filterStorageKey, {
      group: groupFilter, status: statusFilter, exceptionsOnly, flag: flagFilter, sort: sortOrder, dates: dateFilter, search: searchQuery,
    });
  }, [filterStorageKey, groupFilter, statusFilter, exceptionsOnly, flagFilter, sortOrder, dateFilter, searchQuery]);

  // The scroll place is saved on the way out and given back once the list is on screen again.
  const restoreScrollRef = useRef(savedFilters?.scrollY ?? 0);
  useEffect(() => () => {
    if (typeof window !== 'undefined') updateStoredReviewFilters(filterStorageKey, { scrollY: window.scrollY });
  }, [filterStorageKey]);
  const lastAppliedQueryRef = useRef(`${initialStatus}|${initialFlag}`);
  const workspaceLoaded = workspace !== null;
  useEffect(() => {
    if (!workspaceLoaded || restoreScrollRef.current <= 0 || typeof window === 'undefined') return;
    const y = restoreScrollRef.current;
    restoreScrollRef.current = 0;
    window.requestAnimationFrame(() => window.scrollTo({ top: y }));
  }, [workspaceLoaded]);

  useEffect(() => {
    const key = `${initialStatus}|${initialFlag}`;
    if (key === lastAppliedQueryRef.current) return;
    lastAppliedQueryRef.current = key;
    setStatusFilter(
      VALID_STATUS_FILTERS.has(initialStatus as ReviewStatusFilter) ? (initialStatus as ReviewStatusFilter) : defaultStatus(initialFlag),
    );
    setFlagFilter(
      VALID_FLAG_FILTERS.has(initialFlag as ReviewQueueFlag) ? (initialFlag as ReviewQueueFlag) : 'all',
    );
    if (initialFlag) setFiltersOpen(true);
    setPageCursors([undefined]);
  }, [initialStatus, initialFlag]);

  // Bulk review & locked-period state (p2.09 + p1.18c)
  const [selectedIds, setSelectedIds] = useState<Set<string>>(() => new Set());
  // Shifts a refused bulk approval named (they changed, or can't be saved as loaded). The next list
  // refresh unchecks them, so none is approved again unseen, and says which ones to look at first.
  const bulkRefusedRef = useRef<Map<string, string>>(new Map());
  const [uncheckedAfterRefusal, setUncheckedAfterRefusal] = useState<Map<string, string>>(() => new Map());
  // Drops shifts from the "Unchecked ... because it changed" note once the reviewer acts on them.
  const forgetUnchecked = useCallback((ids: Iterable<string>) => {
    const list = Array.from(ids);
    if (list.length === 0) return;
    setUncheckedAfterRefusal((current) => {
      if (!list.some((id) => current.has(id))) return current;
      const next = new Map(current);
      list.forEach((id) => next.delete(id));
      return next;
    });
  }, []);
  // A different filter, sort or page shows other shifts, so the note about the old list goes away.
  useEffect(() => {
    setUncheckedAfterRefusal((current) => (current.size === 0 ? current : new Map()));
  }, [groupFilter, statusFilter, exceptionsOnly, flagFilter, sortOrder, pageCursor, datesKey]);
  const [bulkStatus, setBulkStatus] = useState<'approved' | 'needs_correction' | null>(null);
  const [batchesRefreshToken, setBatchesRefreshToken] = useState(0);
  const [knownShiftLabels, setKnownShiftLabels] = useState<Map<string, string>>(() => new Map());
  // Bumped after every saved decision, edit, confirmation or undo, so the cutoff card recounts.
  const [panelRefreshToken, setPanelRefreshToken] = useState(0);
  const refreshPanels = () => setPanelRefreshToken((token) => token + 1);
  // The last single approval saved as an undoable 1-shift batch (AP-5), with who and which day.
  const [singleUndo, setSingleUndo] = useState<{ batch: TimekeepingReviewBatchItem; label: string } | null>(null);
  // Returns whether the notice is shown; it confirms the save itself.
  const offerSingleUndo = (batch: TimekeepingReviewBatchItem | undefined, shift: TimekeepingShiftReviewItem, what = 'shift'): boolean => {
    const offered = Boolean(batch?.reversible && batch.review_status === 'approved' && typeof reviewsApi.undoBatch === 'function'
      && batch.undo_expires_at && Date.parse(batch.undo_expires_at) > Date.now());
    if (!batch || !offered) return false;
    setSingleUndo({ batch, label: `${workerDisplayName(shift)}'s ${what} (${formatGuamWorkDate(shift.effective.clock_in_work_date)})` });
    return true;
  };
  // The toast floats over the undo notice, so only one of them is ever on screen.
  // An approval whose notice gives way to a toast can still be undone under Recent approvals.
  const showSavedFeedback = (message: string): void => {
    setSingleUndo(null);
    setFeedback(message);
  };
  const [canCorrectLocked, setCanCorrectLocked] = useState(false);
  const [lockAcknowledged, setLockAcknowledged] = useState(false);
  const [periodLockDialogOpen, setPeriodLockDialogOpen] = useState(false);

  // Decision form state
  const [decisionStatus, setDecisionStatus] = useState<ShiftDecisionStatus>('approved');
  const [otStatus, setOtStatus] = useState<OvertimeAuthorizationStatus>('not_applicable');
  const [decisionStatusEdited, setDecisionStatusEdited] = useState(false);
  const [otStatusEdited, setOtStatusEdited] = useState(false);
  const [decisionReason, setDecisionReason] = useState('');

  // Correction form state
  const [corrClockIn, setCorrClockIn] = useState('');
  const [corrClockOut, setCorrClockOut] = useState('');
  const [corrPaidBreakMins, setCorrPaidBreakMins] = useState('0');
  const [corrUnpaidBreakMins, setCorrUnpaidBreakMins] = useState('0');
  const [corrClockInTouched, setCorrClockInTouched] = useState(false);
  const [corrClockOutTouched, setCorrClockOutTouched] = useState(false);
  const [corrPaidBreakTouched, setCorrPaidBreakTouched] = useState(false);
  const [corrUnpaidBreakTouched, setCorrUnpaidBreakTouched] = useState(false);
  // Time in a saved hours export is corrected only on the reviewer's confirmation; the server says when it applies.
  const [corrExportRequired, setCorrExportRequired] = useState(false);
  const [corrExportConfirmed, setCorrExportConfirmed] = useState(false);
  const [realBreakDrafts, setRealBreakDrafts] = useState<RealBreakDrafts>({});
  // Shown under the save-times button in reserved space, so feedback never moves the button (UI-07).
  const [correctionStatus, setCorrectionStatus] = useState<string | null>(null);

  // Exception attestation form state
  const [attestType, setAttestType] = useState<'meal_waiver' | 'split_shift_emergency'>('meal_waiver');
  const [attestWorkDate, setAttestWorkDate] = useState('');
  const [attestRelatedShiftId, setAttestRelatedShiftId] = useState('');
  const [attestReason, setAttestReason] = useState('');
  const [attestEvidence, setAttestEvidence] = useState('');

  const [staleDecisionDraft, setStaleDecisionDraft] = useState<StaleDecisionDraft | null>(null);
  const [staleCorrectionDraft, setStaleCorrectionDraft] = useState<StaleCorrectionDraft | null>(null);
  const [refreshBlockedShiftId, setRefreshBlockedShiftId] = useState<string | null>(null);

  const selectedShiftIdRef = useRef<string | null>(null);
  const selectionSeqRef = useRef(0);
  const workspaceSeqRef = useRef(0);
  const approvingIdsRef = useRef<Set<string>>(new Set());
  const savingRef = useRef(false);
  const headingRef = useRef<HTMLHeadingElement | null>(null);
  const drawerReturnFocusRef = useRef<HTMLElement | null>(null);
  // The filters and page of the list on screen. A reload of that same list (Refresh, after a save)
  // keeps the rows mounted, so the page keeps its height and scroll position and the shift the
  // reviewer opened keeps its button; only a different filter or page shows "Loading shifts…".
  const [shownQueryKey, setShownQueryKey] = useState<string | null>(null);
  // After Save & approve: once the drawer has closed and the list has reloaded, focus that fell to
  // the page (the shift left the list) goes to the heading without scrolling (WG-Fix-2).
  const focusAfterSaveRef = useRef<{ dialogClosed: boolean; reloaded: boolean } | null>(null);
  const [focusSettleTick, setFocusSettleTick] = useState(0);
  const settleFocusAfterSave = useCallback(() => {
    const pending = focusAfterSaveRef.current;
    if (!pending || !pending.dialogClosed || !pending.reloaded) return;
    focusAfterSaveRef.current = null;
    const active = document.activeElement;
    if (!active || active === document.body || !active.isConnected) {
      headingRef.current?.focus({ preventScroll: true });
    }
  }, []);
  useEffect(() => {
    if (focusSettleTick > 0) settleFocusAfterSave();
  }, [focusSettleTick, settleFocusAfterSave]);
  const drawerDraftRef = useRef<{
    open: boolean;
    dirty: boolean;
    hasTimeEdits: boolean;
    hasDecisionEdits: boolean;
    hasAttestEdits: boolean;
    selectedShift: TimekeepingShiftReviewItem | null;
    decisionStatus: ShiftDecisionStatus;
    otStatus: OvertimeAuthorizationStatus;
    otStatusEdited: boolean;
    decisionReason: string;
    corrClockIn: string;
    corrClockOut: string;
    corrPaidBreakMins: string;
    corrUnpaidBreakMins: string;
    corrClockInEdited: boolean;
    corrClockOutEdited: boolean;
    corrPaidBreakEdited: boolean;
    corrUnpaidBreakEdited: boolean;
    realBreakDrafts: RealBreakDrafts;
    attestType: 'meal_waiver' | 'split_shift_emergency';
    attestWorkDate: string;
    attestRelatedShiftId: string;
    attestReason: string;
    attestEvidence: string;
  }>({
    open: false,
    dirty: false,
    hasTimeEdits: false,
    hasDecisionEdits: false,
    hasAttestEdits: false,
    selectedShift: null,
    decisionStatus: 'approved',
    otStatus: 'not_applicable',
    otStatusEdited: false,
    decisionReason: '',
    corrClockIn: '',
    corrClockOut: '',
    corrPaidBreakMins: '0',
    corrUnpaidBreakMins: '0',
    corrClockInEdited: false,
    corrClockOutEdited: false,
    corrPaidBreakEdited: false,
    corrUnpaidBreakEdited: false,
    realBreakDrafts: {},
    attestType: 'meal_waiver',
    attestWorkDate: '',
    attestRelatedShiftId: '',
    attestReason: '',
    attestEvidence: '',
  });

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
    setDecisionStatusEdited(false);
    setOtStatusEdited(false);
    setDecisionReason('');
    setCorrClockIn(toGuamLocalInput(shift.effective.clocked_in_at));
    setCorrClockOut(toGuamLocalInput(shift.effective.clocked_out_at));
    setCorrPaidBreakMins(formatBreakMinutesInput(shift.effective.paid_break_seconds));
    setCorrUnpaidBreakMins(formatBreakMinutesInput(shift.effective.unpaid_break_seconds));
    setCorrClockInTouched(false);
    setCorrClockOutTouched(false);
    setCorrPaidBreakTouched(false);
    setCorrUnpaidBreakTouched(false);
    setCorrExportRequired(false);
    setCorrExportConfirmed(false);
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

  const loadWorkspace = useCallback(async (opts?: { preserveSelection?: boolean; silent?: boolean; signal?: AbortSignal }) => {
    const silent = Boolean(opts?.silent);
    const reqSeq = ++workspaceSeqRef.current;
    const selectionAtStart = selectionSeqRef.current;
    const requestedQueryKey = reviewQueryKey(groupFilter, statusFilter, exceptionsOnly, flagFilter, sortOrder, pageCursor, datesKey);
    if (!silent) {
      setLoading(true);
      setError('');
      setSwitchedOff(false);
      setUnauthorizedMessage('');
      setUnauthorizedCode(null);
      setTimeLockUnavailable(false);
    }
    try {
      const data = await reviewsApi.getWorkspace({
        review_group_id: groupFilter || undefined,
        status: statusFilter !== 'all' ? statusFilter : undefined,
        // needs_attention is the list; an API that doesn't know it yet still narrows by exceptions_only.
        exceptions_only: exceptionsOnly || undefined,
        needs_attention: exceptionsOnly || undefined,
        flag: flagFilter,
        sort: sortOrder,
        ...(dateRange ? { work_date_from: dateRange.from, work_date_to: dateRange.to } : {}),
        ...(pageCursor ? { cursor: pageCursor } : {}),
      });
      if (opts?.signal?.aborted || reqSeq !== workspaceSeqRef.current) return;
      if (silent && (drawerDraftRef.current.open || savingRef.current || approvingIdsRef.current.size > 0)) return;
      const shifts = Array.isArray(data?.shifts) ? data.shifts : [];
      setWorkspace(data);
      setShownQueryKey(requestedQueryKey);
      if (typeof data?.workweek_starts_on_weekday === 'number') setWorkweekStartsOn(data.workweek_starts_on_weekday);
      // The batch panel follows every accepted refresh (Refresh button, 30 s poll, filters); its own
      // sequence check drops an older reply.
      setBatchesRefreshToken((token) => token + 1);
      // The 30 s poll also recounts the cutoff card, so its waiting count follows new shifts. Saves,
      // undos, change requests and the Refresh button recount it themselves.
      if (silent) setPanelRefreshToken((token) => token + 1);
      setCanCorrectLocked(data?.can_correct_locked_time === true);
      // Keep selected shift IDs across refreshes, pruning only shifts that disappeared or stopped being
      // eligible, and any shift a refused bulk approval named.
      const refused = bulkRefusedRef.current;
      bulkRefusedRef.current = new Map();
      // The note keeps only shifts still on this page and still waiting; one decided since is done.
      const waitingIds = new Set(
        shifts.filter((shift) => shift.current_review_status === 'pending').map((shift) => shift.id),
      );
      setUncheckedAfterRefusal((current) => {
        const base = refused.size > 0 ? refused : current;
        const next = new Map(Array.from(base).filter(([id]) => waitingIds.has(id)));
        if (next.size === current.size && Array.from(next.keys()).every((id) => current.has(id))) return current;
        return next;
      });
      setSelectedIds((current) => {
        if (current.size === 0) return current;
        const next = new Set(
          shifts
            .filter((shift) => current.has(shift.id) && !refused.has(shift.id) && isBulkReviewEligible(shift))
            .map((shift) => shift.id),
        );
        return next.size === current.size ? current : next;
      });
      if (selectionAtStart !== selectionSeqRef.current) return;
      const currentId = opts?.preserveSelection ? selectedShiftIdRef.current : null;
      if (currentId) {
        const refreshedSelected = shifts.find((s) => s.id === currentId);
        if (refreshedSelected) {
          const draft = drawerDraftRef.current;
          if (draft.open && draft.dirty) {
            const priorShift = draft.selectedShift;
            const revisionChanged = Boolean(
              priorShift
              && priorShift.id === currentId
              && priorShift.source_revision.revision_token !== refreshedSelected.source_revision.revision_token,
            );
            if (revisionChanged && priorShift) {
              setConflictMessage(
                'This shift was updated by another reviewer. Check the latest details before saving.',
              );
              setSelectedShift(refreshedSelected);
              hydrateFormsFromShift(refreshedSelected);
              if (draft.hasTimeEdits) {
                setStaleCorrectionDraft({
                  shiftId: priorShift.id,
                  staleRevisionToken: priorShift.source_revision.revision_token,
                  clockIn: draft.corrClockIn,
                  clockOut: draft.corrClockOut,
                  paidBreakMins: draft.corrPaidBreakMins,
                  unpaidBreakMins: draft.corrUnpaidBreakMins,
                  clockInEdited: draft.corrClockInEdited,
                  clockOutEdited: draft.corrClockOutEdited,
                  paidBreakEdited: draft.corrPaidBreakEdited,
                  unpaidBreakEdited: draft.corrUnpaidBreakEdited,
                  realBreaks: draft.realBreakDrafts,
                  reason: draft.decisionReason.trim(),
                });
              }
              if (draft.hasDecisionEdits) {
                setStaleDecisionDraft({
                  shiftId: priorShift.id,
                  staleRevisionToken: priorShift.source_revision.revision_token,
                  reviewStatus: draft.decisionStatus,
                  otStatus: draft.otStatus,
                  otStatusEdited: draft.otStatusEdited,
                  reason: draft.decisionReason.trim(),
                });
              }
              if (draft.hasAttestEdits) {
                setAttestType(draft.attestType);
                setAttestWorkDate(draft.attestWorkDate);
                setAttestRelatedShiftId(draft.attestRelatedShiftId);
                setAttestReason(draft.attestReason);
                setAttestEvidence(draft.attestEvidence);
              }
              return;
            }
            // Same revision with dirty drawer edits: keep the reviewer's draft intact.
            return;
          }
          setSelectedShift(refreshedSelected);
          hydrateFormsFromShift(refreshedSelected);
        }
      }
      setStaleDecisionDraft(null);
      setStaleCorrectionDraft(null);
      setRefreshBlockedShiftId(null);
    } catch (err) {
      if (opts?.signal?.aborted || reqSeq !== workspaceSeqRef.current) return;
      if (silent) {
        throw err;
      }
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else if (err instanceof ApiError && err.status === 403 && reviewErrorCode(err) === 'review_group_unauthorized' && groupFilter) {
        // The chosen (often remembered) review group is no longer theirs: forget it (the saved
        // filters follow groupFilter) and load the groups they still have from the first page,
        // instead of a dead end.
        setPageCursors([undefined]);
        setGroupFilter('');
      } else if (err instanceof ApiError && err.status === 403) {
        setUnauthorizedMessage(err.message || 'You are not assigned to a review group for this company.');
        setUnauthorizedCode(reviewErrorCode(err));
      } else {
        setError(err instanceof Error ? err.message : 'Failed to load shifts.');
      }
    } finally {
      if (!silent && reqSeq === workspaceSeqRef.current) {
        setLoading(false);
      }
    }
  }, [dateRange, datesKey, exceptionsOnly, flagFilter, groupFilter, hydrateFormsFromShift, pageCursor, reviewsApi, sortOrder, statusFilter]);

  const loadWorkspaceRef = useRef(loadWorkspace);
  loadWorkspaceRef.current = loadWorkspace;

  useEffect(() => {
    if (activeTab !== 'review') return;
    void loadWorkspace({ preserveSelection: true });
  }, [activeTab, loadWorkspace]);

  useLiveRefresh({
    intervalMs: SHIFT_REVIEW_POLL_MS,
    enabled: activeTab === 'review' && workspace !== null && !switchedOff && !unauthorizedMessage,
    paused:
      drawerOpen
      || selectedShift !== null
      || bulkStatus !== null
      || periodLockDialogOpen
      || saving
      || detailLoading
      || loading
      || approvingIdsRef.current.size > 0
      || approvingShiftIds.size > 0,
    resetKey: `${activeTab}:${groupFilter}:${statusFilter}:${exceptionsOnly ? '1' : '0'}:${flagFilter}:${sortOrder}:${pageCursor ?? ''}:${datesKey}`,
    onRefresh: (signal) => loadWorkspaceRef.current({ preserveSelection: true, silent: true, signal }),
  });

  const closeDrawer = useCallback((force = false) => {
    if (!force && savingRef.current) return;
    ++selectionSeqRef.current;
    selectedShiftIdRef.current = null;
    setRequestedShiftId(null);
    setDrawerOpen(false);
    setSelectedShift(null);
    setDetailLoading(false);
    setError('');
    setConflictMessage('');
    setCorrectionStatus(null);
    setStaleDecisionDraft(null);
    setStaleCorrectionDraft(null);
    setRefreshBlockedShiftId(null);
  }, []);

  useEffect(() => {
    if (activeTab === 'report' && drawerOpen) {
      closeDrawer(true);
    }
  }, [activeTab, closeDrawer, drawerOpen]);

  const handleTabKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const index = WORKSPACE_TABS.findIndex((item) => item.id === activeTab);
    const last = WORKSPACE_TABS.length - 1;
    const target =
      event.key === 'ArrowLeft'
        ? index === 0
          ? last
          : index - 1
        : event.key === 'ArrowRight'
          ? index === last
            ? 0
            : index + 1
          : event.key === 'Home'
            ? 0
            : event.key === 'End'
              ? last
              : null;
    if (target === null) return;
    event.preventDefault();
    const next = WORKSPACE_TABS[target];
    onSelectTab(next.id);
    document.getElementById(`timekeeping-tab-${next.id}`)?.focus();
  };

  const changeQueuePage = (cursors: (string | undefined)[]) => {
    ++workspaceSeqRef.current;
    closeDrawer();
    setPageCursors(cursors);
  };

  const openShiftDrawer = async (shiftId: string) => {
    const reqSeq = ++selectionSeqRef.current;
    forgetUnchecked([shiftId]);
    if (selectedShiftIdRef.current !== shiftId) setSelectedShift(null);
    selectedShiftIdRef.current = shiftId;
    drawerReturnFocusRef.current = null;
    focusAfterSaveRef.current = null;
    setRequestedShiftId(shiftId);
    setDrawerOpen(true);
    setDetailLoading(true);
    setError('');
    setConflictMessage('');
    setCorrectionStatus(null);
    setStaleDecisionDraft(null);
    setStaleCorrectionDraft(null);
    setRefreshBlockedShiftId(null);
    try {
      const res = await reviewsApi.getShiftDetail(shiftId);
      if (reqSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== shiftId) return;
      if (!res?.shift) return;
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
        setError(err instanceof Error ? err.message : 'Failed to load shift details.');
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
      conflictErrMessage || 'This shift was updated by another reviewer. Check the latest details before saving.',
    );
    try {
      const fresh = await reviewsApi.getShiftDetail(targetShiftId);
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShiftId) {
        return;
      }
      if (!fresh?.shift) return;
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
            ? `Unable to refresh latest shift details (${refreshErr.message}). Submission is blocked until refresh succeeds.`
            : 'Unable to refresh latest shift details. Submission is blocked until refresh succeeds.',
        );
      }
    }
  };

  // A 409 period_locked means the lock appeared after the queue loaded. Pull the shift's current lock and
  // the reviewer's override right without clearing the drawer form.
  // `hydrate` also resets the drawer forms, for a shift that changed underneath them (W-B2 lunch paid).
  const refreshLockState = async (shiftId: string, seq: number, hydrate = false) => {
    try {
      const fresh = await reviewsApi.getShiftDetail(shiftId);
      if (seq !== selectionSeqRef.current || selectedShiftIdRef.current !== shiftId || !fresh?.shift) return;
      setSelectedShift(fresh.shift);
      setCanCorrectLocked(fresh.can_correct_locked_time === true);
      if (hydrate) hydrateFormsFromShift(fresh.shift);
    } catch {
      // Keep the lock error on screen; the next refresh picks the lock up.
    }
  };

  const updateShiftInWorkspace = (updatedShift: TimekeepingShiftReviewItem) => {
    setWorkspace((current) => {
      if (!current) return current;
      const previousShift = current.shifts.find((item) => item.id === updatedShift.id);
      if (!previousShift) return current;
      return {
        ...current,
        shifts: current.shifts.map((item) => (item.id === updatedShift.id ? updatedShift : item)),
        summary: moveShiftInSummary(current.summary, previousShift, updatedShift),
      };
    });
  };

  /** Approve from the list: the hours, or for a shift whose hours are approved already, its overtime. */
  const handleQuickApprove = async (shift: TimekeepingShiftReviewItem) => {
    const overtime = canApproveOvertime(shift);
    if (approvingIdsRef.current.has(shift.id) || !(overtime || canOneClickApprove(shift))) {
      return;
    }

    approvingIdsRef.current.add(shift.id);
    setApprovingShiftIds(new Set(approvingIdsRef.current));
    forgetUnchecked([shift.id]);
    setError('');
    setConflictMessage('');
    try {
      const res = await reviewsApi.createDecision(shift.id, {
        action_key: generateReviewActionKey(`approve-${shift.id}`),
        review_status: 'approved',
        overtime_authorization_status: overtime ? 'approved' : 'not_applicable',
        reason: null,
        expected_correction_revision: shift.source_revision.correction_revision,
        expected_decision_number: shift.source_revision.decision_number,
        expected_revision_token: shift.source_revision.revision_token,
      });
      refreshPanels();
      updateShiftInWorkspace(res.shift);
      const name = workerDisplayName(res.shift);
      if (offerSingleUndo(res.review_batch, res.shift, overtime ? 'shift and overtime' : 'shift')) setFeedback('');
      else showSavedFeedback(overtime
        ? `Approved ${name}'s overtime.`
        : `Approved ${name}'s shift (${formatSecondsAsHours(res.shift.compensable_time.known_compensable_worked_seconds)}).`);
      await loadWorkspaceRef.current({ preserveSelection: true });
    } catch (err) {
      if (err instanceof ApiError && err.status === 409 && reviewErrorCode(err) === 'period_locked') {
        setError(err.message || 'This shift is in a locked period.');
        await loadWorkspaceRef.current({ preserveSelection: true });
      } else if (isStaleReviewConflict(err)) {
        setConflictMessage(
          `${workerDisplayName(shift)}'s shift was updated by another reviewer. Open Fix to review the latest times before approving.`,
        );
        await loadWorkspaceRef.current({ preserveSelection: true });
      } else {
        setError(err instanceof Error ? err.message : `Could not approve ${workerDisplayName(shift)}'s ${overtime ? 'overtime' : 'shift'}.`);
      }
    } finally {
      approvingIdsRef.current.delete(shift.id);
      setApprovingShiftIds(new Set(approvingIdsRef.current));
    }
  };

  // A field counts as edited only while its value differs from the shift's current one, so typing
  // a note, or putting a time back, is never sent as a time edit.
  const realBreaksChanged = Boolean(selectedShift && realBreakDraftsChanged(selectedShift, realBreakDrafts));
  // A "Keep this break paid" answer saves as a correction even though no time changes.
  const keptPaidChanged = Boolean(selectedShift && keptPaidDraftsChanged(selectedShift, realBreakDrafts));
  const corrClockInEdited = Boolean(
    selectedShift && corrClockInTouched && isClockInputChanged(corrClockIn, selectedShift.effective.clocked_in_at),
  );
  const corrClockOutEdited = Boolean(
    selectedShift && corrClockOutTouched && isClockInputChanged(corrClockOut, selectedShift.effective.clocked_out_at),
  );
  // While real breaks change, the totals are recomputed, so a typed total stands even if it equals the old one.
  const corrPaidBreakEdited = Boolean(
    selectedShift && corrPaidBreakTouched
      && (realBreaksChanged || isBreakInputChanged(corrPaidBreakMins, selectedShift.effective.paid_break_seconds)),
  );
  const corrUnpaidBreakEdited = Boolean(
    selectedShift && corrUnpaidBreakTouched
      && (realBreaksChanged || isBreakInputChanged(corrUnpaidBreakMins, selectedShift.effective.unpaid_break_seconds)),
  );

  // The exact recorded clock time (microseconds kept) until the reviewer edits the field.
  const exactClockIso = (shift: TimekeepingShiftReviewItem, which: 'in' | 'out'): string => {
    const recorded = which === 'in' ? shift.effective.clocked_in_at : shift.effective.clocked_out_at;
    const edited = which === 'in' ? corrClockInEdited : corrClockOutEdited;
    return !edited && recorded ? recorded : fromGuamLocalInput(which === 'in' ? corrClockIn : corrClockOut);
  };

  const buildCorrectionPreview = (shift: TimekeepingShiftReviewItem) =>
    previewLongBreakCorrection({
      shift,
      drafts: realBreaksChanged ? realBreakDrafts : initialRealBreakDrafts(shift),
      clockInIso: exactClockIso(shift, 'in'),
      clockOutIso: exactClockIso(shift, 'out'),
      paidOverrideSeconds: corrPaidBreakEdited ? breakMinutesToSeconds(corrPaidBreakMins) : null,
      unpaidOverrideSeconds: corrUnpaidBreakEdited ? breakMinutesToSeconds(corrUnpaidBreakMins) : null,
    });

  const hasTimeEdits =
    corrClockInEdited || corrClockOutEdited || corrPaidBreakEdited || corrUnpaidBreakEdited || realBreaksChanged
    || keptPaidChanged;
  const hasDecisionEdits = decisionStatusEdited || otStatusEdited || decisionReason.trim().length > 0;
  const hasAttestEdits = attestReason.trim().length > 0 || attestEvidence.trim().length > 0;
  const isDrawerDirty = drawerOpen && (hasTimeEdits || hasDecisionEdits || hasAttestEdits);

  drawerDraftRef.current = {
    open: drawerOpen,
    dirty: isDrawerDirty,
    hasTimeEdits,
    hasDecisionEdits,
    hasAttestEdits,
    selectedShift,
    decisionStatus,
    otStatus,
    otStatusEdited,
    decisionReason,
    corrClockIn,
    corrClockOut,
    corrPaidBreakMins,
    corrUnpaidBreakMins,
    corrClockInEdited,
    corrClockOutEdited,
    corrPaidBreakEdited,
    corrUnpaidBreakEdited,
    realBreakDrafts,
    attestType,
    attestWorkDate,
    attestRelatedShiftId,
    attestReason,
    attestEvidence,
  };

  const submitCorrection = async (
    targetShift: TimekeepingShiftReviewItem,
    targetSeq: number,
    reasonText: string,
    onConflict?: () => void,
  ): Promise<TimekeepingShiftReviewItem | null> => {
    forgetUnchecked([targetShift.id]);
    if (corrExportRequired && !corrExportConfirmed) {
      setError(EXPORT_CONFIRM_MISSING);
      return null;
    }
    const preview = buildCorrectionPreview(targetShift);
    if (!preview.valid) return null;
    if (
      !preview.usingRealBreaks
      && (parseValidBreakMinutes(corrPaidBreakMins) === null || parseValidBreakMinutes(corrUnpaidBreakMins) === null)
    ) {
      setError('Break minutes must be 0 or greater.');
      return null;
    }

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
      reason: reasonText,
    };

    try {
      const submittedClockIn = exactClockIso(targetShift, 'in');
      const submittedClockOut = exactClockIso(targetShift, 'out');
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
        ...(keptPaidChanged ? { kept_paid_break_ids: keptPaidBreakIds(realBreakDrafts) } : {}),
        reason: reasonText,
        expected_correction_revision: targetShift.source_revision.correction_revision,
        expected_decision_number: targetShift.source_revision.decision_number,
        expected_revision_token: targetShift.source_revision.revision_token,
        ...(corrExportRequired && corrExportConfirmed ? { export_acknowledged: true } : {}),
        ...(targetShift.period_lock && canCorrectLocked && lockAcknowledged ? { locked_period_override: true } : {}),
      });
      refreshPanels();
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return null;
      setStaleCorrectionDraft(null);
      setRefreshBlockedShiftId(null);
      setSelectedShift(res.shift);
      hydrateFormsFromShift(res.shift);
      updateShiftInWorkspace(res.shift);
      setCorrectionStatus(`Saved time edits (edit #${res.correction.revision_number}). Original punch stays in history.`);
      return res.shift;
    } catch (err) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return null;
      if (err instanceof ApiError && err.status === 409 && reviewErrorCode(err) === 'period_locked') {
        setError(err.message || 'This shift is in a locked period.');
        void refreshLockState(targetShift.id, targetSeq);
      } else if (isStaleReviewConflict(err)) {
        await refreshAfterConflict(targetShift.id, targetSeq, err.message, () => {
          setStaleCorrectionDraft(draftSnapshot);
          onConflict?.();
        });
      } else if (err instanceof ApiError && err.status === 409) {
        // Non-stale 409 validation/business refusal (e.g. overlapping_shift):
        // show a plain inline error banner and keep the reviewer's draft editable.
        setError(err.message || 'Failed to save shift time edits.');
      } else if (isExportAcknowledgementRequired(err)) {
        // Nothing was saved: keep the form as it is and ask for the confirmation.
        setCorrExportRequired(true);
        setError(`${err instanceof Error ? err.message : 'This time is in a saved export.'} Tick the box below the note, then save again.`);
      } else {
        setError(err instanceof Error ? err.message : 'Failed to save shift time edits.');
      }
      return null;
    }
  };

  const handleSaveTimeEditsOnly = async () => {
    if (!selectedShift || !decisionReason.trim() || !corrClockIn || !corrClockOut) return;
    if (refreshBlockedShiftId === selectedShift.id) return;
    if (staleCorrectionDraft && staleCorrectionDraft.shiftId === selectedShift.id) return;
    if (hasInvalidBreakMinutes || !hasTimeEdits) return;

    const targetShift = selectedShift;
    const targetSeq = selectionSeqRef.current;

    savingRef.current = true;
    setSaving(true);
    setCorrectionStatus(null);
    setError('');
    setConflictMessage('');
    try {
      const updated = await submitCorrection(targetShift, targetSeq, decisionReason.trim());
      if (updated) {
        await loadWorkspaceRef.current({ preserveSelection: true });
      }
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };

  const handleDecisionSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift) return;
    forgetUnchecked([selectedShift.id]);
    if (refreshBlockedShiftId === selectedShift.id) return;
    if (staleDecisionDraft && staleDecisionDraft.shiftId === selectedShift.id) return;
    if (staleCorrectionDraft && staleCorrectionDraft.shiftId === selectedShift.id) return;

    const shouldApplyTimeEdits = hasTimeEdits && selectedShift.status === 'completed';
    const isLockOverride = Boolean(selectedShift.period_lock && canCorrectLocked && lockAcknowledged);
    if (Boolean(selectedShift.period_lock) && !isLockOverride) return;
    const trimmedReason = decisionReason.trim();
    if (decisionReasonRequired(decisionStatus, otStatus, shouldApplyTimeEdits, isLockOverride) && !trimmedReason) return;

    if (shouldApplyTimeEdits) {
      if (!corrClockIn || !corrClockOut || hasInvalidBreakMinutes) return;
      const preview = buildCorrectionPreview(selectedShift);
      if (!preview.valid) return;
    }

    const targetShift = selectedShift;
    const targetSeq = selectionSeqRef.current;
    const submittedStatus = decisionStatus;
    const submittedOtStatus = otStatus;
    const otWasEdited = otStatusEdited;
    const submittedReason = trimmedReason || null;

    savingRef.current = true;
    setSaving(true);
    setError('');
    setConflictMessage('');
    setCorrectionStatus(null);
    let shiftForDecision = targetShift;
    let correctionCommitted = false;
    let resolvedOtStatus: OvertimeAuthorizationStatus = submittedOtStatus;
    try {
      if (shouldApplyTimeEdits) {
        const correctedShift = await submitCorrection(targetShift, targetSeq, trimmedReason, () => {
          setStaleDecisionDraft({
            shiftId: targetShift.id,
            staleRevisionToken: targetShift.source_revision.revision_token,
            reviewStatus: submittedStatus,
            otStatus: submittedOtStatus,
            otStatusEdited: otWasEdited,
            reason: trimmedReason,
          });
        });
        if (!correctedShift) return;
        correctionCommitted = true;
        shiftForDecision = correctedShift;

        // Recompute overtime authorization from the newly saved corrected shift.
        // Never carry over an earlier decision's OT 'approved' across changed hours unless
        // the reviewer explicitly selected an OT status in this drawer session.
        if (!otWasEdited) {
          resolvedOtStatus = shiftForDecision.compensable_time.overtime_flagged ? 'pending' : 'not_applicable';
        } else if (shiftForDecision.compensable_time.overtime_flagged && resolvedOtStatus === 'not_applicable') {
          resolvedOtStatus = 'pending';
        }
      }

      const res = await reviewsApi.createDecision(shiftForDecision.id, {
        action_key: generateReviewActionKey(`decide-${shiftForDecision.id}`),
        review_status: submittedStatus,
        overtime_authorization_status: resolvedOtStatus,
        reason: submittedReason,
        expected_correction_revision: shiftForDecision.source_revision.correction_revision,
        expected_decision_number: shiftForDecision.source_revision.decision_number,
        expected_revision_token: shiftForDecision.source_revision.revision_token,
        ...(isLockOverride ? { locked_period_override: true } : {}),
      });
      refreshPanels();
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      setStaleDecisionDraft(null);
      setRefreshBlockedShiftId(null);
      updateShiftInWorkspace(res.shift);
      const name = workerDisplayName(res.shift);
      const msg =
        res.decision.review_status === 'approved'
          ? `Approved ${name}'s shift (${formatSecondsAsHours(res.shift.compensable_time.known_compensable_worked_seconds)}).`
          : res.decision.review_status === 'needs_correction'
            ? `Marked ${name}'s shift as Needs a fix.`
            : `Denied ${name}'s shift.`;
      if (offerSingleUndo(res.review_batch, res.shift)) setFeedback('');
      else showSavedFeedback(msg);
      // Focus goes back to the shift that was opened, where the reviewer is in the queue, so the page
      // doesn't jump to the top (WG-Fix-2). The toast still announces the save.
      drawerReturnFocusRef.current = null;
      focusAfterSaveRef.current = { dialogClosed: false, reloaded: false };
      closeDrawer(true);
      try {
        await loadWorkspaceRef.current({ preserveSelection: false });
      } finally {
        if (focusAfterSaveRef.current) focusAfterSaveRef.current.reloaded = true;
        // Runs after React commits the reloaded rows, so a removed row has already dropped its focus.
        setFocusSettleTick((tick) => tick + 1);
      }
    } catch (err) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      if (err instanceof ApiError && err.status === 409 && reviewErrorCode(err) === 'period_locked') {
        setError(err.message || 'This shift is in a locked period.');
        void refreshLockState(shiftForDecision.id, targetSeq);
      } else if (isStaleReviewConflict(err)) {
        await refreshAfterConflict(shiftForDecision.id, targetSeq, err.message, () => {
          setStaleDecisionDraft({
            shiftId: shiftForDecision.id,
            staleRevisionToken: shiftForDecision.source_revision.revision_token,
            reviewStatus: submittedStatus,
            otStatus: resolvedOtStatus,
            otStatusEdited: otWasEdited,
            reason: trimmedReason,
          });
        });
      } else if (correctionCommitted) {
        // Correction already saved and selectedShift already holds the fresh revision token.
        // Keep the drawer open with updated shift state so retrying Approve submits cleanly without a 409.
        setDecisionStatus(submittedStatus);
        setOtStatus(resolvedOtStatus);
        setDecisionReason(trimmedReason);
        // A refusal that says what to do (a long break still unsettled, say) is shown as the server
        // wrote it: trying Approve again would only be refused again.
        const refusal = err instanceof ApiError && err.status === 409 && UNSETTLED_REFUSAL_CODES.has(reviewErrorCode(err) ?? '');
        setError(
          refusal
            ? `Times saved. ${err.message}`
            : submittedStatus === 'approved'
              ? "Times saved; approval didn't go through — try Approve again"
              : "Times saved; review decision didn't go through — try saving again",
        );
      } else if (isExportAcknowledgementRequired(err)) {
        // Nothing was saved: keep the form as it is and ask for the confirmation.
        setCorrExportRequired(true);
        setError(`${err instanceof Error ? err.message : 'This time is in a saved export.'} Tick the box below the reason, then record the correction again.`);
      } else {
        setError(err instanceof Error ? err.message : 'Failed to save review decision.');
      }
    } finally {
      savingRef.current = false;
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

    savingRef.current = true;
    setSaving(true);
    setError('');
    setConflictMessage('');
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
      refreshPanels();
      const fresh = await reviewsApi.getShiftDetail(targetShift.id);
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      setSelectedShift(fresh.shift);
      hydrateFormsFromShift(fresh.shift);
      showSavedFeedback('Saved employer confirmation.');
      await loadWorkspaceRef.current({ preserveSelection: true });
    } catch (err) {
      if (targetSeq !== selectionSeqRef.current || selectedShiftIdRef.current !== targetShift.id) return;
      if (
        err instanceof ApiError
        && err.status === 409
        && err.data
        && typeof err.data === 'object'
        && 'code' in err.data
        && err.data.code === 'stale_review_revision'
      ) {
        await refreshAfterConflict(
          targetShift.id,
          targetSeq,
          'This shift changed. Review the updated details before saving a confirmation.',
        );
      } else {
        setError(err instanceof Error ? err.message : 'Failed to save employer confirmation.');
      }
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };

  const reapplyStaleDecisionDraft = () => {
    if (!staleDecisionDraft || !selectedShift || staleDecisionDraft.shiftId !== selectedShift.id) return;
    setDecisionStatus(staleDecisionDraft.reviewStatus);
    setOtStatus(staleDecisionDraft.otStatus);
    setDecisionStatusEdited(true);
    setOtStatusEdited(staleDecisionDraft.otStatusEdited);
    setDecisionReason(staleDecisionDraft.reason);
    setStaleDecisionDraft(null);
    setConflictMessage('');
  };

  const reapplyStaleCorrectionDraft = () => {
    if (!staleCorrectionDraft || !selectedShift || staleCorrectionDraft.shiftId !== selectedShift.id) return;
    if (staleCorrectionDraft.clockInEdited) {
      setCorrClockIn(staleCorrectionDraft.clockIn);
      setCorrClockInTouched(true);
    }
    if (staleCorrectionDraft.clockOutEdited) {
      setCorrClockOut(staleCorrectionDraft.clockOut);
      setCorrClockOutTouched(true);
    }
    if (staleCorrectionDraft.paidBreakEdited) {
      setCorrPaidBreakMins(staleCorrectionDraft.paidBreakMins);
      setCorrPaidBreakTouched(true);
    }
    if (staleCorrectionDraft.unpaidBreakEdited) {
      setCorrUnpaidBreakMins(staleCorrectionDraft.unpaidBreakMins);
      setCorrUnpaidBreakTouched(true);
    }
    setRealBreakDrafts((current) => {
      const next = { ...current };
      for (const [id, draft] of Object.entries(staleCorrectionDraft.realBreaks)) {
        if (draft.touched && id in next) next[id] = draft;
      }
      return next;
    });
    setDecisionReason(staleCorrectionDraft.reason);
    setStaleCorrectionDraft(null);
    setConflictMessage('');
  };

  const handleTimeFieldEdit = () => {
    setError('');
    // Changing shift times invalidates an earlier decision's OT approval until explicitly re-selected in this session.
    if (!otStatusEdited && otStatus === 'approved') {
      setOtStatus('pending');
    }
  };

  const updateRealBreak = (sourceBreakId: string, change: Partial<RealBreakDrafts[string]>) => {
    handleTimeFieldEdit();
    setRealBreakDrafts((current) => ({
      ...current,
      [sourceBreakId]: {
        ...current[sourceBreakId],
        ...change,
        // One answer per break: a real lunch time, or keep it paid.
        ...(change.enabled === true ? { keepPaid: false } : {}),
        ...(change.keepPaid === true ? { enabled: false } : {}),
        ...('start' in change ? { startEdited: true } : {}),
        ...('end' in change ? { endEdited: true } : {}),
        touched: true,
      },
    }));
  };

  const isMutationBlocked = Boolean(
    selectedShift && (saving || selectedShift.self_review_blocked || refreshBlockedShiftId === selectedShift.id),
  );
  const isDecisionBlockedByStaleDraft = Boolean(
    selectedShift && staleDecisionDraft && staleDecisionDraft.shiftId === selectedShift.id,
  );
  const isBlockedByStaleCorrection = Boolean(
    selectedShift && staleCorrectionDraft && staleCorrectionDraft.shiftId === selectedShift.id,
  );
  const correctionPreview = selectedShift ? buildCorrectionPreview(selectedShift) : null;
  const paidBreakError =
    selectedShift && selectedShift.status === 'completed' && !correctionPreview?.usingRealBreaks
    && parseValidBreakMinutes(corrPaidBreakMins) === null
      ? 'Enter 0 or more minutes.'
      : undefined;
  const unpaidBreakError =
    selectedShift && selectedShift.status === 'completed' && !correctionPreview?.usingRealBreaks
    && parseValidBreakMinutes(corrUnpaidBreakMins) === null
      ? 'Enter 0 or more minutes.'
      : undefined;
  const hasInvalidBreakMinutes = Boolean(paidBreakError || unpaidBreakError);
  const lockBlocked = Boolean(selectedShift?.period_lock && (!canCorrectLocked || !lockAcknowledged));
  const effectiveTimeEdits = Boolean(selectedShift && selectedShift.status === 'completed' && hasTimeEdits);
  const isDecisionReasonRequired = decisionReasonRequired(
    decisionStatus,
    otStatus,
    effectiveTimeEdits,
    Boolean(selectedShift?.period_lock && canCorrectLocked),
  );
  const isDecisionSubmitDisabled =
    isMutationBlocked
    || lockBlocked
    || isDecisionBlockedByStaleDraft
    || isBlockedByStaleCorrection
    || (isDecisionReasonRequired && !decisionReason.trim())
    || (effectiveTimeEdits && (!corrClockIn || !corrClockOut || hasInvalidBreakMinutes || correctionPreview?.valid === false));

  const realBreaksStaleEdited = Boolean(
    staleCorrectionDraft && Object.values(staleCorrectionDraft.realBreaks).some((draft) => draft.touched),
  );

  const visibleShifts = useMemo(() => {
    if (!workspace) return [];
    const shifts = Array.isArray(workspace.shifts) ? workspace.shifts : [];
    const q = searchQuery.trim().toLowerCase();
    if (!q) return shifts;
    return shifts.filter((shift) => {
      const name = workerDisplayName(shift).toLowerCase();
      const group = shift.review_group?.name?.toLowerCase() ?? '';
      return name.includes(q) || group.includes(q);
    });
  }, [searchQuery, workspace]);
  const missingClockOutCount = visibleShifts.filter((shift) => shift.auto_closure && !shift.effective.corrected).length;
  const overtimeWeeks = weeklyOvertimeSummaries(visibleShifts);

  useEffect(() => {
    const shifts = Array.isArray(workspace?.shifts) ? workspace.shifts : [];
    if (shifts.length === 0 && !selectedShift) return;
    setKnownShiftLabels((current) => {
      let changed = false;
      const next = new Map(current);
      for (const shift of shifts) {
        const label = formatShiftLabel(shift);
        if (next.get(shift.id) !== label) {
          next.set(shift.id, label);
          changed = true;
        }
      }
      if (selectedShift) {
        const label = formatShiftLabel(selectedShift);
        if (next.get(selectedShift.id) !== label) {
          next.set(selectedShift.id, label);
          changed = true;
        }
      }
      return changed ? next : current;
    });
  }, [selectedShift, workspace]);

  const shiftLabels = useMemo(() => {
    const next = new Map(knownShiftLabels);
    const shifts = Array.isArray(workspace?.shifts) ? workspace.shifts : [];
    for (const shift of shifts) {
      next.set(shift.id, formatShiftLabel(shift));
    }
    if (selectedShift) {
      next.set(selectedShift.id, formatShiftLabel(selectedShift));
    }
    return next;
  }, [knownShiftLabels, selectedShift, workspace]);

  const approvableVisibleShifts = useMemo(
    () => visibleShifts.filter(isBulkApproveEligible),
    [visibleShifts],
  );

  // Bulk actions touch only shifts that are ticked and on screen. Search can hide a ticked one; it stays
  // ticked for when it's back, and the bar says how many are left out.
  const hiddenSelectedCount = (Array.isArray(workspace?.shifts) ? workspace.shifts : [])
    .filter((shift) => selectedIds.has(shift.id) && isBulkReviewEligible(shift) && !visibleShifts.includes(shift)).length;
  const hiddenTicks = (ticked: ReadonlySet<string>): string[] =>
    Array.from(ticked).filter((id) => !visibleShifts.some((shift) => shift.id === id));

  const selectedBulkItems = useMemo(() => {
    return visibleShifts
      .filter((shift) => selectedIds.has(shift.id) && isBulkReviewEligible(shift))
      .map((shift) => ({
        shift_id: shift.id,
        expected_correction_revision: shift.source_revision.correction_revision,
        expected_decision_number: shift.source_revision.decision_number,
        expected_revision_token: shift.source_revision.revision_token,
        label: `${workerDisplayName(shift)} (${formatGuamWorkDate(shift.effective.clock_in_work_date)})`,
      }));
  }, [selectedIds, visibleShifts]);

  const selectedBulkApproveItems = useMemo(() => {
    return visibleShifts
      .filter((shift) => selectedIds.has(shift.id) && isBulkApproveEligible(shift))
      .map((shift) => ({
        shift_id: shift.id,
        expected_correction_revision: shift.source_revision.correction_revision,
        expected_decision_number: shift.source_revision.decision_number,
        expected_revision_token: shift.source_revision.revision_token,
        label: `${workerDisplayName(shift)} (${formatGuamWorkDate(shift.effective.clock_in_work_date)})`,
      }));
  }, [selectedIds, visibleShifts]);

  // Checked shifts that Approve leaves out: not waiting (approved, sent back or denied), or waiting
  // with a long break nobody has settled.
  const selectedNotApprovable = useMemo(() => {
    return visibleShifts.filter((shift) => selectedIds.has(shift.id) && isBulkReviewEligible(shift) && !isBulkApproveEligible(shift));
  }, [selectedIds, visibleShifts]);
  const selectedLongBreak = selectedNotApprovable.filter((shift) => shift.current_review_status === 'pending' && hasUnsettledLongBreak(shift));
  const selectedNotWaiting = selectedNotApprovable.filter((shift) => shift.current_review_status !== 'pending');
  const approveSkipNote = [
    selectedNotWaiting.length === 0
      ? ''
      : selectedNotWaiting.every((shift) => shift.current_review_status === 'approved')
        ? `${selectedNotWaiting.length} already-approved ${selectedNotWaiting.length === 1 ? "shift won't" : "shifts won't"} be included in Approve.`
        : `${selectedNotWaiting.length} ${selectedNotWaiting.length === 1 ? "shift isn't" : "shifts aren't"} waiting and won't be included in Approve. Approve only includes Waiting shifts.`,
    selectedLongBreak.length === 0
      ? ''
      : `${selectedLongBreak.length} ${selectedLongBreak.length === 1 ? 'shift has a long break' : 'shifts have a long break'} nobody has settled, so Approve leaves ${selectedLongBreak.length === 1 ? 'it' : 'them'} out. Open ${selectedLongBreak.length === 1 ? 'it' : 'each one'} to enter the real lunch time or keep the break paid.`,
  ].filter(Boolean).join(' ');

  const toggleShiftSelected = (shiftId: string, checked: boolean) => {
    if (checked) forgetUnchecked([shiftId]);
    setSelectedIds((current) => {
      const next = new Set(current);
      if (checked) next.add(shiftId);
      else next.delete(shiftId);
      return next;
    });
  };

  const stillClockedInShifts = useMemo(
    () => workspace?.shifts.filter((shift) => isShiftStillClockedIn(shift)) ?? [],
    [workspace],
  );
  const openFixClockOut = (row: WhosWorkingShiftRow, board: WhosWorkingBoardData): void => {
    clockOutReturnRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    setClockOutTarget(clockOutTargetFrom(row, board));
  };
  // Everyone still clocked in, not just the first: the server's open count also covers other pages.
  const stillClockedInTotal = Math.max(stillClockedInShifts.length, workspace?.summary.open_count ?? 0);

  // Requests go to the active company, so a list still showing the last company never says whether
  // the new one uses cutoffs.
  const activeCompanyId = getActiveCompanyId();
  const currentQueryKey = reviewQueryKey(groupFilter, statusFilter, exceptionsOnly, flagFilter, sortOrder, pageCursor, datesKey);
  const cutoffCompanyMatches = workspace !== null
    && (activeCompanyId === null || workspace.company_id === activeCompanyId);

  // Alerts, overtime and hours alerts narrow the list after the counts are taken, and Search narrows
  // the cards in the browser, so under any of them the counts would not match the cards. Then only
  // the chosen chip shows a number: the cards on screen.
  const listNarrowedAfterCounts = exceptionsOnly || FLAGS_APPLIED_AFTER_COUNTS.has(flagFilter) || searchQuery.trim() !== '';
  /** A reason's number, while tapping it would open exactly that many shifts. Once it's on, the cards on screen. */
  const reasonChipCount = (pressed: boolean, total: number): number | null => {
    if (pressed) return shownQueryKey === currentQueryKey ? visibleShifts.length : null;
    return searchQuery.trim() === '' && (flagFilter === 'all' || flagFilter === 'overtime') ? total : null;
  };
  const statusChipCount = (value: ReviewStatusFilter): number | null => {
    if (!workspace) return null;
    const { summary } = workspace;
    if (listNarrowedAfterCounts) {
      if (value !== statusFilter || shownQueryKey !== currentQueryKey) return null;
      return visibleShifts.filter((shift) => shiftInStatusList(shift, value)).length;
    }
    // Every shift has one review status, so each list is the whole page less the statuses it leaves
    // out. To do adds back approved shifts whose overtime nobody has answered. Waiting and To do list shifts still clocked in too: their review status stays Waiting
    // until someone decides, so they count once, here, and never twice.
    const settled = summary.approved_count + summary.denied_count;
    switch (value) {
      case 'all':
        return summary.total_shifts;
      case 'needs_review':
        return Math.max(0, summary.total_shifts - settled + (summary.overtime_waiting_count ?? 0));
      case 'pending':
        return Math.max(0, summary.total_shifts - settled - summary.needs_correction_count);
      case 'needs_correction':
        return summary.needs_correction_count;
      case 'approved':
        return summary.approved_count;
      case 'denied':
        return summary.denied_count;
    }
  };

  // What the To do and Waiting numbers are made of, when it's more than shifts ready to check.
  const waitingBreakdown = (() => {
    if (!workspace || listNarrowedAfterCounts || (statusFilter !== 'needs_review' && statusFilter !== 'pending')) return '';
    const { summary } = workspace;
    const overtimeWaiting = statusFilter === 'needs_review' ? summary.overtime_waiting_count ?? 0 : 0;
    const stillIn = summary.open_count ?? 0;
    if (overtimeWaiting === 0 && stillIn === 0) return '';
    return ` ${[
      `${summary.pending_count} ready to check`,
      overtimeWaiting > 0 ? `${overtimeWaiting} with overtime to answer` : '',
      statusFilter === 'needs_review' && summary.needs_correction_count > 0 ? `${summary.needs_correction_count} sent back for a fix` : '',
      stillIn > 0 ? `${stillIn} still clocked in` : '',
    ].filter(Boolean).join(', ')}.`;
  })();

  /** Every shift the counts cover. Reasons the server applies after counting come off too, or the list stays shorter. */
  const seeAllCounted = () => {
    changeQueuePage(pageCursors);
    setStatusFilter('all');
    setExceptionsOnly(false);
    if (FLAGS_APPLIED_AFTER_COUNTS.has(flagFilter)) setFlagFilter('all');
  };

  if (activeTab === 'review' && switchedOff) {
    return (
      <div className={canAttest ? 'space-y-4 p-4 sm:p-6 lg:p-8' : 'space-y-4'}>
        <h1 className="text-2xl font-semibold text-neutral-900">Review shifts</h1>
        <Alert tone="warning">
          {audience === 'supervisor'
            ? 'Team time review is not switched on for this company yet.'
            : audience === 'client' ? "Time tracking is paused for this company."
            : "Time tracking isn't turned on for this company yet. Ask an administrator to turn on the Phone clock to review shifts."}
        </Alert>
      </div>
    );
  }

  if (activeTab === 'review' && unauthorizedMessage) {
    // Someone who may lock this client's time but isn't in any of its review groups (an organization
    // admin, say) still gets the Time lock card here. Its shifts stay hidden: the server refused them.
    const companyMatches = activeCompanyId !== null && activeCompany?.id === activeCompanyId;
    const showTimeLock = audience === 'staff'
      && canAttest
      && unauthorizedCode === 'reviewer_scope_required'
      && companyMatches
      && (lockTimeByRole || activeCompany?.can_lock_time === true)
      && !timeLockUnavailable;
    return (
      <div className={canAttest ? 'space-y-4 p-4 sm:p-6 lg:p-8' : 'space-y-4'}>
        <h1 className="text-2xl font-semibold text-neutral-900">Review shifts</h1>
        {showTimeLock ? (
          <>
            <Alert tone="info">
              You aren’t assigned to review this client’s teams, so its shifts don’t show here. You can still lock its time below.
            </Alert>
            <TimeLockPanel
              key={`time-lock-${activeCompanyId}`}
              audience="staff"
              cutoffApi={cutoffApi}
              showLocks
              canFixShifts={false}
              refreshToken={panelRefreshToken}
              onLocksChanged={refreshPanels}
              onDialogOpenChange={setPeriodLockDialogOpen}
              onLocksUnavailable={markTimeLockUnavailable}
            />
          </>
        ) : (
          <Alert tone="error">{unauthorizedMessage}</Alert>
        )}
      </div>
    );
  }

  return (
    <div className={canAttest ? 'space-y-5 p-4 sm:p-6 lg:p-8' : 'space-y-5'}>
      <ActionFeedback tone="success" message={feedback} retryKey={feedbackAttempt} withdrawOnClear />
      {singleUndo && (
        <SingleUndoNotice
          key={singleUndo.batch.id}
          batch={singleUndo.batch}
          label={singleUndo.label}
          undoBatch={reviewsApi.undoBatch}
          onDismiss={() => setSingleUndo(null)}
          onUndone={() => {
            refreshPanels();
            setBatchesRefreshToken((token) => token + 1);
            void loadWorkspace({ preserveSelection: true });
          }}
        />
      )}

      {/* Page Header */}
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div className="min-w-0">
          <h1
            ref={headingRef}
            tabIndex={-1}
            className="text-2xl font-semibold tracking-tight text-neutral-900 focus:outline-none"
          >
            Review shifts
          </h1>
          <p className="mt-1 text-sm text-neutral-600">
            Check worked hours, approve clean shifts in one click, or open any shift to fix times and breaks.
          </p>
        </div>
        <div className="flex shrink-0 items-center gap-2">
          <span className="hidden items-center gap-1.5 rounded-full border border-neutral-200 bg-white px-3 py-1.5 text-xs font-medium text-neutral-600 sm:inline-flex">
            <Clock className="h-3.5 w-3.5 text-neutral-400" aria-hidden="true" />
            Guam time
          </span>
          {activeTab === 'review' && (
            <Button
              type="button"
              variant="outline"
              onClick={() => {
                refreshPanels();
                void loadWorkspace({ preserveSelection: true });
              }}
              disabled={loading || detailLoading || saving}
            >
              <RefreshCw className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />
              Refresh
            </Button>
          )}
        </div>
      </div>

      {/* Single-line two-tab switcher for staff: Review shifts (?tab=review / default) & Hours report (?tab=report) */}
      {showReportTab && (
        <div
          role="tablist"
          aria-label="Time review sections"
          data-testid="review-workspace-tabs"
          onKeyDown={handleTabKeyDown}
          className="grid grid-cols-2 items-stretch gap-1 border-b border-neutral-200 sm:flex sm:gap-2"
        >
          {WORKSPACE_TABS.map((item) => {
            const selected = activeTab === item.id;
            // Finished shifts still to do, as Today counts them.
            const toDoCount = workspace
              ? workspace.summary.pending_count + workspace.summary.needs_correction_count + (workspace.summary.overtime_waiting_count ?? 0)
              : 0;
            const pendingBadge = item.id === 'review' && toDoCount > 0 ? toDoCount : null;
            return (
              <button
                key={item.id}
                id={`timekeeping-tab-${item.id}`}
                type="button"
                role="tab"
                aria-selected={selected}
                aria-controls={`timekeeping-panel-${item.id}`}
                tabIndex={selected ? 0 : -1}
                onClick={() => onSelectTab(item.id)}
                className={`inline-flex min-h-11 min-w-0 items-center justify-center gap-1.5 rounded-t-lg border-b-2 px-2 py-2.5 text-sm font-semibold transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:gap-2 sm:px-4 ${
                  selected
                    ? 'border-primary-600 text-primary-700'
                    : 'border-transparent text-neutral-600 hover:bg-neutral-900/5 hover:text-neutral-900'
                }`}
              >
                {item.id === 'review' ? (
                  <ClipboardCheck className="h-4 w-4 shrink-0" aria-hidden="true" />
                ) : (
                  <BarChart3 className="h-4 w-4 shrink-0" aria-hidden="true" />
                )}
                <span>{item.label}</span>
                {pendingBadge !== null && (
                  <span
                    className={`inline-flex min-w-5 items-center justify-center rounded-full px-1.5 py-0.5 text-[11px] font-bold tabular-nums ${
                      selected
                        ? 'bg-primary-100 text-primary-700'
                        : 'bg-warning-100 text-warning-800'
                    }`}
                  >
                    {pendingBadge}
                  </span>
                )}
              </button>
            );
          })}
        </div>
      )}

      {activeTab === 'report' ? (
        <section
          id="timekeeping-panel-report"
          role="tabpanel"
          aria-labelledby="timekeeping-tab-report"
          className="min-w-0"
        >
          <TimekeepingWorkforceExports embedded audience={audience} exportsApi={exportsApi} />
        </section>
      ) : (
        <section
          id="timekeeping-panel-review"
          role={showReportTab ? 'tabpanel' : undefined}
          aria-labelledby={showReportTab ? 'timekeeping-tab-review' : undefined}
          className="space-y-5"
        >
      {/* Who's in now comes first: the full board for a client manager (they have no Today page), one line for reviewers who do. */}
      {audience === 'client' ? (
        <WhosInNowSection key={activeCompanyId ?? 'none'} load={getClientWhosWorking} refreshToken={panelRefreshToken} onFixClockOut={openFixClockOut} />
      ) : (
        <WhosInNowStrip
          key={activeCompanyId ?? 'none'}
          load={audience === 'supervisor' ? supervisorTimekeepingTodayApi.getWhosWorking : staffTimekeepingTodayApi.getWhosWorking}
          refreshToken={panelRefreshToken}
          onFixClockOut={openFixClockOut}
          reviewersPath={audience === 'staff' && activeCompanyId !== null ? `/companies/${activeCompanyId}/timekeeping-assignments#review-groups` : undefined}
          todayPath={todayPath ?? (audience === 'staff' && activeCompanyId !== null ? `/companies/${activeCompanyId}/timekeeping-today` : undefined)}
        />
      )}

      <TimeLockPanel
        key={`time-lock-${activeCompanyId ?? 'none'}`}
        audience={audience}
        cutoffApi={cutoffApi}
        cutoffEnabled={cutoffCompanyMatches ? workspace.cutoff_controls_enabled : false}
        showLocks={canAttest && cutoffCompanyMatches}
        refreshToken={panelRefreshToken}
        onLocksChanged={() => void loadWorkspace({ preserveSelection: true })}
        onDialogOpenChange={setPeriodLockDialogOpen}
      />

      {/* Page-level error/conflict alerts when drawer is closed */}
      {!drawerOpen && error && <Alert tone="error">{error}</Alert>}
      {!drawerOpen && conflictMessage && <Alert tone="warning">{conflictMessage}</Alert>}

      {/* Who's in now, above, offers the fix for a forgotten clock-out; this only says why some can't be approved yet. */}
      {stillClockedInShifts.length > 0 && (
        <p role="status" data-testid="still-clocked-in-names" className="min-w-0 break-words text-sm text-neutral-700">
          <strong className="font-semibold">{stillClockedInNames(stillClockedInShifts.map(workerDisplayName), stillClockedInTotal)}</strong>{' '}
          {stillClockedInTotal <= 1 ? 'is' : 'are'} still clocked in. Approve after they clock out.
        </p>
      )}

      {/* Initial loading state */}
      {!workspace && loading && (
        <Card>
          <CardContent className="py-10 text-center text-sm text-neutral-500">
            <p role="status">Loading shifts…</p>
          </CardContent>
        </Card>
      )}

      {workspace && (
        <>
          {missingClockOutCount > 0 && (
            <Alert tone="warning">
              {missingClockOutCount === 1 ? '1 shift is missing a clock-out.' : `${missingClockOutCount} shifts are missing a clock-out.`}{' '}
              The time shown for those shifts is an estimate and can affect the totals below. Enter the actual clock-out before approving.
            </Alert>
          )}
          {/* Search & Single-Line Scrollable Filter Chips */}
          <Card className="min-w-0">
            <CardContent className="min-w-0 space-y-2.5 p-3.5">
              {/* On a phone the shifts come first: search and the three pickers wait behind one button. */}
              <Button
                type="button"
                variant="outline"
                className="w-full sm:hidden"
                aria-expanded={filtersOpen}
                aria-controls="review-more-filters"
                onClick={() => setFiltersOpen((open) => !open)}
              >
                {filtersOpen ? 'Hide search and filters' : `Search and filters${narrowingCount > 0 ? ` (${narrowingCount} on)` : ''}`}
              </Button>
              {!filtersOpen && narrowingCount > 0 && (
                <div className="flex flex-wrap items-center justify-between gap-x-3 text-sm text-neutral-700 sm:hidden">
                  <p>Some shifts are left out.</p>
                  <button
                    type="button"
                    className="min-h-11 font-semibold text-primary-700 underline underline-offset-4"
                    onClick={() => {
                      changeQueuePage([undefined]);
                      setSearchQuery('');
                      setGroupFilter('');
                      setFlagFilter('all');
                    }}
                  >
                    Show them all
                  </button>
                </div>
              )}
              <div id="review-more-filters" className={`${filtersOpen ? 'grid' : 'hidden'} grid-cols-1 gap-2 sm:grid sm:grid-cols-2 lg:grid-cols-4`}>
                <div className="min-w-0 sm:col-span-2 lg:col-span-1">
                  <Input
                    type="search"
                    aria-label="Search shifts by employee"
                    placeholder="Search by employee name…"
                    value={searchQuery}
                    onChange={(e) => setSearchQuery(e.target.value)}
                  />
                </div>
                <div className="min-w-0">
                  <select
                    aria-label="Filter by team"
                    className={controlClassName('w-full')}
                    value={groupFilter}
                    onChange={(e) => {
                      changeQueuePage([undefined]);
                      setGroupFilter(e.target.value);
                    }}
                  >
                    <option value="">{audience === 'client' ? 'All teams' : 'All teams you review'}</option>
                    {workspace.assigned_review_groups.map((group) => (
                      <option key={group.id} value={String(group.id)}>
                        {group.name}
                      </option>
                    ))}
                  </select>
                </div>
                <div className="min-w-0">
                  <select
                    aria-label="Filter by reason"
                    className={controlClassName('w-full')}
                    value={flagFilter}
                    onChange={(e) => {
                      changeQueuePage([undefined]);
                      setFlagFilter(e.target.value as ReviewQueueFlag);
                    }}
                  >
                    {/* Hours alerts are demo-only (p3.02): the server sends their count only where they apply. */}
                    {FLAG_FILTER_OPTIONS.filter((option) => (
                      (option.value !== 'hours_alert' || workspace?.summary.hours_alert_count !== undefined)
                      // "Needs attention" below is the wider list; this older one shows only when a link opened it.
                      && (option.value !== 'exceptions' || flagFilter === 'exceptions')
                    )).map((option) => (
                      <option key={option.value} value={option.value}>
                        {option.label}
                      </option>
                    ))}
                  </select>
                </div>
                <div className="min-w-0">
                  <select
                    aria-label="Sort order"
                    className={controlClassName('w-full')}
                    value={sortOrder}
                    onChange={(e) => {
                      changeQueuePage([undefined]);
                      setSortOrder(e.target.value as ReviewQueueSort);
                    }}
                  >
                    <option value="newest">Newest first</option>
                    <option value="oldest">Oldest first</option>
                  </select>
                </div>
              </div>

              <div role="group" aria-label="Dates" data-testid="review-date-chips" data-scroll-row className="flex flex-nowrap items-center gap-2 overflow-x-auto [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
                {([
                  { value: 'all', label: 'All dates' },
                  { value: 'this_week', label: `This week · ${formatDateRange(weekRange.from, weekRange.to)}` },
                ] as const).map((option) => {
                  const active = dateFilter === option.value;
                  return (
                    <button
                      key={option.value}
                      type="button"
                      aria-pressed={active}
                      onClick={() => {
                        if (active) return;
                        changeQueuePage([undefined]);
                        setDateFilter(option.value);
                      }}
                      className={`inline-flex min-h-11 shrink-0 items-center whitespace-nowrap rounded-full border px-3.5 text-sm font-semibold transition sm:min-h-9 sm:text-xs ${
                        active
                          ? 'border-primary-700 bg-primary-700 text-white'
                          : 'border-neutral-200 bg-white text-neutral-700 hover:border-neutral-300 hover:bg-neutral-50'
                      }`}
                    >
                      {option.label}
                    </button>
                  );
                })}
              </div>

              {/* Single-line horizontally scrollable filter chip row (Leon's app-wide UI rule + data-scroll-row for mobile CI) */}
              <div
                data-scroll-row
                role="group"
                aria-label="Filter by review status"
                data-testid="review-filter-chips"
                className="flex flex-nowrap items-center gap-2 overflow-x-auto whitespace-nowrap py-0.5 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden"
              >
                {STATUS_FILTER_CHIPS.map((chip) => {
                  const active = statusFilter === chip.value;
                  const count = statusChipCount(chip.value);
                  return (
                    <button
                      key={chip.value}
                      type="button"
                      title={chip.help}
                      aria-pressed={active}
                      onClick={() => {
                        if (statusFilter === chip.value) return;
                        // Stay on this page: its counts are what the chips promise, and the page
                        // holds the same shifts whatever the status (the server filters them after).
                        changeQueuePage(pageCursors);
                        setStatusFilter(chip.value);
                      }}
                      className={`inline-flex min-h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border px-3.5 text-sm font-semibold transition sm:min-h-9 sm:text-xs ${
                        active
                          ? 'border-primary-700 bg-primary-700 text-white'
                          : 'border-neutral-200 bg-white text-neutral-700 hover:border-neutral-300 hover:bg-neutral-50'
                      }`}
                    >
                      <span>{chip.label}</span>
                      {count !== null && (
                        <span
                          className={`inline-flex min-w-5 items-center justify-center rounded-full px-1.5 py-0.5 text-[11px] font-bold tabular-nums ${
                            active
                              ? 'bg-white/20 text-white'
                              : 'bg-neutral-100 text-neutral-600'
                          }`}
                        >
                          {count}
                        </span>
                      )}
                    </button>
                  );
                })}

                <span className="h-5 w-px shrink-0 bg-neutral-200" aria-hidden="true" />

                {/* Each of these opens every shift it counts, whatever its status, so the number is the list. */}
                {([
                  { key: 'attention', label: 'Needs attention', pressed: exceptionsOnly, count: workspace.summary.needs_attention_count ?? workspace.summary.exceptions_count },
                  { key: 'overtime', label: 'Shifts with overtime', pressed: flagFilter === 'overtime', count: workspace.summary.overtime_flagged_count },
                ] as const).map((chip) => {
                  const count = reasonChipCount(chip.pressed, chip.count);
                  return (
                    <button
                      key={chip.key}
                      type="button"
                      aria-pressed={chip.pressed}
                      onClick={() => {
                        const turnOn = !chip.pressed;
                        // Other reasons load a different page of shifts, so those start again at the first one.
                        changeQueuePage(flagFilter === 'all' || flagFilter === 'overtime' ? pageCursors : [undefined]);
                        setExceptionsOnly(turnOn && chip.key === 'attention');
                        setFlagFilter(turnOn && chip.key === 'overtime' ? 'overtime' : 'all');
                        setStatusFilter(turnOn ? 'all' : 'needs_review');
                      }}
                      className={`inline-flex min-h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border px-3.5 text-sm font-semibold transition sm:min-h-9 sm:text-xs ${
                        chip.pressed
                          ? 'border-warning-600 bg-warning-600 text-white'
                          : 'border-neutral-200 bg-white text-neutral-700 hover:border-neutral-300 hover:bg-neutral-50'
                      }`}
                    >
                      <span>{chip.label}</span>
                      {count !== null && (
                        <span className={`inline-flex min-w-5 items-center justify-center rounded-full px-1.5 py-0.5 text-[11px] font-bold tabular-nums ${
                          chip.pressed ? 'bg-white/20 text-white' : 'bg-warning-100 text-warning-800'
                        }`}>
                          {count}
                        </span>
                      )}
                    </button>
                  );
                })}
              </div>
              <p className="text-xs text-neutral-500" data-testid="review-filter-help">
                {STATUS_FILTER_CHIPS.find((chip) => chip.value === statusFilter)?.help}
                {waitingBreakdown}
              </p>
            </CardContent>
          </Card>

          {/* Bulk Review bar (p1.18c + p2.09 + p3.09; there whenever something can be approved, so selecting never moves the list) */}
          {canBulkReview && (approvableVisibleShifts.length > 0 || selectedBulkItems.length > 0 || hiddenSelectedCount > 0 || uncheckedAfterRefusal.size > 0) && (
            <div className="min-w-0 rounded-2xl border border-neutral-200 bg-white px-3.5 py-2.5">
              <div
                aria-label="Bulk review"
                data-testid="bulk-review-bar"
                className="grid grid-cols-2 items-center gap-2 text-sm sm:flex sm:flex-wrap sm:gap-2.5"
              >
                <label className="inline-flex min-h-11 items-center gap-2 text-neutral-800 sm:min-h-9">
                  <input
                    type="checkbox"
                    className="h-4 w-4"
                    aria-label="Select every eligible shift on this page"
                    title="Selects waiting shifts eligible for bulk approval"
                    checked={
                      approvableVisibleShifts.length > 0
                      && approvableVisibleShifts.every((shift) => selectedIds.has(shift.id))
                    }
                    disabled={approvableVisibleShifts.length === 0}
                    onChange={(e) => {
                      const ids = approvableVisibleShifts.map((shift) => shift.id);
                      if (e.target.checked) forgetUnchecked(ids);
                      setSelectedIds((current) => new Set([...hiddenTicks(current), ...(e.target.checked ? ids : [])]));
                    }}
                  />
                  <span className="font-medium tabular-nums">{selectedBulkItems.length > 0 ? `${selectedBulkItems.length} selected` : 'Select all'}</span>
                </label>
                <span className={selectedBulkItems.length > BULK_REVIEW_LIMIT ? 'text-xs font-medium text-danger-700' : 'text-xs text-neutral-600'}>
                  Up to {BULK_REVIEW_LIMIT} shifts at a time
                </span>
                <Button
                  type="button"
                  variant="success"
                  wrap
                  disabled={selectedBulkApproveItems.length === 0 || selectedBulkApproveItems.length > BULK_REVIEW_LIMIT}
                  title={
                    selectedBulkItems.length > 0 && selectedBulkApproveItems.length === 0
                      ? approveSkipNote
                      : undefined
                  }
                  onClick={() => setBulkStatus('approved')}
                >
                  Approve selected
                </Button>
                <Button
                  type="button"
                  variant="outline"
                  wrap
                  disabled={selectedBulkItems.length === 0 || selectedBulkItems.length > BULK_REVIEW_LIMIT}
                  onClick={() => setBulkStatus('needs_correction')}
                >
                  Send back for a fix
                </Button>
                {(selectedBulkItems.length > 0 || hiddenSelectedCount > 0) && (
                  <Button
                    type="button"
                    variant="ghost"
                    onClick={() => setSelectedIds(new Set())}
                  >
                    Clear
                  </Button>
                )}
              </div>
              {workspace.review_batches_available === true && (
                <p className="mt-1 text-xs text-neutral-600">If a shift can’t be saved, none in the group will be saved.</p>
              )}
              {hiddenSelectedCount > 0 && (
                <p className="mt-1.5 text-xs text-neutral-600" role="status" data-testid="bulk-hidden-note">
                  {hiddenSelectedCount === 1
                    ? "1 ticked shift is hidden by your search, so it won't be included."
                    : `${hiddenSelectedCount} ticked shifts are hidden by your search, so they won't be included.`}
                </p>
              )}
              {approveSkipNote && (
                <p className="mt-1.5 text-xs text-neutral-600" role="status" data-testid="bulk-approve-skip-note">
                  {approveSkipNote}
                </p>
              )}
              {uncheckedAfterRefusal.size > 0 && (
                <div
                  role="status"
                  data-testid="bulk-unchecked-note"
                  className="mt-2 flex flex-wrap items-start justify-between gap-2 rounded-xl border border-warning-300 bg-warning-50 px-3 py-2 text-xs text-warning-900"
                >
                  <p className="min-w-0 break-words">
                    Unchecked {Array.from(uncheckedAfterRefusal.values()).join(', ')}{' '}
                    because {uncheckedAfterRefusal.size === 1 ? 'it' : 'they'} changed. Open{' '}
                    {uncheckedAfterRefusal.size === 1 ? 'it' : 'each one'} to check the latest before approving.
                  </p>
                  <Button
                    type="button"
                    variant="ghost"
                    onClick={() => setUncheckedAfterRefusal(new Map())}
                  >
                    Dismiss
                  </Button>
                </div>
              )}
            </div>
          )}

          <ReviewBatchesPanel
            enabled={workspace.review_batches_available === true}
            reviewsApi={reviewsApi}
            refreshToken={batchesRefreshToken}
            shiftLabels={shiftLabels}
            onUndone={() => {
              refreshPanels();
              void loadWorkspace({ preserveSelection: true });
            }}
          />

          <ShiftChangeRequestsPanel
            reviewsApi={reviewsApi}
            refreshToken={batchesRefreshToken}
            onDecided={() => {
              // An applied change can move a shift's hours or status, so the cutoff card recounts too.
              refreshPanels();
              void loadWorkspace({ preserveSelection: true });
            }}
          />

          {/* Shift Queue List */}
          <section aria-label="Shifts list" aria-busy={loading || undefined} className="space-y-3">
            {overtimeWeeks.size > 0 && (!loading || shownQueryKey === currentQueryKey) && (
              <Card>
                <CardContent className="space-y-2 p-4">
                  <h2 className="text-sm font-semibold">Weekly overtime</h2>
                  <p className="text-xs text-neutral-600">Weekly totals can include estimated time from shifts missing a clock-out.</p>
                  <ul className="space-y-2 text-sm">
                    {Array.from(overtimeWeeks, ([key, week]) => (
                      <li key={key}>
                        <p className="break-words font-medium">{week.name} · Week of {formatGuamWorkDate(week.startsOn)}</p>
                        <p>{Math.round(week.worked / 36) / 100} hours this week, {Math.round(week.overtime / 36) / 100} overtime</p>
                        {week.scoped && <p className="text-xs text-neutral-600">Hours for the teams you review.</p>}
                      </li>
                    ))}
                  </ul>
                </CardContent>
              </Card>
            )}
            {loading && shownQueryKey !== currentQueryKey ? (
              <Card>
                <CardContent className="py-8 text-center text-sm text-neutral-500">
                  <p role="status">Loading shifts…</p>
                </CardContent>
              </Card>
            ) : visibleShifts.length === 0 ? (
              <Card>
                <CardContent className="space-y-3 py-10 text-center">
                  <p className="text-sm font-medium text-neutral-700">
                    {searchQuery.trim()
                      ? workspace.pagination?.next_cursor
                        ? `No shifts on this page match “${searchQuery.trim()}”. Check older shifts or clear the search.`
                        : `No shifts on this page match “${searchQuery.trim()}”.`
                      : workspace.pagination?.next_cursor
                        ? 'No matching shifts on this page. Check older shifts to continue.'
                        : statusFilter === 'needs_review' && !listNarrowedAfterCounts
                          ? 'Nothing left to do. Every shift here has been decided.'
                          : 'No shifts match the current filters on this page.'}
                  </p>
                  {searchQuery.trim() ? (
                    <Button type="button" variant="outline" onClick={() => setSearchQuery('')}>
                      Clear search
                    </Button>
                  ) : (statusFilter !== 'all' || listNarrowedAfterCounts) && workspace.summary.total_shifts > 0 && (
                    <Button type="button" variant="outline" onClick={seeAllCounted}>
                      See all {workspace.summary.total_shifts} shifts
                    </Button>
                  )}
                </CardContent>
              </Card>
            ) : (
              <ul className="space-y-2.5">
                {visibleShifts.map((shift) => {
                  const name = workerDisplayName(shift);
                  const stillClockedIn = isShiftStillClockedIn(shift);
                  const missingClockOut = Boolean(shift.auto_closure && !shift.effective.corrected);
                  const needsAttn = shiftNeedsAttention(shift);
                  const enteredStop = workerEnteredStop(shift);
                  const overtimeWaiting = isOvertimeWaiting(shift);
                  const canQuickApprove = canOneClickApprove(shift);
                  const canQuickApproveOvertime = canApproveOvertime(shift);
                  const isApproving = approvingShiftIds.has(shift.id);
                  const drawerActionLabel = overtimeWaiting
                    ? 'Review'
                    : shift.current_review_status === 'approved' || shift.current_review_status === 'denied'
                      ? 'Details'
                      : shift.current_review_status === 'pending' && !canQuickApprove
                        ? 'Review'
                        : 'Fix';
                  const drawerActionAriaLabel =
                    drawerActionLabel === 'Details'
                      ? `Details for ${name}'s shift`
                      : `${drawerActionLabel} ${name}'s shift`;
                  const exceptionLabels = shiftExceptionBadgeLabels(shift);
                  const policyReasons = policyAttentionReasons(shift);

                  // A per-worker color (status is on the card's badges); a ring marks shifts that need attention.
                  const avatarTone = `${workerAvatarTone(shift.clock_subject_id || name)}${
                    needsAttn ? ' ring-2 ring-warning-400' : ''
                  }`;

                  return (
                    <li key={shift.id}>
                      <article
                        data-testid={`shift-row-${shift.id}`}
                        className={`rounded-2xl border bg-white p-4 shadow-xs transition ${
                          needsAttn
                            ? 'border-warning-300 bg-gradient-to-r from-warning-50/50 via-white to-white'
                            : 'border-neutral-200 hover:border-neutral-300'
                        }`}
                      >
                        <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
                          {/* Worker + Time Summary */}
                          <div className="flex min-w-0 flex-1 items-start gap-3">
                            {canBulkReview && isBulkReviewEligible(shift) && (
                              <input
                                type="checkbox"
                                className="mt-2.5 h-4 w-4 shrink-0"
                                aria-label={`Select ${name} on ${shift.effective.clock_in_work_date}`}
                                checked={selectedIds.has(shift.id)}
                                title={shift.current_review_status === 'approved' ? 'Already approved. Tick it to send it back for a fix.' : undefined}
                                onChange={(e) => toggleShiftSelected(shift.id, e.target.checked)}
                              />
                            )}
                            <span
                              aria-hidden="true"
                              className={`hidden h-9 w-9 shrink-0 items-center justify-center rounded-full text-xs font-bold sm:inline-flex ${avatarTone}`}
                            >
                              {workerInitials(name)}
                            </span>
                            <div className="min-w-0 flex-1 space-y-1">
                              <div className="flex items-start justify-between gap-2">
                                <div className="min-w-0">
                                  <h2 className="break-words text-sm font-semibold text-neutral-900">
                                    {name}
                                  </h2>
                                  {uncheckedAfterRefusal.has(shift.id) && (
                                    <Badge variant="warning" className="mt-1">Changed, check first</Badge>
                                  )}
                                  <p className="mt-0.5 text-xs text-neutral-500">
                                    {shift.review_group?.name || 'Unassigned'}
                                    {' · '}
                                    {shiftSourceLabel(shift)}
                                  </p>
                                </div>
                                {/* Mobile hours readout top-right */}
                                <div className="shrink-0 text-right lg:hidden">
                                  <p className="text-base font-bold tabular-nums text-neutral-900">
                                    {formatSecondsAsHours(shift.compensable_time.known_compensable_worked_seconds)}
                                  </p>
                                  {missingClockOut && <p className="text-xs font-medium text-warning-800">Estimated</p>}
                                </div>
                              </div>

                              <p className="text-sm font-medium text-neutral-800">
                                {formatGuamWorkDate(shift.effective.clock_in_work_date)}
                                {' · '}
                                {formatGuamClockTime(shift.effective.clocked_in_at)}
                                {' – '}
                                {stillClockedIn
                                  ? 'Still clocked in'
                                  : missingClockOut ? <span className="text-warning-800">Clock-out missing</span>
                                  : shift.effective.clocked_out_at
                                    ? formatGuamClockTime(shift.effective.clocked_out_at)
                                    : humanizeStatus(shift.status)}
                                {enteredStop && endsAtWorkerEnteredStop(shift, enteredStop) && (
                                  <span
                                    className="mt-0.5 block text-xs font-medium text-warning-800"
                                    data-testid="shift-row-worker-entered-stop"
                                  >
                                    Worker-entered stop time (recorded at {enteredStop.recordedLabel})
                                  </span>
                                )}
                              </p>

                              <p className="text-xs text-neutral-500">
                                {formatShiftBreakSummary(shift)}
                              </p>

                              <div className="flex flex-wrap items-center gap-1.5 pt-0.5">
                                <Badge variant={shiftStatusBadge(shift)}>
                                  {shiftStatusLabel(shift)}
                                </Badge>
                                {stillClockedIn && (shift.stuck
                                  ? <Badge variant="danger">May have forgotten to clock out</Badge>
                                  : <Badge variant="warning">Still clocked in</Badge>)}
                                {shift.period_lock && <Badge variant="outline">In a locked period</Badge>}
                                {shift.hours_alert?.triggered && !shift.compensable_time.overtime_flagged && <Badge variant="warning">Hours alert</Badge>}
                                {(shift.work_category?.switches.length ?? 0) > 0 && <Badge variant="outline">Switched work</Badge>}
                                {shift.auto_approved && <Badge variant="info">Auto-approved</Badge>}
                                {shift.effective.corrected && <Badge variant="outline">Edited</Badge>}
                                {shift.self_review_blocked && <Badge variant="outline">Own shift</Badge>}
                                {shift.location_flagged && <Badge variant="warning">Location check</Badge>}
                                {shift.compensable_time.overtime_flagged && (
                                  <Badge variant="warning">
                                    {OT_STATUS_LABEL[shift.compensable_time.overtime_authorization_status]}
                                  </Badge>
                                )}
                                {exceptionLabels.map((label) => (
                                  <Badge key={label} variant="warning">
                                    {label}
                                  </Badge>
                                ))}
                                {policyReasons.map((reason) => (
                                  <Badge key={reason.key} variant="warning">
                                    {reason.label}
                                  </Badge>
                                ))}
                                <AttendanceBadge attendance={shift.attendance} />
                              </div>
                              {overtimeWaiting && (
                                <p className="text-xs text-warning-800" data-testid="shift-row-overtime-waiting">
                                  {canQuickApproveOvertime
                                    ? 'The hours are approved. The overtime still needs a yes or no: approve it here, or open Review to say no.'
                                    : 'The hours are approved. The overtime still needs a yes or no.'}
                                </p>
                              )}
                              {policyReasons.length > 0 && (
                                <p className="text-xs text-warning-800" data-testid="shift-row-policy-reasons">
                                  {policyReasons.map((reason) => reason.detail).join(' · ')}
                                </p>
                              )}
                              {(shift.short_lunches ?? []).map((lunch) => {
                                const canMarkPaid = !shift.self_review_blocked && (!shift.period_lock || canCorrectLocked);
                                return (
                                  <ShortLunchNote key={lunch.break_id} lunch={lunch} canMarkPaid={canMarkPaid}>
                                    {canMarkPaid && (
                                      <Button
                                        type="button"
                                        size="sm"
                                        variant="outline"
                                        aria-label={`Open ${name}'s shift to mark the lunch paid`}
                                        onClick={() => void openShiftDrawer(shift.id)}
                                      >
                                        Open to mark paid
                                      </Button>
                                    )}
                                  </ShortLunchNote>
                                );
                              })}
                              {needsReapproval(shift) && shift.reapproval_reason && (
                                <p className="text-xs text-warning-800" data-testid="shift-row-reapproval-reason">
                                  {shift.reapproval_reason.summary}
                                </p>
                              )}
                            </div>
                          </div>

                          {/* Desktop Hours + Row Actions */}
                          <div className="flex flex-col gap-2 lg:shrink-0 lg:flex-row lg:items-center lg:gap-4">
                            <div className="hidden text-right lg:block">
                              <p className="text-base font-bold tabular-nums text-neutral-900">
                                {formatSecondsAsHours(shift.compensable_time.known_compensable_worked_seconds)}
                              </p>
                              {missingClockOut && <p className="text-xs font-medium text-warning-800">Estimated</p>}
                            </div>

                            {/* Two equal halves on every row: Approve on the left, the drawer action always on the right. */}
                            <div data-testid="shift-row-actions" className="grid grid-cols-2 gap-2 lg:w-80">
                              {(canQuickApprove || canQuickApproveOvertime) && (
                                <Button
                                  type="button"
                                  variant="success"
                                  loading={isApproving}
                                  loadingLabel="Approving…"
                                  disabled={isApproving}
                                  aria-label={`Approve ${name}'s ${canQuickApproveOvertime ? 'overtime' : 'shift'}`}
                                  onClick={() => void handleQuickApprove(shift)}
                                >
                                  {!canQuickApproveOvertime && <Check className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />}
                                  {canQuickApproveOvertime ? 'Approve overtime' : 'Approve'}
                                </Button>
                              )}
                              <Button
                                type="button"
                                variant={needsAttn && !canQuickApprove && !canQuickApproveOvertime ? 'warning' : 'outline'}
                                aria-label={drawerActionAriaLabel}
                                className="col-start-2"
                                onClick={() => void openShiftDrawer(shift.id)}
                              >
                                <SlidersHorizontal className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />
                                {drawerActionLabel}
                              </Button>
                            </div>
                          </div>
                        </div>
                      </article>
                    </li>
                  );
                })}
              </ul>
            )}

            {(pageCursors.length > 1 || workspace.pagination?.next_cursor) && (
              <div className="flex items-center justify-between gap-2 pt-2">
                <Button
                  type="button"
                  variant="outline"
                  disabled={loading || pageCursors.length === 1}
                  onClick={() => changeQueuePage(pageCursors.slice(0, -1))}
                >
                  {sortOrder === 'oldest' ? 'Older shifts' : 'Newer shifts'}
                </Button>
                <Button
                  type="button"
                  variant="outline"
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
          </section>
        </>
      )}

      {/* Slide-over Fix / Details Drawer */}
      <ClockOutDialog
        target={clockOutTarget}
        clockOut={clockOut}
        returnFocusRef={clockOutReturnRef}
        onClose={() => setClockOutTarget(null)}
        onDone={(result, target) => {
          setClockOutTarget(null);
          showSavedFeedback(clockOutSavedMessage(result, target));
          refreshPanels();
          void loadWorkspaceRef.current({ preserveSelection: false });
        }}
      />

      <ShiftFixDrawer
        open={drawerOpen}
        onClose={closeDrawer}
        returnFocusRef={drawerReturnFocusRef}
        onAfterClose={() => {
          if (focusAfterSaveRef.current) {
            focusAfterSaveRef.current.dialogClosed = true;
            settleFocusAfterSave();
            return;
          }
          // Nothing to return to (the opener is gone): focus the heading without scrolling.
          if (!document.activeElement || document.activeElement === document.body) {
            headingRef.current?.focus({ preventScroll: true });
          }
        }}
        audience={audience}
        canAttest={canAttest}
        onClockOut={selectedShift?.employee ? () => {
          const shift = selectedShift;
          const employee = shift.employee;
          if (!employee) return;
          clockOutReturnRef.current = drawerReturnFocusRef.current;
          closeDrawer(true);
          const openBreak = shift.breaks.find((brk) => brk.status === 'active' && !brk.ended_at);
          setClockOutTarget({
            employeeId: employee.id, name: workerDisplayName(shift), shiftId: shift.id, clockedInAt: shift.effective.clocked_in_at,
            openBreak: openBreak ? { type: openBreak.break_type, label: openBreak.break_type_label, startedAt: openBreak.started_at } : null,
            breakRules: null,
            forgotten: shift.stuck === true,
          });
          // The company's break limits come with Who's working; until (or unless) they load, the
          // dialog states the rule in general words.
          if (openBreak) {
            const loadBoard = audience === 'client' ? getClientWhosWorking
              : audience === 'supervisor' ? supervisorTimekeepingTodayApi.getWhosWorking : staffTimekeepingTodayApi.getWhosWorking;
            void loadBoard().then((board) => {
              const rules = breakRulesFrom(board);
              if (rules) setClockOutTarget((current) => (current?.shiftId === shift.id ? { ...current, breakRules: rules } : current));
            }, () => undefined);
          }
        } : undefined}
        shift={selectedShift}
        detailLoading={detailLoading}
        saving={saving}
        error={error}
        conflictMessage={conflictMessage}
        refreshBlocked={Boolean(requestedShiftId && refreshBlockedShiftId === requestedShiftId)}
        onRetryRefresh={() => {
          if (requestedShiftId) void openShiftDrawer(requestedShiftId);
        }}
        onLunchPaid={(saved) => {
          if (selectedShiftIdRef.current !== saved.id) return;
          setSelectedShift(saved);
          hydrateFormsFromShift(saved);
          updateShiftInWorkspace(saved);
          refreshPanels();
          void loadWorkspaceRef.current({ preserveSelection: true });
        }}
        onRefreshShiftInPlace={({ hydrate }) => {
          if (requestedShiftId) void refreshLockState(requestedShiftId, selectionSeqRef.current, hydrate);
        }}
        decisionStatus={decisionStatus}
        onDecisionStatusChange={(status) => {
          setError('');
          setDecisionStatus(status);
          setDecisionStatusEdited(true);
        }}
        otStatus={otStatus}
        onOtStatusChange={(status) => {
          setError('');
          setOtStatus(status);
          setOtStatusEdited(true);
        }}
        decisionReason={decisionReason}
        onDecisionReasonChange={(value) => {
          setError('');
          setDecisionReason(value);
        }}
        isDecisionReasonRequired={isDecisionReasonRequired}
        isDecisionSubmitDisabled={isDecisionSubmitDisabled}
        onDecisionSubmit={(e) => void handleDecisionSubmit(e)}
        corrClockIn={corrClockIn}
        corrClockOut={corrClockOut}
        corrPaidBreakMins={corrPaidBreakMins}
        corrUnpaidBreakMins={corrUnpaidBreakMins}
        corrPaidBreakEdited={corrPaidBreakEdited}
        corrUnpaidBreakEdited={corrUnpaidBreakEdited}
        paidBreakError={paidBreakError}
        unpaidBreakError={unpaidBreakError}
        hasTimeEdits={hasTimeEdits}
        onCorrClockInChange={(value) => {
          handleTimeFieldEdit();
          setCorrClockIn(value);
          setCorrClockInTouched(true);
        }}
        onCorrClockOutChange={(value) => {
          handleTimeFieldEdit();
          setCorrClockOut(value);
          setCorrClockOutTouched(true);
        }}
        onCorrPaidBreakChange={(value) => {
          handleTimeFieldEdit();
          setCorrPaidBreakMins(value);
          setCorrPaidBreakTouched(true);
        }}
        onCorrUnpaidBreakChange={(value) => {
          handleTimeFieldEdit();
          setCorrUnpaidBreakMins(value);
          setCorrUnpaidBreakTouched(true);
        }}
        realBreakDrafts={realBreakDrafts}
        onUpdateRealBreak={updateRealBreak}
        correctionPreview={correctionPreview}
        correctionStatus={correctionStatus}
        corrExportRequired={corrExportRequired}
        corrExportConfirmed={corrExportConfirmed}
        onCorrExportConfirmedChange={(checked) => { setCorrExportConfirmed(checked); setError(''); }}
        onSaveTimeEditsOnly={() => void handleSaveTimeEditsOnly()}
        staleDecisionDraft={staleDecisionDraft}
        onReapplyStaleDecision={reapplyStaleDecisionDraft}
        onDismissStaleDecision={() => setStaleDecisionDraft(null)}
        staleCorrectionDraft={staleCorrectionDraft}
        realBreaksStaleEdited={realBreaksStaleEdited}
        onReapplyStaleCorrection={reapplyStaleCorrectionDraft}
        onDismissStaleCorrection={() => setStaleCorrectionDraft(null)}
        attestType={attestType}
        onAttestTypeChange={(value) => { setError(''); setAttestType(value); }}
        attestWorkDate={attestWorkDate}
        onAttestWorkDateChange={(value) => { setError(''); setAttestWorkDate(value); }}
        attestRelatedShiftId={attestRelatedShiftId}
        onAttestRelatedShiftIdChange={(value) => { setError(''); setAttestRelatedShiftId(value); }}
        attestReason={attestReason}
        onAttestReasonChange={(value) => { setError(''); setAttestReason(value); }}
        attestEvidence={attestEvidence}
        onAttestEvidenceChange={(value) => { setError(''); setAttestEvidence(value); }}
        onAttestSubmit={(e) => void handleAttestSubmit(e)}
        canCorrectLocked={canCorrectLocked}
        lockAcknowledged={lockAcknowledged}
        onLockAcknowledgedChange={(checked) => { setLockAcknowledged(checked); setError(''); }}
        lockBlocked={lockBlocked}
        isMutationBlocked={isMutationBlocked}
      />

      {canBulkReview && (
        <BulkReviewDialog
          open={bulkStatus !== null}
          status={bulkStatus ?? 'approved'}
          items={bulkStatus === 'approved' ? selectedBulkApproveItems : selectedBulkItems}
          skippedNote={bulkStatus === 'approved' ? approveSkipNote : ''}
          bulkDecide={reviewsApi.bulkDecide}
          onRefused={(rows) => {
            bulkRefusedRef.current = new Map(rows.map((row) => [row.shift_id, row.label]));
          }}
          onRefreshList={() => {
            setBulkStatus(null);
            // Another reviewer may have decided a refused shift, so the cutoff card recounts too.
            refreshPanels();
            void loadWorkspace({ preserveSelection: true });
          }}
          allOrNothing={workspace?.review_batches_available === true}
          onClose={(changed) => {
            setBulkStatus(null);
            if (changed) {
              setSelectedIds((current) => new Set(hiddenTicks(current)));
              setUncheckedAfterRefusal(new Map());
              refreshPanels();
              setBatchesRefreshToken((token) => token + 1);
              void loadWorkspace({ preserveSelection: true });
            }
          }}
        />
      )}
        </section>
      )}
    </div>
  );
}

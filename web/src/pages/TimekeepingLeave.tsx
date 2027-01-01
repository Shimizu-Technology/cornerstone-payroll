import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import { guamBusinessDate, guamBusinessDateFromTimestamp } from '@/lib/payrollBusinessDate';
import {
  formatLeaveDay,
  formatLeaveStamp,
  formatLeaveWindow,
  timekeepingLeaveApi,
  type LeaveScheduleConflict,
  type LeaveStatus,
  type LeaveStatusFilter,
  type ReviewLeaveRequest,
  type LeaveReviewWorkspace,
  type TimekeepingLeaveApi,
} from '@/services/timekeeping-leave';
import { formatShiftRange } from '@/services/timekeeping-schedule';

const FILTERS: { key: LeaveStatusFilter; label: string }[] = [
  { key: 'open', label: 'Needs attention' },
  { key: 'pending', label: 'Waiting' },
  { key: 'approved', label: 'Approved' },
  { key: 'declined', label: 'Declined' },
  { key: 'cancelled', label: 'Cancelled' },
  { key: 'all', label: 'All' },
];

const STATUS_BADGE: Record<LeaveStatus, 'warning' | 'success' | 'danger' | 'outline'> = {
  pending: 'warning',
  approved: 'success',
  declined: 'danger',
  cancelled: 'outline',
};

const ACTION_BUTTON = 'min-h-11';

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

function errorMessage(err: unknown, fallback: string): string {
  return err instanceof Error && err.message ? err.message : fallback;
}

function conflictsFrom(err: unknown): LeaveScheduleConflict[] | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const raw = (err.data as Record<string, unknown>).conflicts;
  if (!Array.isArray(raw)) return null;
  return raw.filter((row): row is LeaveScheduleConflict => !!row && typeof row === 'object' && 'id' in row && 'starts_at' in row);
}

type DialogKind = 'approve' | 'decline' | 'change';

interface DialogState {
  kind: DialogKind;
  request: ReviewLeaveRequest;
}

interface TimekeepingLeaveProps {
  audience?: 'staff' | 'supervisor';
  leaveApi?: TimekeepingLeaveApi;
}

function ConflictList({ conflicts }: { conflicts: LeaveScheduleConflict[] }): ReactElement {
  return (
    <ul className="mt-1 list-disc space-y-0.5 pl-5">
      {conflicts.map((shift) => (
        <li key={shift.id}>
          {formatLeaveDay(shift.work_date)}, {formatShiftRange(shift.starts_at, shift.ends_at)}
          {shift.worked && ' (has recorded work, cannot be cleared)'}
        </li>
      ))}
    </ul>
  );
}

/**
 * Leave requests for staff and company-scoped time supervisors (#878). The API
 * decides company access, review groups, self-review, undo windows and the
 * schedule conflict rule; this page shows what it allows. No leave balance is
 * shown or changed: a request records availability only.
 */
export default function TimekeepingLeave({ audience = 'staff', leaveApi = timekeepingLeaveApi }: TimekeepingLeaveProps = {}): ReactElement {
  const [workspace, setWorkspace] = useState<LeaveReviewWorkspace | null>(null);
  const [filter, setFilter] = useState<LeaveStatusFilter>('open');
  const [loading, setLoading] = useState(true);
  const [switchedOff, setSwitchedOff] = useState(false);
  const [loadError, setLoadError] = useState('');
  const [toast, setToast] = useState<{ tone: 'success' | 'error'; text: string } | null>(null);
  const [busyId, setBusyId] = useState<number | null>(null);

  const [dialog, setDialog] = useState<DialogState | null>(null);
  const [reason, setReason] = useState('');
  const [changeTo, setChangeTo] = useState<'approved' | 'declined' | 'pending'>('declined');
  const [dialogConflicts, setDialogConflicts] = useState<LeaveScheduleConflict[]>([]);
  const [dialogError, setDialogError] = useState('');
  const [saving, setSaving] = useState(false);
  const requestSeqRef = useRef(0);
  // The filter in effect now, so a reload after an action or an error never uses a stale render's filter.
  const filterRef = useRef<LeaveStatusFilter>(filter);
  filterRef.current = filter;
  const returnFocusRef = useRef<HTMLElement | null>(null);

  const load = useCallback(async (status: LeaveStatusFilter) => {
    const seq = ++requestSeqRef.current;
    setLoading(true);
    setLoadError('');
    try {
      const data = await leaveApi.getWorkspace(status);
      if (seq !== requestSeqRef.current) return;
      setWorkspace(data);
      setSwitchedOff(false);
    } catch (err) {
      if (seq !== requestSeqRef.current) return;
      if (err instanceof ApiError && err.status === 404) setSwitchedOff(true);
      else setLoadError(errorMessage(err, 'Leave requests did not load. Refresh to try again.'));
    } finally {
      if (seq === requestSeqRef.current) setLoading(false);
    }
  }, [leaveApi]);

  useEffect(() => {
    void load(filter);
  }, [filter, load]);

  const canResolve = workspace?.can_resolve_schedule_conflicts === true;

  function openDialog(kind: DialogKind, request: ReviewLeaveRequest) {
    returnFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    setDialog({ kind, request });
    setReason('');
    setChangeTo(request.status === 'approved' ? 'declined' : 'approved');
    setDialogConflicts(kind === 'approve' || (kind === 'change' && request.status !== 'approved') ? request.schedule_conflicts : []);
    setDialogError('');
  }

  async function finish(message: string) {
    setToast({ tone: 'success', text: message });
    await load(filterRef.current);
  }

  async function runDialog() {
    if (!dialog) return;
    const { kind, request } = dialog;
    const confirmIds = dialogConflicts.length > 0 ? dialogConflicts.map((shift) => shift.id) : undefined;
    setSaving(true);
    setDialogError('');
    try {
      if (kind === 'approve') {
        await leaveApi.approve(request.id, {
          expected_version: request.version,
          ...(reason.trim() ? { reason: reason.trim() } : {}),
          ...(confirmIds ? { resolve_conflicting_shift_ids: confirmIds } : {}),
        });
        setDialog(null);
        await finish(`Approved ${request.employee.full_name}'s ${request.leave_type_label.toLowerCase()} request.`);
      } else if (kind === 'decline') {
        await leaveApi.decline(request.id, { expected_version: request.version, reason: reason.trim() });
        setDialog(null);
        await finish(`Declined ${request.employee.full_name}'s request. They can see your reason.`);
      } else {
        await leaveApi.changeDecision(request.id, {
          expected_version: request.version,
          to_status: changeTo,
          reason: reason.trim(),
          ...(changeTo === 'approved' && confirmIds ? { resolve_conflicting_shift_ids: confirmIds } : {}),
        });
        setDialog(null);
        await finish(`Changed the decision for ${request.employee.full_name}. The earlier decision stays in the history.`);
      }
    } catch (err) {
      const code = errorCode(err);
      const conflicts = conflictsFrom(err);
      if (conflicts && (code === 'leave_schedule_conflict' || code === 'leave_schedule_conflict_changed' || code === 'leave_conflicts_worked_shift')) {
        setDialogConflicts(conflicts);
      }
      const message = errorMessage(err, 'That did not save. Refresh and try again.');
      if (code === 'leave_request_changed' || code === 'leave_request_not_pending') {
        // The request moved on: drop the dialog and its old version, and show the current list.
        setDialog(null);
        setDialogConflicts([]);
        setToast({ tone: 'error', text: message });
        void load(filterRef.current);
      } else {
        setDialogError(message);
      }
    } finally {
      setSaving(false);
    }
  }

  async function approveDirect(request: ReviewLeaveRequest) {
    if (request.schedule_conflicts.length > 0) {
      openDialog('approve', request);
      return;
    }
    if (busyId !== null) return;
    setBusyId(request.id);
    try {
      await leaveApi.approve(request.id, { expected_version: request.version });
      await finish(`Approved ${request.employee.full_name}'s ${request.leave_type_label.toLowerCase()} request.`);
    } catch (err) {
      if (errorCode(err) === 'leave_schedule_conflict') {
        await load(filterRef.current);
        openDialog('approve', { ...request, schedule_conflicts: conflictsFrom(err) ?? [] });
      } else if (errorCode(err) === 'leave_request_changed' || errorCode(err) === 'leave_request_not_pending') {
        void load(filterRef.current);
        setToast({ tone: 'error', text: errorMessage(err, 'Could not approve the request.') });
      } else {
        setToast({ tone: 'error', text: errorMessage(err, 'Could not approve the request.') });
      }
    } finally {
      setBusyId(null);
    }
  }

  async function undo(request: ReviewLeaveRequest) {
    if (busyId !== null) return;
    setBusyId(request.id);
    try {
      await leaveApi.undoDecision(request.id, { expected_version: request.version });
      await finish(`Undid your decision. ${request.employee.full_name}'s request is waiting again.`);
    } catch (err) {
      setToast({ tone: 'error', text: errorMessage(err, 'Could not undo the decision.') });
      void load(filterRef.current);
    } finally {
      setBusyId(null);
    }
  }

  if (loading && !workspace) {
    return <div className="p-6 text-sm text-neutral-600" role="status">Loading leave requests…</div>;
  }
  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">Leave requests are off for this company. They need Phone clock on, and for a live client, cutoff notices too.</Alert>
      </div>
    );
  }
  if (!workspace) {
    return <div className="p-6"><Alert tone="error">{loadError || 'Leave requests did not load.'}</Alert></div>;
  }

  const dialogRequest = dialog?.request ?? null;
  const today = guamBusinessDateFromTimestamp(workspace.server_time) || guamBusinessDate();
  const conflictBlocked = dialogConflicts.some((shift) => shift.worked) || (dialogConflicts.length > 0 && !canResolve);
  const reasonRequired = dialog?.kind === 'decline' || dialog?.kind === 'change';
  const needsConflictResolution = dialog?.kind === 'approve' || (dialog?.kind === 'change' && changeTo === 'approved');
  const dialogValid = (!reasonRequired || reason.trim() !== '') && !(needsConflictResolution && conflictBlocked);
  const confirmLabel = dialog?.kind === 'decline'
    ? 'Decline request'
    : dialog?.kind === 'change'
      ? (changeTo === 'approved' && dialogConflicts.length > 0
          ? `Clear ${dialogConflicts.length} ${dialogConflicts.length === 1 ? 'shift' : 'shifts'} and approve`
          : 'Change decision')
      : dialogConflicts.length > 0
        ? `Clear ${dialogConflicts.length} ${dialogConflicts.length === 1 ? 'shift' : 'shifts'} and approve`
        : 'Approve';

  return (
    <div className={audience === 'staff' ? 'space-y-6 p-6' : 'space-y-6'}>
      <div>
        <h1 className="text-2xl font-semibold">Leave requests</h1>
        <p className="mt-1 text-sm text-neutral-600">
          {workspace.supervisor_view
            ? 'Time off requested by teams you review. Another reviewer decides your own requests.'
            : 'Time off requested by workers. Requests record availability only; no leave balance is added or used.'}
        </p>
      </div>

      <nav aria-label="Leave request filters" data-scroll-row className="-mx-1 flex items-center gap-2 overflow-x-auto whitespace-nowrap px-1">
        {FILTERS.map((item) => (
          <button
            key={item.key}
            type="button"
            aria-pressed={filter === item.key}
            className={`inline-flex min-h-11 shrink-0 items-center rounded-full border px-4 text-sm font-medium ${filter === item.key ? 'border-primary-600 bg-primary-50 text-primary-800' : 'border-neutral-300 text-neutral-700 hover:bg-neutral-100'}`}
            onClick={() => setFilter(item.key)}
          >
            {item.label}
          </button>
        ))}
      </nav>

      {loadError && <Alert tone="error">{loadError}</Alert>}
      {workspace.requests.length === 0 && (
        <p className="rounded-xl border border-dashed p-6 text-sm text-neutral-600">
          {filter === 'open' ? 'No requests need attention right now.' : 'No requests match this filter.'}
        </p>
      )}

      <ul className="space-y-4" aria-busy={loading}>
        {workspace.requests.map((request) => {
          const busy = busyId === request.id;
          const hasPassed = request.end_date < today;
          return (
            <li key={request.id}>
              <Card>
                <CardContent className="space-y-3 p-4 sm:p-5">
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div className="min-w-0">
                      <p className="font-semibold">{request.employee.full_name}</p>
                      <p className="text-sm text-neutral-700">
                        {request.leave_type_label}
                        {request.other_description ? `: ${request.other_description}` : ''} · {formatLeaveWindow(request)}
                        {!request.partial_day && ` · ${request.day_count} ${request.day_count === 1 ? 'day' : 'days'}`}
                      </p>
                    </div>
                    <Badge variant={STATUS_BADGE[request.status]}>{request.status_label}</Badge>
                  </div>
                  {hasPassed && (
                    <p className="text-sm font-medium text-neutral-700">
                      {request.start_date === request.end_date ? 'This day has passed' : 'These days have passed'}
                    </p>
                  )}
                  {request.note && <p className="text-sm text-neutral-700">Worker note: {request.note}</p>}
                  {request.decision_reason && (
                    <p className="text-sm text-neutral-700">
                      Reason{request.decided_by_name ? ` (${request.decided_by_name})` : ''}: {request.decision_reason}
                    </p>
                  )}
                  {request.schedule_conflicts.length > 0 && (
                    <Alert tone="warning">
                      Scheduled during this leave:
                      <ConflictList conflicts={request.schedule_conflicts} />
                    </Alert>
                  )}
                  {request.self_review_blocked && (
                    <p className="text-sm text-neutral-600">This is your own request. Another reviewer must decide it.</p>
                  )}
                  <div className="flex min-h-11 flex-wrap items-center gap-2">
                    {request.status === 'pending' && (
                      <>
                        <Button className={ACTION_BUTTON} disabled={!request.can_decide || busy} loading={busy} onClick={() => { void approveDirect(request); }}>
                          Approve
                        </Button>
                        <Button className={ACTION_BUTTON} variant="outline" disabled={!request.can_decide || busy} onClick={() => openDialog('decline', request)}>
                          Decline
                        </Button>
                      </>
                    )}
                    {(request.status === 'approved' || request.status === 'declined') && (
                      <>
                        <Button className={ACTION_BUTTON} variant="outline" disabled={!request.can_undo_decision || busy} loading={busy} onClick={() => { void undo(request); }}>
                          {request.can_undo_decision && request.undo_decision_until
                            ? `Undo (until ${formatLeaveStamp(request.undo_decision_until)})`
                            : 'Undo'}
                        </Button>
                        <Button className={ACTION_BUTTON} variant="outline" disabled={!request.can_change_decision || busy} onClick={() => openDialog('change', request)}>
                          Change decision
                        </Button>
                      </>
                    )}
                  </div>
                  <details className="text-sm">
                    <summary className="min-h-11 cursor-pointer py-2 font-medium text-neutral-700">History ({request.history.length})</summary>
                    <ol className="space-y-1 border-l pl-4">
                      {request.history.map((event) => (
                        <li key={event.version}>
                          <span className="font-medium">{event.label}</span> · {formatLeaveStamp(event.at)}
                          {event.actor_label ? ` · ${event.actor_label}` : ''}
                          {event.reason && <span className="block text-neutral-600">{event.reason}</span>}
                          {event.cleared_shift_count > 0 && (
                            <span className="block text-neutral-600">
                              Cleared {event.cleared_shift_count} scheduled {event.cleared_shift_count === 1 ? 'shift' : 'shifts'}
                            </span>
                          )}
                        </li>
                      ))}
                    </ol>
                  </details>
                </CardContent>
              </Card>
            </li>
          );
        })}
      </ul>

      {/* A toast over the layout, so feedback never moves the button that was tapped (UI-07). */}
      <div className="pointer-events-none fixed inset-x-0 bottom-4 z-40 flex justify-center px-4" aria-live="polite">
        {toast && (
          <div className="pointer-events-auto flex max-w-lg items-start gap-3 shadow-lg">
            <Alert tone={toast.tone}>
              {toast.text}
              <button type="button" className="ml-3 min-h-11 font-medium underline underline-offset-2" onClick={() => setToast(null)}>Dismiss</button>
            </Alert>
          </div>
        )}
      </div>

      <Dialog open={dialog !== null} onOpenChange={(open) => { if (!open && !saving) setDialog(null); }} returnFocusRef={returnFocusRef}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>
              {dialog?.kind === 'decline' ? 'Decline this request?' : dialog?.kind === 'change' ? 'Change the decision' : 'Approve this request?'}
            </DialogTitle>
            <DialogDescription>
              {dialogRequest && `${dialogRequest.employee.full_name}: ${dialogRequest.leave_type_label}, ${formatLeaveWindow(dialogRequest)}.`}
              {dialog?.kind === 'decline' && ' The worker sees your reason.'}
              {dialog?.kind === 'change' && ' The earlier decision stays in the history, and the worker sees your reason.'}
            </DialogDescription>
          </DialogHeader>
          {dialog?.kind === 'change' && (
            <fieldset className="space-y-1 text-sm">
              <legend className="mb-1 font-medium">New decision</legend>
              {(['approved', 'declined', 'pending'] as const).filter((option) => option !== dialogRequest?.status).map((option) => (
                <label key={option} className="flex min-h-11 items-center gap-2">
                  <input
                    type="radio"
                    name="leave-change-to"
                    className="h-4 w-4"
                    checked={changeTo === option}
                    onChange={() => {
                      setChangeTo(option);
                      setDialogConflicts(option === 'approved' && dialogRequest ? dialogRequest.schedule_conflicts : []);
                    }}
                  />
                  {option === 'approved' ? 'Approve' : option === 'declined' ? 'Decline' : 'Back to waiting for review'}
                </label>
              ))}
            </fieldset>
          )}
          {needsConflictResolution && dialogConflicts.length > 0 && (
            <Alert tone="warning">
              {canResolve && !conflictBlocked
                ? `Approving clears ${dialogConflicts.length === 1 ? 'this scheduled shift' : `these ${dialogConflicts.length} scheduled shifts`}. Cleared shifts stay in the history with this leave as the reason.`
                : dialogConflicts.some((shift) => shift.worked)
                  ? 'A shift during this leave already has recorded work, so it cannot be cleared. Decline instead, or ask the worker to change the request.'
                  : 'This worker is scheduled during the leave. Ask someone who manages the weekly schedule to clear these shifts first.'}
              <ConflictList conflicts={dialogConflicts} />
            </Alert>
          )}
          <label className="block text-sm">
            <span className="mb-1 block font-medium">{reasonRequired ? 'Reason' : 'Note (optional)'}</span>
            <Input value={reason} onChange={(e) => setReason(e.target.value)} maxLength={500} />
          </label>
          {dialogError && <Alert tone="error">{dialogError}</Alert>}
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setDialog(null)}>Cancel</Button>
            <Button disabled={saving || !dialogValid} loading={saving} onClick={() => { void runDialog(); }}>
              {confirmLabel}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}

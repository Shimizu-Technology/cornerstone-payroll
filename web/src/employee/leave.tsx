import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { ArrowLeft, CalendarDays, CalendarOff, RefreshCw } from 'lucide-react';
import { Link } from 'react-router';
import { EmployeeApiError } from './api';
import { useIsContractor, useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import type { WorkerLeaveRequest, WorkerLeaveState, WorkerLeaveStatus } from './leave-contracts';
import { Card, Chip, EmpButton, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData } from './useEmployeeData';

const TIME_ZONE = 'Pacific/Guam';

const STATUS_TONE: Record<WorkerLeaveStatus, 'warn' | 'good' | 'bad' | 'neutral'> = {
  pending: 'warn',
  approved: 'good',
  declined: 'bad',
  cancelled: 'neutral',
};

// Leave dates are Guam calendar dates; format them as plain dates so the
// phone's own time zone never moves a day.
function dayLabel(date: string): string {
  const parsed = new Date(`${date}T00:00:00Z`);
  if (Number.isNaN(parsed.getTime())) return date;
  return new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric', timeZone: 'UTC' }).format(parsed);
}

function clockTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return new Intl.DateTimeFormat('en-US', { timeZone: TIME_ZONE, hour: 'numeric', minute: '2-digit' }).format(date);
}

function stamp(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return new Intl.DateTimeFormat('en-US', { timeZone: TIME_ZONE, month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }).format(date);
}

function windowLabel(request: WorkerLeaveRequest): string {
  if (request.partialDay) return `${dayLabel(request.startDate)}, ${clockTime(request.startsAt)} – ${clockTime(request.endsAt)}`;
  if (request.startDate === request.endDate) return dayLabel(request.startDate);
  return `${dayLabel(request.startDate)} – ${dayLabel(request.endDate)} (${request.dayCount} days)`;
}

function minutesFromTime(value: string): number | null {
  const match = /^(\d{2}):(\d{2})$/.exec(value);
  if (!match) return null;
  const minutes = Number(match[1]) * 60 + Number(match[2]);
  return minutes < 1440 ? minutes : null;
}

function problemMessage(error: unknown): string {
  if (!(error instanceof EmployeeApiError)) return 'That did not save. Try again.';
  switch (error.kind) {
    case 'leave_overlap': return 'You already have time off waiting or approved during those days.';
    case 'leave_request_changed': return 'This request changed since you opened it. Here is its current status.';
    case 'leave_request_not_cancellable': return 'Only a request still waiting for review can be cancelled. Here is its current status.';
    case 'undo_cancel_unavailable': return 'This cancellation can no longer be undone. Request the time off again.';
    case 'other_description_required': return 'Describe the leave in a few words.';
    case 'leave_too_long': return 'Request at most 31 days at a time.';
    case 'employee_terminated': return 'Time off can only be requested for days you are still employed.';
    case 'offline': return "You're offline. Connect to Wi-Fi or data, then try again.";
    case 'network': return "We couldn't reach the server. Check your Wi-Fi or signal.";
    case 'rate_limited': return 'Too many tries. Wait a minute, then try again.';
    case 'invalid': return 'Check the dates and times, then try again. Days must be within the last 30 days and the next year.';
    default: return 'That did not save. Try again in a minute.';
  }
}

interface FormState {
  leaveType: string;
  otherDescription: string;
  note: string;
  startDate: string;
  endDate: string;
  partialDay: boolean;
  startTime: string;
  endTime: string;
}

const EMPTY_FORM: FormState = {
  leaveType: '',
  otherDescription: '',
  note: '',
  startDate: '',
  endDate: '',
  partialDay: false,
  startTime: '09:00',
  endTime: '13:00',
};

function formProblem(form: FormState): string | null {
  if (!form.leaveType) return 'Choose a type of leave.';
  if (form.leaveType === 'other' && form.otherDescription.trim() === '') return 'Describe the leave in a few words.';
  if (!form.startDate) return 'Choose the first day.';
  if (form.partialDay) {
    const start = minutesFromTime(form.startTime);
    const end = minutesFromTime(form.endTime);
    if (start === null || end === null || end <= start) return 'The end time must be after the start time.';
  } else if (form.endDate && form.endDate < form.startDate) {
    return 'The last day must be on or after the first day.';
  }
  return null;
}

/**
 * Time off (#878): ask for leave, see every request's status, the reviewer's
 * reason and history, cancel a request still waiting, and undo that within
 * the window. Requests record availability only; there is no balance here.
 */
export function LeaveScreen(): ReactElement {
  const { api, state: session, reportError, readOnly } = useReadySession();
  const enabled = session.info.features.phoneClock === true && session.info.features.leaveRequests === true;
  const linkId = session.link.id;
  const { state, reload, update } = useEmployeeData<WorkerLeaveState>(
    enabled ? 'leave-requests' : null,
    (client, id, signal) => client.leaveRequests(id, signal),
    { refreshOnEntry: true },
  );
  const [form, setForm] = useState<FormState>(EMPTY_FORM);
  const [submitting, setSubmitting] = useState(false);
  const [formNotice, setFormNotice] = useState<{ tone: 'bad' | 'good'; text: string } | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [listNotice, setListNotice] = useState<{ tone: 'bad' | 'good'; text: string } | null>(null);
  // The answer to Send request shows below the button, where a phone's tab bar can cover it: bring it
  // into view above the bar (round 1, M2). Only as far as needed, and not at all when it is in view.
  const formNoticeRef = useRef<HTMLDivElement>(null);
  // A contractor has no manager: the company decides (round 1, I2).
  const contractor = useIsContractor();
  useEffect(() => {
    if (formNotice) formNoticeRef.current?.scrollIntoView?.({ block: 'nearest' });
  }, [formNotice]);

  if (!enabled) {
    return (
      <Page title="Time off">
        <Placeholder icon={CalendarOff} title="Time off not enabled">
          <p>Time off requests are not turned on for this employer.</p>
          <p className="mt-3"><Link to="/" className="emp-link" onClick={focusHeadingOnNextScreen}>Back to Home</Link></p>
        </Placeholder>
      </Page>
    );
  }

  const data = state.status === 'ready' ? state.data : null;
  const types = data?.leaveTypes ?? [];
  const problem = formProblem(form);
  const set = <K extends keyof FormState>(key: K, value: FormState[K]) => setForm((prev) => ({ ...prev, [key]: value }));

  const replaceRequest = (next: WorkerLeaveRequest) => {
    if (!data) return;
    const exists = data.requests.some((item) => item.id === next.id);
    update({ ...data, requests: exists ? data.requests.map((item) => (item.id === next.id ? next : item)) : [next, ...data.requests] });
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (problem || submitting) {
      setFormNotice(problem ? { tone: 'bad', text: problem } : null);
      return;
    }
    setSubmitting(true);
    setFormNotice(null);
    try {
      const created = await api.requestLeave(linkId, {
        leaveType: form.leaveType,
        otherDescription: form.otherDescription,
        note: form.note,
        startDate: form.startDate,
        endDate: form.partialDay || !form.endDate ? form.startDate : form.endDate,
        partialDay: form.partialDay,
        startTimeMinutes: minutesFromTime(form.startTime) ?? 0,
        endTimeMinutes: minutesFromTime(form.endTime) ?? 0,
      });
      replaceRequest(created);
      setForm(EMPTY_FORM);
      setFormNotice({ tone: 'good', text: `Sent: ${created.leaveTypeLabel}, ${windowLabel(created)}. ${contractor ? 'The company' : 'Your manager'} will answer, and it's in My requests below.` });
    } catch (error) {
      if (isSessionError(error)) {
        reportError(error);
        return;
      }
      setFormNotice({ tone: 'bad', text: problemMessage(error) });
    } finally {
      setSubmitting(false);
    }
  };

  const act = async (request: WorkerLeaveRequest, action: 'cancel' | 'undo') => {
    if (busyId !== null) return;
    setBusyId(request.id);
    setListNotice(null);
    try {
      const next = action === 'cancel'
        ? await api.cancelLeave(linkId, request.id, request.version)
        : await api.undoCancelLeave(linkId, request.id, request.version);
      replaceRequest(next);
      setListNotice({
        tone: 'good',
        text: action === 'cancel' ? 'Request cancelled. You can undo this for a few minutes.' : 'Cancellation undone. Your request is waiting for review again.',
      });
    } catch (error) {
      if (isSessionError(error)) {
        reportError(error);
        return;
      }
      setListNotice({ tone: 'bad', text: problemMessage(error) });
      reload();
    } finally {
      setBusyId(null);
    }
  };

  return (
    <Page title="Time off">
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
        <Link to="/schedule" className="emp-btn emp-btn-quiet" onClick={focusHeadingOnNextScreen}>
          <ArrowLeft aria-hidden="true" className="size-4" />
          <span>Schedule</span>
        </Link>
        <EmpButton variant="quiet" onClick={reload}>
          <RefreshCw aria-hidden="true" className="size-4" />
          <span>Refresh</span>
        </EmpButton>
      </div>

      {state.status === 'error' && !data ? (
        <LoadProblem kind={state.kind} onRetry={reload} what="your time off" />
      ) : !data ? (
        <Card title="Loading time off"><SkeletonRows rows={3} label="Loading your time off" /></Card>
      ) : (
        <div className="space-y-4">
          {!readOnly && (
            <Card title="Request time off">
              <form className="space-y-3" onSubmit={(event) => { void submit(event); }} noValidate>
                <label className="block text-sm">
                  <span className="emp-label">Type of leave</span>
                  <select className="emp-input w-full" value={form.leaveType} disabled={submitting} onChange={(event) => set('leaveType', event.target.value)}>
                    <option value="">Choose a type</option>
                    {types.map((type) => <option key={type.key} value={type.key}>{type.label}</option>)}
                  </select>
                </label>
                {form.leaveType === 'other' && (
                  <label className="block text-sm">
                    <span className="emp-label">Describe the leave</span>
                    <input
                      className="emp-input w-full"
                      maxLength={120}
                      value={form.otherDescription}
                      disabled={submitting}
                      placeholder="For example, jury duty"
                      onChange={(event) => set('otherDescription', event.target.value)}
                    />
                  </label>
                )}
                <label className="flex min-h-11 items-center gap-2 text-sm">
                  <input type="checkbox" className="size-5" checked={form.partialDay} disabled={submitting} onChange={(event) => set('partialDay', event.target.checked)} />
                  Part of one day
                </label>
                <div className="grid gap-3 sm:grid-cols-2">
                  <label className="block text-sm">
                    <span className="emp-label">{form.partialDay ? 'Day' : 'First day'}</span>
                    <input type="date" className="emp-input w-full" value={form.startDate} disabled={submitting} onChange={(event) => set('startDate', event.target.value)} />
                  </label>
                  {form.partialDay ? (
                    <div className="grid grid-cols-2 gap-3">
                      <label className="block text-sm">
                        <span className="emp-label">From</span>
                        <input type="time" className="emp-input w-full" value={form.startTime} disabled={submitting} onChange={(event) => set('startTime', event.target.value)} />
                      </label>
                      <label className="block text-sm">
                        <span className="emp-label">Until</span>
                        <input type="time" className="emp-input w-full" value={form.endTime} disabled={submitting} onChange={(event) => set('endTime', event.target.value)} />
                      </label>
                    </div>
                  ) : (
                    <label className="block text-sm">
                      <span className="emp-label">Last day (optional)</span>
                      <input type="date" className="emp-input w-full" value={form.endDate} min={form.startDate || undefined} disabled={submitting} onChange={(event) => set('endDate', event.target.value)} />
                    </label>
                  )}
                </div>
                <label className="block text-sm">
                  <span className="emp-label">{contractor ? 'Note for the company (optional)' : 'Note for your manager (optional)'}</span>
                  <textarea
                    rows={2}
                    maxLength={500}
                    className="emp-input w-full"
                    value={form.note}
                    disabled={submitting}
                    onChange={(event) => set('note', event.target.value)}
                  />
                </label>
                <EmpButton type="submit" block disabled={submitting}>{submitting ? 'Sending…' : 'Send request'}</EmpButton>
                {/* Reserved, so the message never moves the button above it (UI-07). */}
                <div ref={formNoticeRef} className="emp-clear-tabbar min-h-12">
                  {formNotice && <FormMessage tone={formNotice.tone}>{formNotice.text}</FormMessage>}
                </div>
              </form>
            </Card>
          )}

          <Card title="My requests">
            <div className="mb-2 min-h-12" aria-live="polite">
              {listNotice && <FormMessage tone={listNotice.tone}>{listNotice.text}</FormMessage>}
            </div>
            {data.requests.length === 0 ? (
              <Placeholder icon={CalendarDays} title="No requests yet">
                <p>{contractor ? "Requests you send show here with the company's decision." : "Requests you send show here with your manager's decision."}</p>
              </Placeholder>
            ) : (
              <ul className="divide-y divide-neutral-200">
                {data.requests.map((request) => {
                  const busy = busyId === request.id;
                  return (
                    <li key={request.id} className="space-y-1.5 py-3 text-sm">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <span className="font-semibold">
                          {request.leaveTypeLabel}
                          {request.otherDescription ? `: ${request.otherDescription}` : ''}
                        </span>
                        <Chip tone={STATUS_TONE[request.status]}>{request.statusLabel}</Chip>
                      </div>
                      <p>{windowLabel(request)}</p>
                      {request.note && <p className="emp-muted">Your note: {request.note}</p>}
                      {request.decisionReason && (
                        <p>
                          <span className="font-medium">{request.status === 'declined' ? 'Reason for decline' : 'Reviewer note'}</span>
                          {request.decidedByName ? ` (${request.decidedByName})` : ''}: {request.decisionReason}
                        </p>
                      )}
                      {!readOnly && (request.canCancel || request.canUndoCancel) && (
                        <div className="flex min-h-11 flex-wrap items-center gap-2">
                          {request.canCancel ? (
                            <EmpButton variant="secondary" disabled={busy} onClick={() => { void act(request, 'cancel'); }}>
                              {busy ? 'Cancelling…' : 'Cancel request'}
                            </EmpButton>
                          ) : (
                            <EmpButton variant="secondary" disabled={busy} onClick={() => { void act(request, 'undo'); }}>
                              {busy ? 'Undoing…' : 'Undo cancel'}
                            </EmpButton>
                          )}
                          {request.canUndoCancel && request.undoCancelUntil && (
                            <span className="emp-muted text-xs">Until {stamp(request.undoCancelUntil)}</span>
                          )}
                        </div>
                      )}
                      <details>
                        <summary className="min-h-11 cursor-pointer py-2 text-xs font-medium">History</summary>
                        <ol className="space-y-1 text-xs">
                          {request.history.map((event) => (
                            <li key={event.version}>
                              <span className="font-medium">{event.label}</span> · {stamp(event.at)}
                              {event.actorLabel ? ` · ${event.actorLabel}` : ''}
                              {event.reason && <span className="emp-muted block">{event.reason}</span>}
                            </li>
                          ))}
                        </ol>
                      </details>
                    </li>
                  );
                })}
              </ul>
            )}
          </Card>
        </div>
      )}
    </Page>
  );
}

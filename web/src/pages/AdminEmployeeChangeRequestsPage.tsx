import { formatCurrency, formatGuamDateTime } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { Alert } from '@/components/ui/alert';
import { leavingReasons } from '@/lib/people-requests';
import { useSearchParams } from 'react-router';
import { InboxReturnLink } from '@/components/client-portal/InboxReturnLink';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useRef, useState } from 'react';
import { useCompany } from '@/contexts/CompanyContext';
import { RequestW9FirstAction } from '@/components/employees/RequestW9FirstAction';
import { canWriteCompany } from '@/lib/company-write-access';
import { ChangeComparison } from '@/components/employees/ChangeComparison';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { Badge } from '@/components/ui/badge';
import { adminEmployeeChangeRequestsApi } from '@/services/api';
import type { EmployeeChangeRequest, EmployeeRaisePlan } from '@/services/api';

type ApprovalWarnings = { forDate: string | null; list: NonNullable<EmployeeChangeRequest['approval_warnings']>; checking: boolean; raisePlan?: EmployeeRaisePlan };
type JobPicks = { choices: Record<number, boolean>; dropped: Map<number, string> };

function warningsFrom(request: Pick<EmployeeChangeRequest, 'approval_warnings_for' | 'approval_warnings' | 'raise_plan'>): ApprovalWarnings {
  return { forDate: request.approval_warnings_for ?? null, list: request.approval_warnings ?? [], checking: false, raisePlan: request.raise_plan };
}

function unavailableJobs(previous: EmployeeRaisePlan | undefined, next: EmployeeRaisePlan | undefined, picks: JobPicks) {
  const selectable = new Set(next?.jobs.filter((job) => job.selectable).map((job) => job.id));
  const dropped = new Map(picks.dropped);
  for (const id of selectable) dropped.delete(id);
  for (const job of previous?.jobs ?? []) {
    if (job.selectable && (picks.choices[job.id] ?? job.moves) && !selectable.has(job.id)) dropped.set(job.id, job.label);
  }
  return dropped;
}

export function AdminEmployeeChangeRequestsPage() {
  const [searchParams] = useSearchParams();
  const deepRequestId = Number(searchParams.get('request_id')) || null;
  const pendingDeepSelection = useRef(deepRequestId);
  const { activeCompany, activeCompanyId } = useCompany();
  const [scopeCompanyId] = useState(activeCompanyId);
  const canWrite = scopeCompanyId === activeCompanyId && canWriteCompany(activeCompany, 'manage_client_configuration');
  const [requests, setRequests] = useState<EmployeeChangeRequest[]>([]);
  const [selected, setSelected] = useState<EmployeeChangeRequest | null>(null);
  const canReview = canWrite && selected?.can_review !== false;
  const [status, setStatus] = useState(() => deepRequestId ? '' : 'pending');
  const [reviewNotes, setReviewNotes] = useState('');
  const [effectiveOn, setEffectiveOn] = useState('');
  // A raise, leaving or return: what to check before approving, for one date.
  // Approve waits until these are for the date in Raise starts.
  const [warnings, setWarnings] = useState<ApprovalWarnings>({ forDate: null, list: [], checking: false });
  const [jobPicks, setJobPicks] = useState<JobPicks>({ choices: {}, dropped: new Map() });
  // The date whose check failed, so staff can try it again.
  const [failedCheck, setFailedCheck] = useState<string | null>(null);
  const [checkAttempt, setCheckAttempt] = useState(0);
  const [loading, setLoading] = useState(true);
  const [savingAction, setSavingAction] = useState<'approve' | 'reject' | null>(null);
  const saving = savingAction !== null;
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();
  const detailRef = useRef<HTMLDivElement>(null);
  const currentStatusRef = useRef(status);
  const listRequestIdRef = useRef(0);
  const detailRequestIdRef = useRef(0);
  const jobPicksRequestId = useRef<number | null>(null);

  useEffect(() => {
    pendingDeepSelection.current = deepRequestId;
    if (deepRequestId) { currentStatusRef.current = ''; setStatus(''); }
  }, [deepRequestId]);

  const invalidateRequests = useCallback(() => {
    ++listRequestIdRef.current;
    ++detailRequestIdRef.current;
  }, []);

  const selectRequest = useCallback(async (id: number) => {
    const requestId = ++detailRequestIdRef.current;
    setSelected(null);
    const sameRequest = jobPicksRequestId.current === id;
    jobPicksRequestId.current = id;
    if (!sameRequest) setJobPicks({ choices: {}, dropped: new Map() });
    setReviewNotes('');
    setError(null);
    try {
      const response = await adminEmployeeChangeRequestsApi.get(id);
      if (detailRequestIdRef.current !== requestId) return;
      setJobPicks((previous) => ({ ...previous, dropped: unavailableJobs(undefined, response.data.raise_plan, previous) }));
      setSelected(response.data);
      setWarnings(warningsFrom(response.data));
      setEffectiveOn(response.data.proposed_compensation_effective_on || '');
      setReviewNotes(response.data.review_notes || '');
    } catch (err) {
      if (detailRequestIdRef.current === requestId) {
        setError(err instanceof Error ? err.message : 'Failed to load request details');
      }
    }
  }, [setError]);

  const load = useCallback(async () => {
    const requestId = ++listRequestIdRef.current;
    const requestedStatus = currentStatusRef.current;
    const isCurrentRequest = () => listRequestIdRef.current === requestId && currentStatusRef.current === requestedStatus;
    ++detailRequestIdRef.current;
    try {
      setLoading(true);
      setError(null);
      setSelected(null);
      setReviewNotes('');
      const response = await adminEmployeeChangeRequestsApi.list({ status: requestedStatus || undefined });
      if (!isCurrentRequest()) return;
      setRequests(response.data);
      const selectedId = pendingDeepSelection.current || response.data[0]?.id;
      pendingDeepSelection.current = null;
      if (selectedId) {
        await selectRequest(selectedId);
      }
    } catch (err) {
      if (isCurrentRequest()) {
        setError(err instanceof Error ? err.message : 'Failed to load client change requests');
      }
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  }, [selectRequest, setError]);

  useEffect(() => {
    void load();
    return invalidateRequests;
  }, [status, load, invalidateRequests, deepRequestId]);

  const isRaise = selected?.people_request_kind === 'raise';
  const warningsDate = isRaise ? effectiveOn : selected?.requested_effective_on ?? null;
  const warningsCurrent = !selected?.people_request_kind || (!warnings.checking && warnings.forDate === warningsDate);
  const raisePlan = warningsCurrent && selected?.status === 'pending' && isRaise ? warnings.raisePlan : undefined;
  const jobIds = raisePlan?.jobs
    .filter((job) => job.selectable && (jobPicks.choices[job.id] ?? job.moves)).map((job) => job.id) ?? [];
  const raiseBlocked = Boolean(raisePlan?.main.refusal || raisePlan?.jobs.some((job) => job.refusal && jobIds.includes(job.id)));

  // A new Raise starts date has its own warnings (a payroll it starts partway
  // through, a locked one it falls in): fetch them before Approve is allowed.
  useEffect(() => {
    if (!selected || !isRaise || selected.status !== 'pending' || !/^\d{4}-\d{2}-\d{2}$/.test(effectiveOn)) return;
    if (warnings.forDate === effectiveOn && !warnings.checking) return;
    let current = true;
    setFailedCheck(null);
    setWarnings((previous) => ({ ...previous, checking: true }));
    const timer = window.setTimeout(() => {
      adminEmployeeChangeRequestsApi.get(selected.id, effectiveOn).then((response) => {
        if (!current) return;
        setJobPicks((previous) => ({
          ...previous, dropped: unavailableJobs(warnings.raisePlan, response.data.raise_plan, previous),
        }));
        setWarnings(warningsFrom(response.data));
      }).catch(() => {
        if (!current) return;
        setWarnings((previous) => ({ ...previous, checking: false }));
        setFailedCheck(effectiveOn);
      });
    }, 300);
    // An answer for another request or date must not land on this one.
    return () => { current = false; window.clearTimeout(timer); };
    // warnings.forDate/checking are read to skip a fetch already done, not to trigger one.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selected, isRaise, effectiveOn, checkAttempt]);

  const updateRequest = async (action: 'approve' | 'reject') => {
    if (!selected || !canReview) return;
    const detailId = detailRequestIdRef.current;
    try {
      setSavingAction(action);
      setError(null);
      let message: string | undefined;
      if (action === 'approve') {
        const response = raisePlan
          ? await adminEmployeeChangeRequestsApi.approve(selected.id, reviewNotes, effectiveOn, warnings.list.map((warning) => warning.key),
            { revision: raisePlan.revision, jobIds })
          : selected.people_request_kind
            ? await adminEmployeeChangeRequestsApi.approve(selected.id, reviewNotes, effectiveOn || undefined, warnings.list.map((warning) => warning.key))
            : await adminEmployeeChangeRequestsApi.approve(selected.id, reviewNotes, effectiveOn || undefined);
        message = response?.data?.message;
      } else {
        await adminEmployeeChangeRequestsApi.reject(selected.id, reviewNotes);
      }
      notify({ tone: 'success', message: message ?? (action === 'approve' ? 'Change request approved and applied.' : 'Change request rejected. The requester can see your note.') });
      await load();
    } catch (err) {
      // Something changed since the page loaded: show what to check now.
      const raw = err && typeof err === 'object' && 'data' in err ? (err as { data?: unknown }).data : null;
      const data = raw && typeof raw === 'object' ? raw as Record<string, unknown> : null;
      if (detailRequestIdRef.current === detailId && Array.isArray(data?.approval_warnings)) {
        if (data.code === 'raise_plan_changed') {
          const refreshed = warningsFrom(data as Partial<EmployeeChangeRequest>);
          setJobPicks((previous) => ({
            ...previous, dropped: unavailableJobs(raisePlan, refreshed.raisePlan, previous),
          }));
          setWarnings(refreshed);
        } else if (data.code === 'warnings_changed') {
          setWarnings((previous) => ({ ...previous, ...warningsFrom(data as Partial<EmployeeChangeRequest>), raisePlan: previous.raisePlan }));
        }
      }
      setError(err instanceof Error ? err.message : `Failed to ${action} request`);
    } finally {
      setSavingAction(null);
    }
  };

  return (
    <div>
      <Header title="Change requests" description="Review and approve payroll changes requested by client managers and employees." />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        <InboxReturnLink />
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}

        <div className="max-w-xs">
          <Select aria-label="Change request status" value={status} disabled={saving} onChange={(e) => {
            pendingDeepSelection.current = null;
            currentStatusRef.current = e.target.value;
            invalidateRequests();
            setSelected(null);
            setReviewNotes('');
            setStatus(e.target.value);
          }}>
            <option value="pending">Pending</option>
            <option value="approved">Approved</option>
            <option value="rejected">Rejected</option>
            <option value="cancelled">Cancelled</option>
            <option value="superseded">Superseded</option>
            <option value="">All Statuses</option>
          </Select>
        </div>

        <div className="grid gap-6 xl:grid-cols-[minmax(0,1.2fr)_minmax(0,1fr)]">
          <Card>
            <CardContent className="p-0">
              {loading ? (
                <div className="py-12 text-center text-sm text-gray-500">Loading requests...</div>
              ) : requests.length === 0 ? (
                <div className="py-12 text-center text-sm text-gray-500">No requests found.</div>
              ) : (
                <>
                <div className="space-y-3 p-4 sm:hidden">
                  {requests.map((request) => (
                    <button
                      key={request.id}
                      type="button"
                      aria-pressed={selected?.id === request.id}
                      disabled={saving}
                      onClick={() => {
                        void selectRequest(request.id).then(() => {
                          detailRef.current?.focus({ preventScroll: true });
                          detailRef.current?.scrollIntoView?.({ block: 'start' });
                        });
                      }}
                      className={`w-full rounded-xl border p-4 text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${selected?.id === request.id ? 'border-primary-300 bg-primary-50' : 'border-neutral-200 bg-white'}`}
                    >
                      <span className="flex items-start justify-between gap-2">
                        <span className="min-w-0 break-words font-semibold text-neutral-950">{request.employee_name}</span>
                        <StatusBadge status={request.status} />
                      </span>
                      <span className="mt-3 block text-sm text-neutral-600">{requestLabel(request)} · {request.requested_by_name || 'Unknown requester'}</span>
                      <span className="mt-1 block text-xs text-neutral-500">Submitted {formatGuamDateTime(request.created_at)}</span>
                      <span className="mt-3 block text-sm font-semibold text-primary-700">Review request</span>
                    </button>
                  ))}
                </div>
                <div className="hidden sm:block">
                <Table stickyHeader>
                  <TableHeader>
                    <TableRow>
                      <TableHead>Employee</TableHead>
                      <TableHead>Status</TableHead>
                      <TableHead>Type</TableHead>
                      <TableHead>Requested By</TableHead>
                      <TableHead>Submitted</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody striped>
                    {requests.map((request) => (
                      <TableRow key={request.id} className="cursor-pointer hover:bg-primary-50/60" tabIndex={0} aria-disabled={saving || undefined} onClick={() => { if (!saving) void selectRequest(request.id); }} onKeyDown={(event) => { if (saving) return; if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); void selectRequest(request.id); } }}>
                        <TableCell className="font-medium text-gray-900">{request.employee_name}</TableCell>
                        <TableCell><StatusBadge status={request.status} /></TableCell>
                        <TableCell>{requestLabel(request)}</TableCell>
                        <TableCell>{request.requested_by_name || '—'}</TableCell>
                        <TableCell className="whitespace-normal">{formatGuamDateTime(request.created_at)}</TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
                </div>
                </>
              )}
            </CardContent>
          </Card>

          <Card ref={detailRef} tabIndex={-1} className="scroll-mt-4 outline-none">
            <CardHeader>
              <CardTitle>{selected ? `Request #${selected.id}` : 'Request Details'}</CardTitle>
            </CardHeader>
            <CardContent className="space-y-4">
              {selected ? (
                <>
                  <div className="flex items-center gap-3">
                    <StatusBadge status={selected.status} />
                    <span className="text-sm text-gray-500">Submitted by {selected.requested_by_name || 'Unknown'}</span>
                  </div>
                  {selected.people_request_kind && <PeopleRequestSummary request={selected} />}
                  {selected.status === 'pending' && selected.finish_on && <Alert tone="info">
                    You can finish this on {formatDate(selected.finish_on)}. It stays in your Inbox until then.
                  </Alert>}
                  {selected.status === 'pending' && selected.proposed_compensation_effective_on && (
                    <label className="block text-sm font-medium text-neutral-800">
                      {selected.people_request_kind === 'raise' ? 'Raise starts' : 'Pay change effective date'}
                      {selected.people_request_kind === 'raise' && selected.requested_effective_on && <span className="block font-normal text-neutral-600">
                        The client asked for {formatDate(selected.requested_effective_on)}.
                      </span>}
                      <input type="date" required value={effectiveOn} disabled={saving} onChange={(event) => setEffectiveOn(event.target.value)}
                        className="mt-1 block rounded-md border border-neutral-300 bg-white px-3 py-2" />
                    </label>
                  )}
                  {selected.status === 'pending' && warnings.list.length > 0 && <div className="space-y-2">
                    <p className="text-sm font-semibold text-neutral-900">Before you approve</p>
                    {warnings.list.map((warning) => <Alert key={warning.key}>{warning.message}</Alert>)}
                  </div>}
                  {selected.status === 'pending' && isRaise && !warningsCurrent && warningsDate && (failedCheck === warningsDate && !warnings.checking
                    ? <Alert tone="error" className="space-y-2">
                      <p>We couldn't check what starting on {formatDate(warningsDate)} changes, so you can't approve yet.</p>
                      <Button variant="outline" size="sm" onClick={() => setCheckAttempt((attempt) => attempt + 1)}>Try again</Button>
                    </Alert>
                    : <p role="status" className="text-sm text-neutral-600">
                      Checking what starting on {formatDate(warningsDate)} changes…
                    </p>)}
                  {selected.status === 'pending' && !raisePlan && <div className="rounded-xl border border-gray-200 bg-gray-50 px-4 py-3 text-sm text-gray-700">
                    {selected.request_kind === 'termination'
                      ? `Approving marks ${selected.employee_name} as left, with this last day, the same way Terminate does.`
                      : selected.request_kind === 'rehire'
                        ? `Approving brings ${selected.employee_name} back from this date, the same way Reactivate does.`
                        : selected.request_kind === 'create'
                      ? 'Approving this request activates the new worker after applying the reviewed payroll details.'
                      : selected.profile_address
                        ? 'Approving this request updates the employee’s address and adds it to Changes to confirm.'
                        : 'Approving this request applies the reviewed payroll-sensitive changes.'}
                  </div>}
                  {warningsCurrent && isRaise && selected.status === 'pending' && jobPicks.dropped.size > 0 && <Alert>
                    You can no longer include {[...jobPicks.dropped.values()].join(', ')} for this start date.
                  </Alert>}
                  {raisePlan?.main.refusal && <Alert tone="error">{raisePlan.main.refusal}</Alert>}
                  {raisePlan && <RaiseJobs plan={raisePlan} selectedIds={jobIds} disabled={saving || !canReview}
                    onSelect={(id, checked) => setJobPicks((previous) => ({ ...previous, choices: { ...previous.choices, [id]: checked } }))} />}
                  {selected.applied_raise_jobs?.length ? <div className="space-y-2">
                    <p className="text-sm font-semibold text-neutral-900">Job rates changed</p>
                    <ul className="space-y-1 text-sm text-neutral-800">
                      {selected.applied_raise_jobs.map((job) => <li key={job.id}>
                        {job.label} {formatCurrency(job.from_cents / 100)} → {formatCurrency(job.to_cents / 100)} from {formatDate(job.starts_on)}
                      </li>)}
                    </ul>
                  </div>
                    : !raisePlan && selected.request_kind !== 'termination' && selected.request_kind !== 'rehire' && <ChangeComparison
                    before={selected.original_values}
                    after={selected.proposed_changes}
                    requested={selected.status !== 'approved'}
                  />}
                  <div>
                    <label htmlFor="staff-review-note" className="mb-1 block text-sm font-medium text-gray-900">
                      {selected.note_visible_to_employee ? "Note to the employee (they'll see this)" : 'Review note'}
                      {selected.status === 'pending' && <span aria-hidden="true" className="font-normal text-gray-600"> (optional)</span>}
                    </label>
                    <Textarea id="staff-review-note" value={reviewNotes} onChange={(e) => setReviewNotes(e.target.value)} rows={4} readOnly={selected.status !== 'pending'} />
                  </div>
                  {selected.status === 'pending' ? (
                    <div className="flex flex-wrap gap-3">
                      <Button disabled={saving || !canReview || Boolean(selected.finish_on) || Boolean(selected.proposed_compensation_effective_on && !effectiveOn) || !warningsCurrent || raiseBlocked} onClick={() => void updateRequest('approve')}>
                        {savingAction === 'approve' ? 'Approving…' : 'Approve'}
                      </Button>
                      <Button variant="outline" disabled={saving || !canReview} onClick={() => void updateRequest('reject')}>
                        {savingAction === 'reject' ? 'Rejecting…' : 'Reject'}
                      </Button>
                      {canWrite && selected.request_kind === 'create' && activeCompanyId && (
                        <RequestW9FirstAction key={selected.id} companyId={activeCompanyId} employeeId={selected.employee_id}
                          audience="staff" onDone={() => { setSelected(null); void load(); }} />
                      )}
                    </div>
                  ) : null}
                </>
              ) : (
                <div className="text-sm text-gray-500">Select a request to view details.</div>
              )}
            </CardContent>
          </Card>
        </div>
      </div>
    </div>
  );
}

function RaiseJobs({ plan, selectedIds, disabled, onSelect }: {
  plan: EmployeeRaisePlan;
  selectedIds: number[];
  disabled: boolean;
  onSelect: (id: number, checked: boolean) => void;
}) {
  const newPay = formatCurrency(plan.main.to_cents / 100);
  return (
    <fieldset className="min-w-0 rounded-xl border border-gray-200 px-4 pb-2 text-sm text-gray-900">
      <legend className="px-1 font-semibold">Job rates</legend>
      <div className="py-3">
        <p className="font-medium">{plan.main.label} {formatCurrency(plan.main.from_cents / 100)} → {newPay}</p>
        {plan.main.current_cents != null && plan.main.current_cents !== plan.main.from_cents && (
          <p className="text-gray-600">{formatCurrency(plan.main.current_cents / 100)} today</p>
        )}
      </div>
      {plan.jobs.map((job) => {
        const moves = selectedIds.includes(job.id);
        const oldPay = formatCurrency(job.from_cents / 100);
        const refusal = moves && job.refusal;
        const hint = [job.note, refusal].filter(Boolean).join(' ');
        const hintId = `raise-job-${job.id}-hint`;
        return (
          <div key={job.id} className="border-t border-gray-200">
            <label className="flex min-h-11 cursor-pointer items-center gap-3 py-2.5 has-[:disabled]:cursor-default">
              <input type="checkbox" className="size-4 shrink-0 accent-blue-600" checked={moves}
                aria-describedby={hint ? hintId : undefined}
                disabled={disabled || !job.selectable} onChange={(event) => onSelect(job.id, event.target.checked)} />
              <span className="min-w-0 break-words">{moves ? `${job.label} ${oldPay} → ${newPay}` : `Stays the same: ${job.label} ${oldPay}`}
                {job.current_cents != null && job.current_cents !== job.from_cents && (
                  <span className="block text-gray-600">{formatCurrency(job.current_cents / 100)} today</span>
                )}
              </span>
            </label>
            {hint && <p id={hintId} className={`pb-2.5 pl-7 ${refusal ? 'text-red-700' : 'text-gray-600'}`} role={refusal ? 'status' : undefined}>{hint}</p>}
          </div>
        );
      })}
    </fieldset>
  );
}

function StatusBadge({ status }: { status: EmployeeChangeRequest['status'] }) {
  const variant = status === 'approved' ? 'success' : status === 'rejected' ? 'danger' : status === 'pending' ? 'warning' : 'default';
  return <Badge variant={variant}>{status.charAt(0).toUpperCase() + status.slice(1)}</Badge>;
}

function PeopleRequestSummary({ request }: { request: EmployeeChangeRequest }) {
  const date = request.requested_effective_on ? formatDate(request.requested_effective_on) : '';
  // An approved raise started on the date staff chose, which may not be the one asked for.
  const applied = request.status === 'approved' && request.applied_effective_on ? request.applied_effective_on : null;
  const raise = applied
    ? `Raise started ${formatDate(applied)}${applied !== request.requested_effective_on && date ? ` (asked for ${date})` : ''}`
    : `Raise starting ${date}`;
  const reasonValue = request.proposed_changes?.reason_category;
  const reason = leavingReasons.find((option) => option.value === reasonValue)?.label;
  const what = request.people_request_kind === 'termination'
    ? `Last day on payroll: ${date}${reason ? ` · Why: ${reason}` : ''}`
    : request.people_request_kind === 'rehire' ? `Back at work on ${date}` : raise;
  return (
    <div className="space-y-1 text-sm text-neutral-800">
      <p className="font-semibold text-neutral-950">{what}</p>
      <p>Asked by {request.requested_by_name || 'the client'} on {formatGuamDateTime(request.created_at)}
        {request.reviewed_at ? ` · ${request.status === 'approved' ? 'Approved' : 'Decided'} by ${request.reviewed_by_name || 'staff'} on ${formatGuamDateTime(request.reviewed_at)}` : ''}</p>
      {request.request_notes && <p className="whitespace-pre-line break-words text-neutral-700">Their note: {request.request_notes}</p>}
    </div>
  );
}

function requestLabel(request: EmployeeChangeRequest) {
  if (request.people_request_kind === 'raise') return 'Raise';
  if (request.people_request_kind === 'termination') return 'Someone left';
  if (request.people_request_kind === 'rehire') return 'Bring back';
  if (request.profile_address) return 'Address change';
  return request.request_kind === 'create' ? 'New worker' : 'Update';
}

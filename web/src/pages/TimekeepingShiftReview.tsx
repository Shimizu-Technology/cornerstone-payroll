import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import {
  formatSecondsAsHours,
  generateReviewActionKey,
  timekeepingReviewsApi,
  type OvertimeAuthorizationStatus,
  type ShiftDecisionStatus,
  type TimekeepingReviewWorkspace,
  type TimekeepingShiftReviewItem,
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

export default function TimekeepingShiftReview() {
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

  // Exception attestation form state
  const [attestType, setAttestType] = useState<'meal_waiver' | 'split_shift_emergency'>('meal_waiver');
  const [attestWorkDate, setAttestWorkDate] = useState('');
  const [attestRelatedShiftId, setAttestRelatedShiftId] = useState('');
  const [attestReason, setAttestReason] = useState('');
  const [attestEvidence, setAttestEvidence] = useState('');

  const selectedShiftIdRef = useRef<string | null>(null);
  selectedShiftIdRef.current = selectedShift?.id ?? null;

  const hydrateFormsFromShift = useCallback((shift: TimekeepingShiftReviewItem) => {
    setDecisionStatus(
      shift.current_decision?.review_status ?? (shift.status === 'completed' ? 'approved' : 'needs_correction'),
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
    setAttestWorkDate(shift.effective.clock_in_work_date);
    const pendingSplit = shift.exceptions.find(
      (exc) => exc.exception_type === 'split_shift_emergency' && exc.authority_kind === 'worker_report',
    );
    setAttestRelatedShiftId(pendingSplit?.related_shift_id ?? '');
    setAttestType(
      shift.policy_summary.split_shift_emergency_pending_approval ? 'split_shift_emergency' : 'meal_waiver',
    );
    setAttestReason('');
    setAttestEvidence('');
  }, []);

  const loadWorkspace = useCallback(async (opts?: { preserveSelection?: boolean }) => {
    setLoading(true);
    setError('');
    setSwitchedOff(false);
    setUnauthorizedMessage('');
    try {
      const data = await timekeepingReviewsApi.getWorkspace({
        review_group_id: groupFilter || undefined,
        status: statusFilter !== 'all' ? statusFilter : undefined,
        exceptions_only: exceptionsOnly || undefined,
      });
      setWorkspace(data);
      const currentId = opts?.preserveSelection ? selectedShiftIdRef.current : null;
      const nextShift = (currentId ? data.shifts.find((s) => s.id === currentId) : null) ?? data.shifts[0] ?? null;
      setSelectedShift(nextShift);
      if (nextShift) {
        hydrateFormsFromShift(nextShift);
      }
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else if (err instanceof ApiError && err.status === 403) {
        setUnauthorizedMessage(err.message || 'You are not assigned to a review group for this company.');
      } else {
        setError(err instanceof Error ? err.message : 'Failed to load shift review queue.');
      }
    } finally {
      setLoading(false);
    }
  }, [exceptionsOnly, groupFilter, hydrateFormsFromShift, statusFilter]);

  useEffect(() => {
    void loadWorkspace({ preserveSelection: true });
  }, [loadWorkspace]);

  const selectShift = async (shiftId: string) => {
    setDetailLoading(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    try {
      const res = await timekeepingReviewsApi.getShiftDetail(shiftId);
      setSelectedShift(res.shift);
      hydrateFormsFromShift(res.shift);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load shift detail.');
    } finally {
      setDetailLoading(false);
    }
  };

  const handleDecisionSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift || !decisionReason.trim()) return;
    setSaving(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    try {
      const res = await timekeepingReviewsApi.createDecision(selectedShift.id, {
        action_key: generateReviewActionKey(`decide-${selectedShift.id}`),
        review_status: decisionStatus,
        overtime_authorization_status: otStatus,
        reason: decisionReason.trim(),
        expected_correction_revision: selectedShift.source_revision.correction_revision,
        expected_decision_number: selectedShift.source_revision.decision_number,
        expected_revision_token: selectedShift.source_revision.revision_token,
      });
      setSelectedShift(res.shift);
      hydrateFormsFromShift(res.shift);
      setFeedback(`Recorded review decision #${res.decision.decision_number} (${res.decision.review_status}).`);
      await loadWorkspace({ preserveSelection: true });
    } catch (err) {
      if (err instanceof ApiError && err.status === 409) {
        setConflictMessage(err.message || 'This shift was updated by another reviewer. Refreshed to latest revision.');
        try {
          const fresh = await timekeepingReviewsApi.getShiftDetail(selectedShift.id);
          setSelectedShift(fresh.shift);
        } catch {
          // keep conflict message visible
        }
      } else {
        setError(err instanceof Error ? err.message : 'Failed to save review decision.');
      }
    } finally {
      setSaving(false);
    }
  };

  const handleCorrectionSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift || !corrReason.trim() || !corrClockIn || !corrClockOut) return;
    setSaving(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    try {
      const submittedClockIn = (!corrClockInEdited && selectedShift.effective.clocked_in_at)
        ? selectedShift.effective.clocked_in_at
        : fromGuamLocalInput(corrClockIn);
      const submittedClockOut = (!corrClockOutEdited && selectedShift.effective.clocked_out_at)
        ? selectedShift.effective.clocked_out_at
        : fromGuamLocalInput(corrClockOut);
      const submittedPaidBreakSeconds = !corrPaidBreakEdited
        ? selectedShift.effective.paid_break_seconds
        : Math.max(0, Math.round(Number(corrPaidBreakMins || '0') * 60));
      const submittedUnpaidBreakSeconds = !corrUnpaidBreakEdited
        ? selectedShift.effective.unpaid_break_seconds
        : Math.max(0, Math.round(Number(corrUnpaidBreakMins || '0') * 60));

      const res = await timekeepingReviewsApi.createCorrection(selectedShift.id, {
        action_key: generateReviewActionKey(`correct-${selectedShift.id}`),
        corrected_clocked_in_at: submittedClockIn,
        corrected_clocked_out_at: submittedClockOut,
        corrected_paid_break_seconds: submittedPaidBreakSeconds,
        corrected_unpaid_break_seconds: submittedUnpaidBreakSeconds,
        reason: corrReason.trim(),
        expected_correction_revision: selectedShift.source_revision.correction_revision,
        expected_decision_number: selectedShift.source_revision.decision_number,
        expected_revision_token: selectedShift.source_revision.revision_token,
      });
      setSelectedShift(res.shift);
      hydrateFormsFromShift(res.shift);
      setFeedback(`Recorded shift correction revision #${res.correction.revision_number}. Original capture remains preserved.`);
      await loadWorkspace({ preserveSelection: true });
    } catch (err) {
      if (err instanceof ApiError && err.status === 409) {
        setConflictMessage(err.message || 'Shift revision conflict detected. Refreshed to latest state.');
        try {
          const fresh = await timekeepingReviewsApi.getShiftDetail(selectedShift.id);
          setSelectedShift(fresh.shift);
        } catch {
          // keep conflict message visible
        }
      } else {
        setError(err instanceof Error ? err.message : 'Failed to record shift correction.');
      }
    } finally {
      setSaving(false);
    }
  };

  const handleAttestSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedShift || !attestReason.trim() || !attestEvidence.trim()) return;
    setSaving(true);
    setError('');
    setConflictMessage('');
    setFeedback('');
    try {
      await timekeepingReviewsApi.attestException(selectedShift.id, {
        action_key: generateReviewActionKey(`attest-${selectedShift.id}`),
        exception_type: attestType,
        reason: attestReason.trim(),
        evidence_summary: attestEvidence.trim(),
        work_date: attestType === 'meal_waiver' ? attestWorkDate || undefined : undefined,
        related_shift_id: attestType === 'split_shift_emergency' ? attestRelatedShiftId || undefined : undefined,
      });
      const fresh = await timekeepingReviewsApi.getShiftDetail(selectedShift.id);
      setSelectedShift(fresh.shift);
      hydrateFormsFromShift(fresh.shift);
      setFeedback('Recorded employer exception attestation.');
      await loadWorkspace({ preserveSelection: true });
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to record employer attestation.');
    } finally {
      setSaving(false);
    }
  };

  if (switchedOff) {
    return (
      <div className="space-y-4">
        <h1 className="text-2xl font-semibold">Shift review &amp; corrections</h1>
        <Alert tone="warning">
          Timekeeping phone clock is switched off for this company. Enable the demo switch before rehearsing manager shift review.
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
        <Button variant="outline" size="sm" onClick={() => void loadWorkspace({ preserveSelection: true })} disabled={loading}>
          Refresh queue
        </Button>
      </div>

      {error && <Alert tone="error">{error}</Alert>}
      {conflictMessage && <Alert tone="warning">{conflictMessage}</Alert>}
      {feedback && <Alert tone="success">{feedback}</Alert>}

      {workspace && (
        <>
          <div className="grid grid-cols-2 gap-3 md:grid-cols-4">
            <Card>
              <CardContent className="pt-4">
                <p className="text-xs text-muted-foreground">Visible shifts</p>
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
          </div>

          <Card>
            <CardContent className="flex flex-wrap items-center gap-3 pt-4">
              <label className="flex items-center gap-2 text-sm">
                <span>Review group</span>
                <select
                  aria-label="Filter by review group"
                  className="h-9 rounded-md border bg-background px-2 text-sm"
                  value={groupFilter}
                  onChange={(e) => setGroupFilter(e.target.value)}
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
                  onChange={(e) => setStatusFilter(e.target.value)}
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
                  onChange={(e) => setExceptionsOnly(e.target.checked)}
                />
                <span>Exceptions only</span>
              </label>
            </CardContent>
          </Card>

          <div className="grid gap-6 lg:grid-cols-12">
            <Card className="lg:col-span-5">
              <CardHeader>
                <CardTitle>Assigned review queue</CardTitle>
              </CardHeader>
              <CardContent className="space-y-2">
                {workspace.shifts.length === 0 ? (
                  <p className="text-sm text-muted-foreground">No shifts match the current filters.</p>
                ) : (
                  <ul className="divide-y">
                    {workspace.shifts.map((shift) => {
                      const isSelected = selectedShift?.id === shift.id;
                      return (
                        <li key={shift.id} className="py-2">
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
                              {shift.effective.corrected && <Badge variant="default">Corrected r{shift.source_revision.correction_revision}</Badge>}
                              {shift.has_exceptions && <Badge variant="warning">Exception</Badge>}
                              {shift.compensable_time.overtime_flagged && <Badge variant="warning">OT</Badge>}
                            </div>
                          </button>
                        </li>
                      );
                    })}
                  </ul>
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
                      <Badge variant={REVIEW_STATUS_BADGE[selectedShift.current_review_status] ?? 'default'}>
                        {selectedShift.current_review_status}
                      </Badge>
                    </CardHeader>
                    <CardContent className="space-y-4 text-sm">
                      {selectedShift.self_review_blocked && (
                        <Alert tone="warning">
                          Self-review is prohibited: another authorized reviewer in this review group must decide or correct your own shift.
                        </Alert>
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
                            Workweek total: {formatSecondsAsHours(selectedShift.compensable_time.weekly_worked_seconds)}
                            {selectedShift.compensable_time.overtime_flagged && (
                              <> ({formatSecondsAsHours(selectedShift.compensable_time.weekly_overtime_seconds)} OT)</>
                            )}
                          </p>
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
                          Work profile: {selectedShift.pay_policy.work_profile.pay_basis || 'unconfirmed'} · OT status: {selectedShift.pay_policy.work_profile.overtime_status} ({selectedShift.pay_policy.work_profile.confirmation_status})
                        </p>
                        <p>
                          Punches: {selectedShift.punches.length} · Breaks: {selectedShift.breaks.length} · Recovery events: {selectedShift.recovery_events.length} · Exceptions: {selectedShift.exceptions.length}
                        </p>
                      </div>

                      {selectedShift.exceptions.length > 0 && (
                        <div className="rounded-md border p-3 space-y-2">
                          <p className="font-medium text-xs uppercase text-muted-foreground">Recorded exceptions &amp; attestations</p>
                          <ul className="space-y-1 text-xs">
                            {selectedShift.exceptions.map((exc) => (
                              <li key={exc.id} className="rounded bg-muted/40 p-2">
                                <span className="font-medium">{exc.exception_type}</span> ({exc.authority_kind}) — {exc.reason}
                                <span className="block text-muted-foreground">
                                  Evidence: {exc.evidence_summary} · By: {exc.actor_name || `User #${exc.actor_user_id}`}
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
                    <CardContent>
                      <form className="space-y-3" onSubmit={(e) => void handleDecisionSubmit(e)}>
                        <div className="grid gap-3 sm:grid-cols-2">
                          <label className="space-y-1 text-sm">
                            <span>Review status</span>
                            <select
                              aria-label="Review decision status"
                              className="h-9 w-full rounded-md border bg-background px-2 text-sm"
                              value={decisionStatus}
                              disabled={saving || selectedShift.self_review_blocked}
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
                              disabled={saving || selectedShift.self_review_blocked}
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
                            disabled={saving || selectedShift.self_review_blocked}
                            onChange={(e) => setDecisionReason(e.target.value)}
                          />
                        </label>

                        <Button
                          type="submit"
                          disabled={saving || selectedShift.self_review_blocked || !decisionReason.trim()}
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
                      <CardContent>
                        <form className="space-y-3" onSubmit={(e) => void handleCorrectionSubmit(e)}>
                          <div className="grid gap-3 sm:grid-cols-2">
                            <label className="space-y-1 text-sm">
                              <span>Corrected clock-in (Pacific/Guam)</span>
                              <Input
                                type="datetime-local"
                                step={1}
                                aria-label="Corrected clock-in"
                                value={corrClockIn}
                                disabled={saving || selectedShift.self_review_blocked}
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
                                disabled={saving || selectedShift.self_review_blocked}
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
                                value={corrPaidBreakMins}
                                disabled={saving || selectedShift.self_review_blocked}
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
                                value={corrUnpaidBreakMins}
                                disabled={saving || selectedShift.self_review_blocked}
                                onChange={(e) => {
                                  setCorrUnpaidBreakMins(e.target.value);
                                  setCorrUnpaidBreakEdited(true);
                                }}
                              />
                            </label>
                          </div>

                          <label className="block space-y-1 text-sm">
                            <span>Correction reason</span>
                            <Input
                              aria-label="Correction reason"
                              placeholder="Explain why the worked interval or break totals are being corrected"
                              value={corrReason}
                              disabled={saving || selectedShift.self_review_blocked}
                              onChange={(e) => setCorrReason(e.target.value)}
                            />
                          </label>

                          <Button
                            type="submit"
                            variant="outline"
                            disabled={saving || selectedShift.self_review_blocked || !corrReason.trim() || !corrClockIn || !corrClockOut}
                          >
                            Record correction
                          </Button>
                        </form>
                      </CardContent>
                    </Card>
                  )}

                  {(Boolean(selectedShift.policy_summary.meal_waiver_pending_employer_attestation)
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
                                disabled={saving || selectedShift.self_review_blocked}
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
                                  disabled={saving || selectedShift.self_review_blocked}
                                  onChange={(e) => setAttestWorkDate(e.target.value)}
                                />
                              </label>
                            ) : (
                              <label className="space-y-1 text-sm">
                                <span>Paired shift ID</span>
                                <Input
                                  aria-label="Attestation paired shift ID"
                                  value={attestRelatedShiftId}
                                  disabled={saving || selectedShift.self_review_blocked}
                                  onChange={(e) => setAttestRelatedShiftId(e.target.value)}
                                />
                              </label>
                            )}
                          </div>
                          <Input
                            aria-label="Attestation reason"
                            placeholder="Employer attestation reason"
                            value={attestReason}
                            disabled={saving || selectedShift.self_review_blocked}
                            onChange={(e) => setAttestReason(e.target.value)}
                          />
                          <Input
                            aria-label="Attestation evidence summary"
                            placeholder="Supporting documentation summary"
                            value={attestEvidence}
                            disabled={saving || selectedShift.self_review_blocked}
                            onChange={(e) => setAttestEvidence(e.target.value)}
                          />
                          <Button
                            type="submit"
                            variant="outline"
                            disabled={saving || selectedShift.self_review_blocked || !attestReason.trim() || !attestEvidence.trim()}
                          >
                            Record employer attestation
                          </Button>
                        </form>
                      </CardContent>
                    </Card>
                  )}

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
                                <span className="font-medium">Decision #{dec.decision_number}</span> — {dec.review_status} · OT: {dec.overtime_authorization_status} · Compensable: {formatSecondsAsHours(dec.compensable_worked_seconds)} (rev {dec.target_source_revision})
                                <span className="block text-muted-foreground">
                                  Reason: {dec.reason} · By: {dec.actor_name || `User #${dec.actor_user_id}`} at {dec.decided_at}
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
    </div>
  );
}

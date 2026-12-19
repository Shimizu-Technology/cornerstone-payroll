import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatGuamInstant } from '@/lib/guam-instant';
import { ApiError } from '@/services/api';
import {
  generateReviewActionKey,
  type ShiftChangeRequestItem,
  type TimekeepingReviewsApi,
} from '@/services/timekeeping-reviews';

// Workers' requests to change a pending shift (AP-6). Approving applies the
// requested times as an audited correction (shown as "Shift updated"); rejecting keeps the shift as
// recorded. Client viewers see the list without decision buttons, and the
// server never lists or decides a reviewer's own time.

type ChangeRequestApi = Partial<Pick<TimekeepingReviewsApi, 'listChangeRequests' | 'approveChangeRequest' | 'rejectChangeRequest'>>;

interface ShiftChangeRequestsPanelProps {
  reviewsApi: ChangeRequestApi;
  refreshToken?: number;
  /** Called after an approval changes a shift, so the queue reloads. */
  onDecided: () => void;
}

function timeRange(inAt: string | null | undefined, outAt: string | null | undefined): string {
  if (!inAt || !outAt) return 'Unknown times';
  return `${formatGuamInstant(inAt)} – ${formatGuamInstant(outAt)}`;
}

// Whole minutes rounded down, as the worker's history shows them; leftover
// seconds are spelled out so a recorded 31m 40s never reads the same as a
// requested 32 or 31 minutes.
function breakText(seconds: number | null | undefined): string {
  if (seconds == null) return 'No break change';
  const whole = Math.max(0, Math.floor(seconds / 60));
  const rest = Math.max(0, seconds - whole * 60);
  return rest > 0 ? `${whole} min ${rest} sec unpaid break` : `${whole} min unpaid break`;
}

function errorMessage(err: unknown, fallback: string): string {
  if (err instanceof ApiError && err.data && typeof err.data === 'object') {
    const message = (err.data as Record<string, unknown>).error;
    if (typeof message === 'string' && message.trim()) return message;
  }
  return err instanceof Error && err.message ? err.message : fallback;
}

function ChangeRequestRow({
  request,
  canDecide,
  reviewsApi,
  onDone,
  onConflict,
}: {
  request: ShiftChangeRequestItem;
  canDecide: boolean;
  reviewsApi: ChangeRequestApi;
  onDone: (approved: boolean, request: ShiftChangeRequestItem) => void;
  onConflict: () => void;
}): ReactElement {
  const [mode, setMode] = useState<'approve' | 'reject' | null>(null);
  const [text, setText] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const keyRef = useRef('');
  const textRef = useRef<HTMLInputElement>(null);
  const approveButtonRef = useRef<HTMLButtonElement>(null);
  const rejectButtonRef = useRef<HTMLButtonElement>(null);
  // Cancel hands focus back to the button that opened the form.
  const returnFocusTo = useRef<'approve' | 'reject' | null>(null);

  useEffect(() => {
    if (mode !== null) {
      textRef.current?.focus();
      return;
    }
    if (returnFocusTo.current === null) return;
    (returnFocusTo.current === 'approve' ? approveButtonRef : rejectButtonRef).current?.focus();
    returnFocusTo.current = null;
  }, [mode]);

  const cancel = (): void => {
    returnFocusTo.current = mode;
    setMode(null);
  };

  const open = (next: 'approve' | 'reject'): void => {
    keyRef.current = generateReviewActionKey(`change-${next}-${request.id}`);
    setText('');
    setError('');
    setMode(next);
  };

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!mode || saving) return;
    if (mode === 'reject' && !text.trim()) {
      setError('Say why the change is not approved.');
      return;
    }
    setSaving(true);
    setError('');
    try {
      if (mode === 'approve') {
        // The revision loaded with the list, never a fresh read: if another
        // reviewer decided or corrected the shift since, the server refuses.
        const revision = request.source_revision;
        if (!reviewsApi.approveChangeRequest || !revision) return;
        await reviewsApi.approveChangeRequest(request.id, {
          action_key: keyRef.current,
          note: text.trim() || undefined,
          expected_correction_revision: revision.correction_revision,
          expected_decision_number: revision.decision_number,
          expected_revision_token: revision.revision_token,
        });
      } else {
        if (!reviewsApi.rejectChangeRequest) return;
        await reviewsApi.rejectChangeRequest(request.id, { action_key: keyRef.current, reason: text.trim() });
      }
      setMode(null);
      onDone(mode === 'approve', request);
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) {
        keyRef.current = generateReviewActionKey(`change-${mode}-${request.id}`);
      }
      setError(errorMessage(err, 'Could not save this decision. Nothing changed.'));
      if (err instanceof ApiError && err.status === 409) onConflict();
    } finally {
      setSaving(false);
    }
  };

  const original = request.original;
  return (
    <li className="space-y-2 py-3" data-testid={`change-request-${request.id}`}>
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-medium">{request.worker_name}</span>
        <Badge variant="warning">Change requested</Badge>
        <span className="text-xs text-muted-foreground">Asked {formatGuamInstant(request.requested_at)}</span>
      </div>
      <dl className="grid gap-1 text-sm sm:grid-cols-[8rem_1fr]">
        <dt className="text-muted-foreground">Recorded</dt>
        <dd>{timeRange(original?.clocked_in_at, original?.clocked_out_at)} · {breakText(original?.unpaid_break_seconds)}</dd>
        <dt className="text-muted-foreground">Asked for</dt>
        <dd className="font-medium">
          {timeRange(request.requested_clocked_in_at, request.requested_clocked_out_at)} · {breakText(request.requested_unpaid_break_seconds)}
        </dd>
        <dt className="text-muted-foreground">Reason</dt>
        <dd>{request.reason}</dd>
      </dl>

      {canDecide && mode === null && (
        <div className="flex flex-wrap gap-2">
          <Button ref={approveButtonRef} type="button" size="sm" className="min-h-11 sm:min-h-9" disabled={!request.source_revision} onClick={() => open('approve')}>
            Approve change
          </Button>
          <Button ref={rejectButtonRef} type="button" size="sm" variant="outline" className="min-h-11 sm:min-h-9" onClick={() => open('reject')}>Reject</Button>
        </div>
      )}

      {canDecide && mode !== null && (
        <form onSubmit={submit} className="space-y-2 rounded-md border p-3" aria-label={mode === 'approve' ? 'Approve change' : 'Reject change'}>
          <label className="block text-sm font-medium">
            {mode === 'approve' ? 'Note for the record (optional)' : 'Why is the change not approved?'}
            <Input
              ref={textRef}
              className="mt-1 min-h-11"
              value={text}
              maxLength={1000}
              required={mode === 'reject'}
              onChange={(event) => setText(event.target.value)}
            />
          </label>
          <p className="text-xs text-muted-foreground">
            {mode === 'approve'
              ? 'The shift is updated to the times asked for. It still needs your approval in the list below.'
              : 'The shift stays as recorded and the worker sees your reason.'}
          </p>
          {error && <Alert tone="error">{error}</Alert>}
          <div className="flex flex-wrap gap-2">
            <Button type="submit" size="sm" className="min-h-11 sm:min-h-9" disabled={saving}>
              {saving ? 'Saving…' : mode === 'approve' ? 'Apply change' : 'Reject change'}
            </Button>
            <Button type="button" size="sm" variant="ghost" className="min-h-11 sm:min-h-9" disabled={saving} onClick={cancel}>
              Cancel
            </Button>
          </div>
        </form>
      )}
    </li>
  );
}

export function ShiftChangeRequestsPanel({ reviewsApi, refreshToken, onDecided }: ShiftChangeRequestsPanelProps): ReactElement | null {
  const [requests, setRequests] = useState<ShiftChangeRequestItem[] | null>(null);
  const [canDecide, setCanDecide] = useState(false);
  const [notice, setNotice] = useState('');
  // Bumped on every decision, so focus moves to the outcome even when the
  // notice text repeats. The decided row leaves the list once it reloads.
  const [decisionCount, setDecisionCount] = useState(0);
  const noticeRef = useRef<HTMLDivElement>(null);
  const seqRef = useRef(0);

  const load = useCallback(async (): Promise<void> => {
    if (typeof reviewsApi.listChangeRequests !== 'function') {
      setRequests(null);
      return;
    }
    const seq = ++seqRef.current;
    try {
      const data = await reviewsApi.listChangeRequests('pending');
      if (seq !== seqRef.current) return;
      setRequests(Array.isArray(data?.requests) ? data.requests : []);
      setCanDecide(data?.can_decide === true);
    } catch {
      // This panel never blocks the queue; a refusal or outage hides it.
      if (seq === seqRef.current) setRequests(null);
    }
  }, [reviewsApi]);

  useEffect(() => {
    void load();
    return () => { seqRef.current += 1; };
  }, [load, refreshToken]);

  useEffect(() => {
    if (decisionCount === 0) return;
    // Focus only fell to the page when the decided row's form closed. If the
    // reviewer moved on (another row, the search box) while it saved, leave them there.
    const active = document.activeElement;
    if (active && active !== document.body && active.isConnected) return;
    noticeRef.current?.focus();
  }, [decisionCount]);

  // A decision's outcome notice stays up (and keeps focus) even if the list
  // reload after it fails; only the list itself hides on a refusal or outage.
  if (!notice && (requests === null || requests.length === 0)) return null;

  const done = (approved: boolean, request: ShiftChangeRequestItem): void => {
    const hasNewTimes = Boolean(request.requested_clocked_in_at && request.requested_clocked_out_at);
    setNotice(approved
      ? `Shift updated${request.worker_name ? ` for ${request.worker_name}` : ''}${hasNewTimes
        ? `: ${timeRange(request.requested_clocked_in_at, request.requested_clocked_out_at)}.`
        : '.'}`
      : 'Change not approved. The shift stays as recorded.');
    setDecisionCount((count) => count + 1);
    void load();
    // Only an applied change updates the shift, so only it reloads the list and recounts the cutoff card;
    // a rejected one leaves the shift exactly as it was.
    if (approved) onDecided();
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle>Change requests from workers</CardTitle>
        <p className="text-sm text-muted-foreground">
          Workers asked to change these pending shifts. Nothing changes until you decide.
        </p>
      </CardHeader>
      <CardContent>
        {notice && <Alert ref={noticeRef} tabIndex={-1} tone="success" className="mb-2">{notice}</Alert>}
        {requests === null ? null : requests.length === 0 ? (
          <p className="text-sm text-muted-foreground">No change requests are waiting.</p>
        ) : (
          <ul className="divide-y text-sm" aria-label="Change requests from workers">
            {requests.map((request) => (
              <ChangeRequestRow
                key={request.id}
                request={request}
                canDecide={canDecide}
                reviewsApi={reviewsApi}
                onDone={done}
                onConflict={() => { void load(); onDecided(); }}
              />
            ))}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}

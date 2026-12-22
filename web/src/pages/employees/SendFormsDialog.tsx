import { useEffect, useRef, useState, type ReactElement } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import { newRequestKey } from '@/services/employee-app-rollout-api';
import {
  sendStartFormsBatch,
  type FormsAudience,
  type FormsBatch,
  type FormsBatchPreview,
  type StartFormsBatchBody,
  onboardingFormsApi,
} from '@/services/onboarding-forms-api';
import { w4RouteLabel } from './w4-route';

// Review and send W-4s and W-9s together from the forms tracker. Employees get
// a W-4 invite and contractors a W-9 link, each at the email on file. A company
// runs one batch at a time, so the W-9s start once the W-4s have gone out.

type Phase = 'review' | 'w4' | 'waiting' | 'w9' | 'done';

const WAIT_POLL_MS = 2_000;
// Past this, the W-4s are still going out and the W-9s are left for the sender to start.
const WAIT_LIMIT_MS = 5 * 60_000;

export function SendFormsDialog({ w4Ids, w9Ids, api, companyId, audience, formYear, onClose, onFinished, pollMs = WAIT_POLL_MS }: {
  w4Ids: number[]; w9Ids: number[]; api: ReturnType<typeof onboardingFormsApi>; companyId: number; audience: FormsAudience;
  formYear: number | null; onClose: () => void; onFinished: (notice: { tone: 'success' | 'warning'; text: string }) => void;
  pollMs?: number;
}): ReactElement {
  const [snapshot] = useState(() => ({ w4: [...w4Ids], w9: [...w9Ids] }));
  const [w4Preview, setW4Preview] = useState<FormsBatchPreview | null>(null);
  const [w9Preview, setW9Preview] = useState<FormsBatchPreview | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [confirmed, setConfirmed] = useState(false);
  const [phase, setPhase] = useState<Phase>('review');
  const w4Key = useRef(newRequestKey());
  const w9Key = useRef(newRequestKey());
  const mounted = useRef(true);
  const sendWithStepUp = useOptionalStepUpRequest(
    (token: string, body: StartFormsBatchBody) => sendStartFormsBatch(token, companyId, audience, body),
    { notifyMfaRequired: false },
  );

  useEffect(() => {
    mounted.current = true;
    let current = true;
    Promise.all([api.preview(snapshot.w4), api.previewW9(snapshot.w9)]).then(([w4, w9]) => {
      if (!current) return;
      setW4Preview(w4.data);
      setW9Preview(w9.data);
    }, (caught: unknown) => {
      if (current) setError(caught instanceof Error ? caught.message : 'Could not prepare the review.');
    });
    return () => { current = false; mounted.current = false; };
  }, [api, snapshot]);

  const w4Count = w4Preview?.recipients.length ?? 0;
  const w9Count = w9Preview?.recipients.length ?? 0;
  const total = w4Count + w9Count;
  const busy = phase === 'w4' || phase === 'waiting' || phase === 'w9';
  const ready = Boolean(w4Preview && w9Preview);
  const canSend = ready && total > 0 && (w9Count === 0 || confirmed) && phase === 'review';
  const linkCount = w4Preview?.recipients.filter((row) => row.route !== 'app').length ?? 0;

  async function start(body: StartFormsBatchBody): Promise<{ batch?: FormsBatch; error?: string }> {
    const response = await sendWithStepUp(body);
    const payload: unknown = await response.json().catch(() => null);
    if (!response.ok) return { error: stepUpErrorMessage(payload, 'Could not start the invites.') };
    return { batch: (payload as { data?: FormsBatch } | null)?.data };
  }

  async function waitForBatch(batchId: number): Promise<boolean> {
    const until = Date.now() + WAIT_LIMIT_MS;
    while (Date.now() < until) {
      await new Promise((resolve) => { setTimeout(resolve, pollMs); });
      if (!mounted.current) return false;
      const { data } = await api.batch(batchId);
      if (data.status !== 'running') return true;
    }
    return false;
  }

  function caughtMessage(caught: unknown, fallback: string): string {
    if (isReverificationCancelledError(caught)) return 'Sign-in check cancelled.';
    return caught instanceof ApiError || caught instanceof Error ? caught.message : fallback;
  }

  async function send() {
    if (!w4Preview || !w9Preview || !canSend) return;
    setError(null);
    let w4Sent = false;
    try {
      if (w4Count > 0) {
        setPhase('w4');
        const result = await start({ employee_ids: w4Preview.recipients.map((row) => row.employee_id), request_key: w4Key.current });
        if (result.error || !result.batch) {
          setError(`${result.error ?? 'Could not start the W-4 invites.'} Nothing was sent.`);
          setPhase('review');
          return;
        }
        w4Sent = true;
        if (w9Count > 0) {
          setPhase('waiting');
          const finished = await waitForBatch(result.batch.id);
          if (!mounted.current) return;
          if (!finished) {
            onFinished({ tone: 'warning', text: `Sending ${w4Count} W-4 ${w4Count === 1 ? 'invite' : 'invites'}. `
              + 'They are taking a while, so the W-9 invites have not started. Send the W-9s once the W-4s finish.' });
            return;
          }
        }
      }
      if (w9Count > 0) {
        setPhase('w9');
        const result = await start({
          employee_ids: w9Preview.recipients.map((row) => row.employee_id),
          request_key: w9Key.current,
          form_kind: 'w9',
          email_binding_confirmed: true,
          confirmation_key: w9Preview.confirmation_key,
        });
        if (result.error) {
          setError(w4Sent
            ? `The W-4 invites went out. The W-9 invites did not start: ${result.error} Close this and send the W-9s again.`
            : `${result.error} Nothing was sent.`);
          setPhase(w4Sent ? 'done' : 'review');
          return;
        }
      }
      const parts = [
        w4Count > 0 ? `${w4Count} W-4 ${w4Count === 1 ? 'invite' : 'invites'}` : null,
        w9Count > 0 ? `${w9Count} W-9 ${w9Count === 1 ? 'invite' : 'invites'}` : null,
      ].filter(Boolean);
      onFinished({ tone: 'success', text: `Sending ${parts.join(' and ')}. This page updates as they go out.` });
    } catch (caught) {
      if (!mounted.current) return;
      setError(w4Sent
        ? `The W-4 invites went out. The W-9 invites did not start: ${caughtMessage(caught, 'Something went wrong.')} Close this and send the W-9s again.`
        : `${caughtMessage(caught, 'Could not start the invites.')} Nothing was sent.`);
      setPhase(w4Sent ? 'done' : 'review');
    }
  }

  const progress = phase === 'w4' ? 'Starting the W-4 invites…'
    : phase === 'waiting' ? 'Sending the W-4 invites. The W-9 invites start when they finish…'
      : phase === 'w9' ? 'Starting the W-9 invites…' : null;

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent className="max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Review W-4 and W-9 invites</DialogTitle>
          <DialogDescription>
            Employees get the {formYear ? `${formYear} ` : ''}Form W-4 and contractors get Form W-9, each at the email on file.
            You'll confirm it's you before they go out.
          </DialogDescription>
        </DialogHeader>
        {!ready && !error && <p className="text-sm text-neutral-600" role="status">Checking who can get an invite…</p>}
        {w4Preview && w9Preview && (
          <div className="space-y-5 text-sm">
            <section className="space-y-1">
              <h3 className="font-semibold text-neutral-900">W-4 for employees ({w4Count})</h3>
              {w4Count > 0 && linkCount === w4Count && (
                <p className="text-neutral-600">Each gets an emailed link. They confirm a code sent to that email and sign, no login needed.</p>
              )}
              {w4Count === 0 ? <p className="text-neutral-600">No employee in this selection can get a W-4 invite now.</p> : (
                <ul className="divide-y divide-neutral-100" aria-label="W-4 invite recipients">
                  {w4Preview.recipients.map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                      <span className="min-w-0 break-words font-medium">{row.name}</span>
                      <span className="min-w-0 break-all text-neutral-600">{row.masked_email} · {w4RouteLabel(row.route)}</span>
                    </li>
                  ))}
                </ul>
              )}
            </section>
            <section className="space-y-1">
              <h3 className="font-semibold text-neutral-900">W-9 for contractors ({w9Count})</h3>
              {w9Count === 0 ? <p className="text-neutral-600">No contractor in this selection can get a W-9 invite now.</p> : (
                <>
                  <p className="text-neutral-600">Each gets an emailed one-time link to sign Form W-9.</p>
                  <ul className="divide-y divide-neutral-100" aria-label="W-9 invite recipients">
                    {w9Preview.recipients.map((row) => (
                      <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                        <span className="min-w-0 break-words font-medium">{row.name}</span>
                        <span className="min-w-0 break-all text-neutral-600">{row.masked_email}</span>
                      </li>
                    ))}
                  </ul>
                </>
              )}
            </section>
            {(w4Preview.excluded.length + w9Preview.excluded.length) > 0 && (
              <section className="space-y-1">
                <h3 className="font-semibold text-neutral-900">Left out ({w4Preview.excluded.length + w9Preview.excluded.length})</h3>
                <ul className="divide-y divide-neutral-100" aria-label="Left out of the invites">
                  {[...w4Preview.excluded, ...w9Preview.excluded].map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                      <span className="min-w-0 break-words font-medium">{row.name}</span>
                      <span className="min-w-0 text-neutral-600">{row.reason}</span>
                    </li>
                  ))}
                </ul>
              </section>
            )}
            {w9Count > 0 && (
              <label className="flex items-start gap-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                <input type="checkbox" className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300" checked={confirmed}
                  disabled={busy || phase === 'done'} onChange={(event) => setConfirmed(event.target.checked)} />
                <span className="text-neutral-800">
                  I checked with each contractor listed, outside this app (in person, by phone, or from their signed
                  agreement), that the email shown is theirs.
                </span>
              </label>
            )}
            <p className="text-neutral-600">
              The W-4s go out first, then the W-9s. Approving the forms that come back stays with Cornerstone staff.
            </p>
          </div>
        )}
        {progress && <p className="text-sm font-medium text-neutral-800" role="status">{progress}</p>}
        {error && <Alert tone="error">{error}</Alert>}
        <DialogFooter>
          <Button variant="ghost" disabled={busy} onClick={onClose}>{phase === 'done' ? 'Close' : 'Cancel'}</Button>
          {phase !== 'done' && (
            <Button disabled={!canSend} onClick={() => { void send(); }}>
              {busy ? 'Sending…' : `Send ${total || ''} ${total === 1 ? 'invite' : 'invites'}`}
            </Button>
          )}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

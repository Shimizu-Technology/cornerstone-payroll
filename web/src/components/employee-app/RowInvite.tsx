import { useRef, useState } from 'react';
import { Button } from '@/components/ui/button';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import {
  employeeAppRolloutApi, inviteOutcomeMessage, newRequestKey, type InviteBatch,
} from '@/services/employee-app-rollout-api';

const POLL_MS = 3_000;

type Step =
  | { kind: 'idle' }
  | { kind: 'queued'; batchId: number }
  | { kind: 'done'; text: string; problem: boolean }
  | { kind: 'error'; text: string };

/**
 * Invite on one person's row. It starts a one-person group through the same
 * service as "Invite everyone" (its limits, its background send, and its
 * request key, so a second tap returns the same group instead of a second
 * email). It says "queued" until the group reports this person's email sent.
 */
export function RowInvite({ personId, personName, companyId, audience, disabled = false, onStarted, onFinished }: {
  personId: number;
  personName: string;
  companyId: number;
  audience: 'admin' | 'client';
  /** Another group of invites is going out; the server would refuse a second. */
  disabled?: boolean;
  onStarted?: (batch: InviteBatch) => void;
  onFinished?: () => void;
}) {
  const [step, setStep] = useState<Step>({ kind: 'idle' });
  const [starting, setStarting] = useState(false);
  // One key per row for this page's life: a repeat tap or retry replays it.
  const requestKey = useRef(newRequestKey());
  // Blocks a second tap that lands before React re-renders the busy button.
  const inFlight = useRef(false);

  function settle(batch: InviteBatch): boolean {
    const row = batch.results.find((result) => result.id === personId);
    if (!row && batch.state === 'running') return false;
    const problem = !row || row.outcome === 'error' || row.outcome === 'failed' || row.outcome === 'skipped';
    setStep({ kind: 'done', text: row ? inviteOutcomeMessage(row) : 'Check this person’s app status.', problem });
    onFinished?.();
    return true;
  }

  async function invite() {
    if (inFlight.current) return;
    inFlight.current = true;
    setStarting(true);
    try {
      const { data } = await employeeAppRolloutApi(companyId, audience).startGroup('invite', [personId], requestKey.current);
      onStarted?.(data);
      if (!settle(data)) setStep({ kind: 'queued', batchId: data.id });
    } catch (caught) {
      setStep({ kind: 'error', text: caught instanceof Error ? caught.message : 'Could not start this invite. Try again.' });
    } finally {
      inFlight.current = false;
      setStarting(false);
    }
  }

  useLiveRefresh({
    intervalMs: POLL_MS,
    enabled: step.kind === 'queued',
    resetKey: step.kind === 'queued' ? step.batchId : null,
    onRefresh: async (signal) => {
      if (step.kind !== 'queued') return;
      const { data } = await employeeAppRolloutApi(companyId, audience).group(step.batchId, signal);
      settle(data);
    },
  });

  if (step.kind === 'queued') {
    return <p role="status" className="text-sm text-neutral-700">Invite queued for {personName}. The email goes out in a minute or so.</p>;
  }
  if (step.kind === 'done') {
    return <p role="status" className={`text-sm ${step.problem ? 'text-danger-700' : 'text-success-800'}`}>{step.text}</p>;
  }
  return (
    <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
      <Button type="button" size="sm" variant="outline" loading={starting} disabled={disabled}
        aria-label={`Invite ${personName}`} onClick={() => void invite()}>
        Invite
      </Button>
      {step.kind === 'error' && <p role="alert" className="text-sm text-danger-700">{step.text}</p>}
    </div>
  );
}

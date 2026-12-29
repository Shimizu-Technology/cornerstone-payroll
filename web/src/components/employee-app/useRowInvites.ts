import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import {
  employeeAppRolloutApi, groupGone, inviteOutcomeMessage, newRequestKey, type InviteBatch,
} from '@/services/employee-app-rollout-api';

const POLL_MS = 3_000;

export type RowInviteStep =
  | { kind: 'idle' }
  | { kind: 'starting' }
  | { kind: 'queued'; batchId: number }
  | { kind: 'done'; text: string; problem: boolean }
  | { kind: 'error'; text: string };

const CHECK_STATUS = 'Check this person’s app status.';
const IDLE: RowInviteStep = { kind: 'idle' };

export interface RowInvites {
  /** Where this person's row invite stands. One answer per person, however many copies of the row the page draws. */
  step: (personId: number) => RowInviteStep;
  /** Someone's row invite has been tapped on this page (the row keeps its result after the reload drops Invite). */
  used: (personId: number) => boolean;
  invite: (personId: number) => Promise<void>;
  /** A row invite is starting or its email is still going out. */
  busy: boolean;
}

/**
 * Row invites for one page: each starts a one-person group through the same
 * service as "Invite everyone" (its limits, its background send, and its
 * request key, so a second tap returns the same group instead of a second
 * email). It says "queued" until the group reports this person's email sent.
 * The page keeps one of these, so the phone and computer copies of a row
 * show the same result, and one poll follows each queued invite.
 */
export function useRowInvites({ companyId, audience, onStarted, onFinished }: {
  companyId: number;
  audience: 'admin' | 'client';
  onStarted?: (batch: InviteBatch) => void;
  /** An invite ended (sent or not): reload who can be invited. */
  onFinished?: () => void;
}): RowInvites {
  const [steps, setSteps] = useState<ReadonlyMap<number, RowInviteStep>>(() => new Map());
  // One key per person for this page's life: a repeat tap or retry replays it.
  const keys = useRef(new Map<number, string>());
  // Blocks a second tap that lands before React re-renders the busy button.
  const inFlight = useRef(new Set<number>());
  const callbacks = useRef({ onStarted, onFinished });
  useEffect(() => { callbacks.current = { onStarted, onFinished }; });

  useEffect(() => {
    setSteps(new Map());
    keys.current.clear();
    inFlight.current.clear();
  }, [companyId, audience]);

  const put = useCallback((personId: number, next: RowInviteStep) => {
    setSteps((previous) => new Map(previous).set(personId, next));
  }, []);

  // The person's result once the group has one, or false while it's still going out.
  const settle = useCallback((personId: number, batch: InviteBatch): boolean => {
    const row = batch.results.find((result) => result.id === personId);
    if (!row && batch.state === 'running') return false;
    const problem = !row || row.outcome === 'error' || row.outcome === 'failed' || row.outcome === 'skipped';
    put(personId, { kind: 'done', text: row ? inviteOutcomeMessage(row) : CHECK_STATUS, problem });
    callbacks.current.onFinished?.();
    return true;
  }, [put]);

  const invite = useCallback(async (personId: number) => {
    if (inFlight.current.has(personId)) return;
    inFlight.current.add(personId);
    put(personId, { kind: 'starting' });
    let key = keys.current.get(personId);
    if (!key) { key = newRequestKey(); keys.current.set(personId, key); }
    try {
      const { data } = await employeeAppRolloutApi(companyId, audience).startGroup('invite', [personId], key);
      callbacks.current.onStarted?.(data);
      if (!settle(personId, data)) put(personId, { kind: 'queued', batchId: data.id });
    } catch (caught) {
      put(personId, { kind: 'error', text: caught instanceof Error ? caught.message : 'Could not start this invite. Try again.' });
    } finally {
      inFlight.current.delete(personId);
    }
  }, [audience, companyId, put, settle]);

  const queued = useMemo(() => [...steps].flatMap(([personId, step]) => step.kind === 'queued' ? [[personId, step.batchId] as const] : []), [steps]);
  const pollKey = queued.map(([personId, batchId]) => `${personId}:${batchId}`).join(',') || null;

  useLiveRefresh({
    intervalMs: POLL_MS,
    enabled: queued.length > 0,
    resetKey: pollKey,
    onRefresh: async (signal) => {
      const batchIds = [...new Set(queued.map(([, batchId]) => batchId))];
      for (const batchId of batchIds) {
        const people = queued.filter(([, id]) => id === batchId).map(([personId]) => personId);
        try {
          const { data } = await employeeAppRolloutApi(companyId, audience).group(batchId, signal);
          for (const personId of people) settle(personId, data);
        } catch (caught) {
          if (!groupGone(caught)) throw caught;
          for (const personId of people) put(personId, { kind: 'done', text: CHECK_STATUS, problem: true });
          callbacks.current.onFinished?.();
        }
      }
    },
  });

  const step = useCallback((personId: number) => steps.get(personId) ?? IDLE, [steps]);
  const used = useCallback((personId: number) => steps.has(personId), [steps]);
  const busy = useMemo(() => [...steps.values()].some((value) => value.kind === 'starting' || value.kind === 'queued'), [steps]);
  return useMemo(() => ({ step, used, invite, busy }), [busy, invite, step, used]);
}

/** The row's invite has been tapped and its email isn't out yet: the row reads "Sending the invite". */
export function sendingInvite(invites: RowInvites, personId: number): boolean {
  const kind = invites.step(personId).kind;
  return kind === 'starting' || kind === 'queued';
}

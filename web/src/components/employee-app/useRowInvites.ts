import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import {
  employeeAppRolloutApi, groupGone, inviteOutcomeMessage, newRequestKey, type InviteBatch,
} from '@/services/employee-app-rollout-api';

const POLL_MS = 3_000;
/** How long the row says "Sending" while the group can't be read before it says so instead. */
export const UNCONFIRMED_AFTER_MS = 120_000;

export type RowInviteStep =
  | { kind: 'idle' }
  | { kind: 'starting' }
  /** readAt: when the group was last read (or started); the row stops saying "Sending" if it can't be read for a while. */
  | { kind: 'queued'; batchId: number; readAt: number }
  /** The group couldn't be read for UNCONFIRMED_AFTER_MS: the row says so and offers a check. */
  | { kind: 'unconfirmed'; batchId: number; checking: boolean }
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
  /** Read an unconfirmed invite's group once more. */
  checkAgain: (personId: number) => Promise<void>;
  /** A row invite is starting, its email is still going out, or we can't tell: the server refuses another until it ends. */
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
export function useRowInvites({ companyId, audience, onStarted, onRead, onGone, onFinished, group = null, goneGroupId = null }: {
  companyId: number;
  audience: 'admin' | 'client';
  onStarted?: (batch: InviteBatch) => void;
  /** A row's group was read, or the server no longer has it: the page tells its progress panel. */
  onRead?: (batch: InviteBatch) => void;
  onGone?: (batchId: number) => void;
  /** The group the page's progress panel shows, as last read by the panel or a row, so both say the same. */
  group?: InviteBatch | null;
  goneGroupId?: number | null;
  /** An invite ended (sent or not): reload who can be invited. */
  onFinished?: () => void;
}): RowInvites {
  const [steps, setSteps] = useState<ReadonlyMap<number, RowInviteStep>>(() => new Map());
  // One key per person for this page's life: a repeat tap or retry replays it.
  const keys = useRef(new Map<number, string>());
  // Blocks a second tap that lands before React re-renders the busy button.
  const inFlight = useRef(new Set<number>());
  const callbacks = useRef({ onStarted, onRead, onGone, onFinished });
  useEffect(() => { callbacks.current = { onStarted, onRead, onGone, onFinished }; });
  // Every change goes through write, so an answer that lands before React draws the last one still sees it.
  const latestSteps = useRef(steps);
  const write = useCallback((next: ReadonlyMap<number, RowInviteStep>) => {
    latestSteps.current = next;
    setSteps(next);
  }, []);

  useEffect(() => {
    write(new Map());
    keys.current.clear();
    inFlight.current.clear();
  }, [companyId, audience, write]);

  const put = useCallback((personId: number, next: RowInviteStep) => {
    write(new Map(latestSteps.current).set(personId, next));
  }, [write]);

  // The person's result once the group has one, or false while it's still going out.
  const settle = useCallback((personId: number, batch: InviteBatch): boolean => {
    const row = batch.results.find((result) => result.id === personId);
    if (!row && batch.state === 'running') return false;
    const problem = !row || row.outcome === 'error' || row.outcome === 'failed' || row.outcome === 'skipped';
    put(personId, { kind: 'done', text: row ? inviteOutcomeMessage(row) : CHECK_STATUS, problem });
    callbacks.current.onFinished?.();
    return true;
  }, [put]);

  // Still waiting on this group: false once a newer read has settled the row, so a late answer can't undo it.
  const waitingOn = useCallback((personId: number, batchId: number): boolean => {
    const value = latestSteps.current.get(personId);
    return (value?.kind === 'queued' || value?.kind === 'unconfirmed') && value.batchId === batchId;
  }, []);

  // The panel read this group (or found it gone): the row's unfinished invite follows it.
  useEffect(() => {
    for (const [personId, value] of latestSteps.current) {
      if (value.kind !== 'queued' && value.kind !== 'unconfirmed') continue;
      if (value.batchId === goneGroupId) put(personId, { kind: 'done', text: CHECK_STATUS, problem: true });
      else if (group && value.batchId === group.id && !settle(personId, group)) put(personId, { kind: 'queued', batchId: group.id, readAt: Date.now() });
    }
  }, [goneGroupId, group, put, settle]);

  const invite = useCallback(async (personId: number) => {
    if (inFlight.current.has(personId)) return;
    inFlight.current.add(personId);
    put(personId, { kind: 'starting' });
    let key = keys.current.get(personId);
    if (!key) { key = newRequestKey(); keys.current.set(personId, key); }
    try {
      const { data } = await employeeAppRolloutApi(companyId, audience).startGroup('invite', [personId], key);
      callbacks.current.onStarted?.(data);
      if (!settle(personId, data)) put(personId, { kind: 'queued', batchId: data.id, readAt: Date.now() });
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
          const readAt = Date.now();
          callbacks.current.onRead?.(data);
          for (const personId of people.filter((id) => waitingOn(id, batchId))) {
            if (!settle(personId, data)) put(personId, { kind: 'queued', batchId, readAt });
          }
        } catch (caught) {
          if (!groupGone(caught)) throw caught;
          const waiting = people.filter((id) => waitingOn(id, batchId));
          if (!waiting.length) continue;
          for (const personId of waiting) put(personId, { kind: 'done', text: CHECK_STATUS, problem: true });
          callbacks.current.onGone?.(batchId);
          callbacks.current.onFinished?.();
        }
      }
    },
  });

  // A queued invite whose group hasn't been read for UNCONFIRMED_AFTER_MS stops saying "Sending".
  const oldestRead = useMemo(() => {
    const reads = [...steps.values()].flatMap((value) => value.kind === 'queued' ? [value.readAt] : []);
    return reads.length ? Math.min(...reads) : null;
  }, [steps]);
  useEffect(() => {
    if (oldestRead === null) return;
    const timer = setTimeout(() => {
      const now = Date.now();
      for (const [personId, value] of latestSteps.current) {
        if (value.kind === 'queued' && now - value.readAt >= UNCONFIRMED_AFTER_MS) {
          put(personId, { kind: 'unconfirmed', batchId: value.batchId, checking: false });
        }
      }
    }, Math.max(0, oldestRead + UNCONFIRMED_AFTER_MS - Date.now()));
    return () => clearTimeout(timer);
  }, [oldestRead, put]);

  const checkAgain = useCallback(async (personId: number) => {
    const current = steps.get(personId);
    if (current?.kind !== 'unconfirmed' || current.checking) return;
    const { batchId } = current;
    put(personId, { kind: 'unconfirmed', batchId, checking: true });
    try {
      const { data } = await employeeAppRolloutApi(companyId, audience).group(batchId);
      if (!waitingOn(personId, batchId)) return;
      callbacks.current.onRead?.(data);
      if (!settle(personId, data)) put(personId, { kind: 'queued', batchId, readAt: Date.now() });
    } catch (caught) {
      const now = latestSteps.current.get(personId);
      if (now?.kind !== 'unconfirmed' || now.batchId !== batchId) return;
      if (groupGone(caught)) {
        put(personId, { kind: 'done', text: CHECK_STATUS, problem: true });
        callbacks.current.onGone?.(batchId);
        callbacks.current.onFinished?.();
      } else {
        put(personId, { kind: 'unconfirmed', batchId, checking: false });
      }
    }
  }, [audience, companyId, put, settle, steps, waitingOn]);

  const step = useCallback((personId: number) => steps.get(personId) ?? IDLE, [steps]);
  const used = useCallback((personId: number) => steps.has(personId), [steps]);
  const busy = useMemo(() => [...steps.values()].some((value) => value.kind === 'starting' || value.kind === 'queued' || value.kind === 'unconfirmed'), [steps]);
  return useMemo(() => ({ step, used, invite, checkAgain, busy }), [busy, checkAgain, invite, step, used]);
}

/** The row's invite has been tapped and its email isn't out yet: the row reads "Sending the invite". */
export function sendingInvite(invites: RowInvites, personId: number): boolean {
  const kind = invites.step(personId).kind;
  return kind === 'starting' || kind === 'queued';
}

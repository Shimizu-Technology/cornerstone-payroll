import { useState, useSyncExternalStore } from 'react';

/**
 * The one place the Saved payees page decides whether a change may go out.
 *
 * - Every request that reports `can_manage` (the page's two list loads, a
 *   payee picker's list load) is tracked on its own and counted until it
 *   settles, whatever the others do. A write waits while any is out.
 * - Any response with `can_manage: false` latches the page as revoked. Only
 *   a later refresh can lift it, and only one that started after the last
 *   denial, got an allowed answer from both lists, left nothing else
 *   outstanding, and settled while no form was open. A remount (a reload or
 *   another client) starts a fresh gate.
 *
 * The server still refuses an unauthorized write; this keeps the screen from
 * offering one it would refuse.
 */
export interface WriteGateState {
  /** Requests that can report access and haven't settled. */
  pending: number;
  /** A response said the user can't make changes. */
  revoked: boolean;
}

export interface WriteGate {
  subscribe: (listener: () => void) => () => void;
  get: () => WriteGateState;
  /** Counts the request until it settles and latches a `can_manage: false` answer. */
  track: <T extends { can_manage: boolean }>(request: Promise<T>) => Promise<T>;
  /** A mark taken before a refresh starts, for `restore`. */
  mark: () => number;
  /** Lifts the latch after a refresh that started at `mark` and was allowed by every list, if nothing has said otherwise since. */
  restore: (mark: number, formOpen: boolean) => void;
  /** Read at the moment of a click: nothing out and nothing revoked. */
  canWrite: () => boolean;
}

export function createWriteGate(): WriteGate {
  let state: WriteGateState = { pending: 0, revoked: false };
  // Bumped by every denial, so a refresh can tell whether one arrived after it started.
  let denials = 0;
  const listeners = new Set<() => void>();
  const set = (next: Partial<WriteGateState>) => {
    state = { ...state, ...next };
    listeners.forEach((listener) => listener());
  };

  return {
    subscribe: (listener) => {
      listeners.add(listener);
      return () => { listeners.delete(listener); };
    },
    get: () => state,
    track: async (request) => {
      set({ pending: state.pending + 1 });
      try {
        const result = await request;
        if (!result.can_manage) {
          denials += 1;
          set({ revoked: true });
        }
        return result;
      } finally {
        set({ pending: state.pending - 1 });
      }
    },
    mark: () => denials,
    restore: (mark, formOpen) => {
      if (state.revoked && !formOpen && mark === denials && state.pending === 0) set({ revoked: false });
    },
    canWrite: () => state.pending === 0 && !state.revoked,
  };
}

/** A gate for the life of the component, and its current state. */
export function useWriteGate(): [WriteGate, WriteGateState] {
  const [gate] = useState(createWriteGate);
  const state = useSyncExternalStore(gate.subscribe, gate.get, gate.get);
  return [gate, state];
}

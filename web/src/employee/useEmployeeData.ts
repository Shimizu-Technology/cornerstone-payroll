import { useCallback, useEffect, useRef, useState } from 'react';
import { EmployeeApiError, type EmployeeApi } from './api';
import { useReadySession } from './contexts';

/**
 * Failures that belong to the whole session, not one screen: signed out, the
 * link gone (confirmed by the API client), or two-step sign-in needed. Screens pass these to
 * reportError so the session shows the right full screen.
 * Temporary unavailability (`employee_app_unavailable`) is retryable and never counts as a session error.
 */
export function isSessionError(error: unknown): error is EmployeeApiError {
  return error instanceof EmployeeApiError
    && (error.kind === 'not_found' || error.kind === 'unauthorized' || error.kind === 'mfa_enrollment_required' || error.kind === 'mfa_required'
      || error.kind === 'terms_acceptance_required');
}

export type LoadErrorKind = 'offline' | 'network' | 'rate_limited' | 'employee_app_unavailable' | 'server';

/** What `useEmployeeData` gives back, so a page can load once and hand it to its cards. */
export interface EmployeeData<T> { state: DataState<T>; reload: () => void; update: (data: T) => void }

export type DataState<T> =
  | { status: 'loading' }
  | { status: 'ready'; data: T }
  /** A failure this screen can recover from on its own: offline, network unreachable, too many tries, temporarily unavailable, a server error. */
  | { status: 'error'; kind: LoadErrorKind };

/**
 * Loads one thing for the open link and keeps it in session memory, so going
 * from the list to a stub and back doesn't reload. Memory is a Map in React
 * state: it's gone on reload, sign-out or a switch of employer, and nothing is
 * written to the device. Session failures sign out or show a full screen.
 * Other failures stay on this screen with Try again. A screen that needs
 * current status on entry can opt in to fetching before showing cached data,
 * and with keepCachedWhileRefreshing it keeps showing that cached copy while
 * the fresh read runs, so a card doesn't flicker on every entry.
 */
export function useEmployeeData<T>(
  key: string | null,
  load: (api: EmployeeApi, linkId: string, signal: AbortSignal) => Promise<T>,
  { refreshOnEntry = false, keepCachedWhileRefreshing = false }: { refreshOnEntry?: boolean; keepCachedWhileRefreshing?: boolean } = {},
): EmployeeData<T> {
  const { api, state: session, reportError, memory } = useReadySession();
  const linkId = session.link.id;
  const cacheKey = key ? `${linkId}:${key}` : null;
  const [attempt, setAttempt] = useState(0);
  // Tagged with its key, so a screen that switches stubs never shows the last one's data.
  const [loaded, setLoaded] = useState<{ key: string; state: DataState<T> } | null>(null);

  // The load in flight, so newer data from `update` can cancel it.
  const loadingRef = useRef<{ key: string; controller: AbortController } | null>(null);

  useEffect(() => {
    if (!cacheKey || (!refreshOnEntry && memory.has(cacheKey))) return undefined;
    const controller = new AbortController();
    loadingRef.current = { key: cacheKey, controller };
    setLoaded({ key: cacheKey, state: { status: 'loading' } });
    load(api, linkId, controller.signal).then((data) => {
      if (controller.signal.aborted) return;
      memory.set(cacheKey, data);
      setLoaded({ key: cacheKey, state: { status: 'ready', data } });
    }, (error: unknown) => {
      if (controller.signal.aborted) return;
      if (error instanceof EmployeeApiError && (
        error.kind === 'offline'
        || error.kind === 'network'
        || error.kind === 'rate_limited'
        || error.kind === 'employee_app_unavailable'
      )) {
        setLoaded({ key: cacheKey, state: { status: 'error', kind: error.kind } });
      } else if (isSessionError(error)) {
        reportError(error);
      } else {
        setLoaded({ key: cacheKey, state: { status: 'error', kind: 'server' } });
      }
    });
    return () => controller.abort();
    // `load` is a fresh closure on every render; the key says what it loads.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [cacheKey, attempt, api, linkId, memory, refreshOnEntry, reportError]);

  const reload = useCallback(() => {
    if (cacheKey) memory.delete(cacheKey);
    setAttempt((n) => n + 1);
  }, [cacheKey, memory]);
  const update = useCallback((data: T) => {
    if (!cacheKey) return;
    // A load that started earlier must not land late and put older data back.
    if (loadingRef.current?.key === cacheKey) loadingRef.current.controller.abort();
    memory.set(cacheKey, data);
    setLoaded({ key: cacheKey, state: { status: 'ready', data } });
  }, [cacheKey, memory]);

  let state: DataState<T> = { status: 'loading' };
  if (loaded && loaded.key === cacheKey) state = loaded.state;
  else if (!refreshOnEntry && cacheKey && memory.has(cacheKey)) state = { status: 'ready', data: memory.get(cacheKey) as T };
  if (state.status === 'loading' && keepCachedWhileRefreshing && cacheKey && memory.has(cacheKey)) {
    state = { status: 'ready', data: memory.get(cacheKey) as T };
  }
  return { state, reload, update };
}

import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { chooseLink, createEmployeeApi, EmployeeApiError, problemFor, usableLinks, type EmployeeLink } from './api';
import { API_BASE_URL, TENANT_SLUG, today } from './config';
import { EmployeeSessionContext, useEmployeeAuth, type EmployeeSessionState, type EmployeeSessionValue } from './contexts';
import { useSignOut } from './hooks';
import { resetAnalytics } from '@/lib/analytics';

/** How long opening the app may take before it shows the error screen with Try again. */
export const SESSION_LOAD_TIMEOUT_MS = 15_000;
/** The least time between quiet payday checks when the employee comes back to the app. */
export const PAYDAY_REFRESH_GAP_MS = 30_000;

class SessionLoadTimeout extends Error {}

/** Answers that mean this login has no invite waiting, rather than "not now". */
const NO_INVITE_WAITING = new Set<unknown>(['unauthorized', 'not_found', 'resource_not_found']);

/**
 * Opens the signed-in employee's pay: finds their link for this client
 * (GET /employee/links), asks them to pick an employer when there's more than
 * one on a shared host, then checks it (GET /employee/context). Data screens
 * use the same client, which sends the link in X-Employee-Link-Id. Nothing is
 * stored on the device: the chosen employer and loaded pay live in memory.
 */
export function EmployeeSessionProvider({ viewOnly = false, support, initialLinkId = null, children }: {
  viewOnly?: boolean;
  support?: { token: string; link: EmployeeLink };
  /** The link just claimed or reactivated, so a login with several employers opens that one. */
  initialLinkId?: string | null;
  children: ReactNode;
}): ReactElement {
  const { getToken } = useEmployeeAuth();
  const signOut = useSignOut();
  const api = useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken, grantToken: support?.token }), [getToken, support?.token]);
  const [state, setState] = useState<EmployeeSessionState>({ status: 'loading' });
  const [attempt, setAttempt] = useState(0);
  const [chosenId, setChosenId] = useState<string | null>(initialLinkId);
  const opened = useRef(false);
  /** When the context (and so the payday) was last read: the quiet re-read counts its gap from here. */
  const contextReadAt = useRef(0);
  const [switchFailure, setSwitchFailure] = useState(false);
  const switching = useRef<AbortController | null>(null);
  const [memory, setMemory] = useState(() => new Map<string, unknown>());

  useEffect(() => {
    // `cancelled` is cleanup (unmount, or a newer attempt): stay quiet.
    // A deadline that passes aborts the requests too, but shows the error screen.
    let cancelled = false;
    const controller = new AbortController();
    let timer: number | undefined;
    const deadline = new Promise<never>((_, reject) => {
      timer = window.setTimeout(() => {
        controller.abort();
        reject(new SessionLoadTimeout());
      }, SESSION_LOAD_TIMEOUT_MS);
    });
    // Waits on the request, but never longer than the deadline (getToken can't be aborted).
    const bounded = <T,>(request: Promise<T>): Promise<T> => Promise.race([request, deadline]);
    deadline.catch(() => undefined);

    setState({ status: 'loading' });
    void (async (): Promise<void> => {
      try {
        const links = support ? [support.link] : await bounded(api.links(controller.signal)).catch(async (error: unknown) => {
          // No worker behind this login yet. Someone who left sign-up before its
          // last page and signed in later still has the invite to connect.
          if (viewOnly || !(error instanceof EmployeeApiError) || error.status !== 404) throw error;
          try {
            await bounded(api.bindAccount());
          } catch (bindError) {
            throw bindError instanceof EmployeeApiError && NO_INVITE_WAITING.has(bindError.kind) ? error : bindError;
          }
          if (cancelled) throw error;
          return bounded(api.links(controller.signal));
        });
        const choice = support?.link ?? chooseLink(links, today(), TENANT_SLUG, chosenId);
        if (cancelled) return;
        if (choice === 'choose') {
          const usable = usableLinks(links, today(), TENANT_SLUG);
          setState({ status: 'choose', links: typeof usable === 'string' ? [] : usable });
          return;
        }
        if (typeof choice === 'string') {
          setState({ status: 'problem', problem: choice });
          return;
        }
        const info = await bounded(api.context(choice.id, controller.signal));
        if (cancelled) return;
        opened.current = true;
        contextReadAt.current = Date.now();
        const usable = usableLinks(links, today(), TENANT_SLUG);
        setState({ status: 'ready', link: choice, links: typeof usable === 'string' ? [choice] : usable, info });
      } catch (error) {
        if (cancelled) return;
        const problem = error instanceof SessionLoadTimeout || controller.signal.aborted ? 'error' : problemFor(error, { opened: opened.current });
        setState({ status: 'problem', problem });
      } finally {
        window.clearTimeout(timer);
      }
    })();
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [api, attempt, chosenId, support, viewOnly]);

  // An expected payday becomes a real one (or moves) once payroll starts, often
  // while the app sits open. Coming back to the app re-reads the context
  // quietly, as time-only.tsx does, and updates only the payday: the session,
  // its screens and their memory stay as they are, and a failed read changes nothing.
  const readyLinkId = state.status === 'ready' ? state.link.id : null;
  useEffect(() => {
    if (!readyLinkId) return;
    let controller: AbortController | null = null;
    const revalidate = (): void => {
      // From the last read, not from when these listeners were attached: the
      // effect can run a moment after the screen first shows.
      if (Date.now() - contextReadAt.current < PAYDAY_REFRESH_GAP_MS) return;
      contextReadAt.current = Date.now();
      controller?.abort();
      const next = new AbortController();
      controller = next;
      void api.context(readyLinkId, next.signal).then((fresh) => {
        if (next.signal.aborted) return;
        setState((current) => (current.status === 'ready' && current.link.id === readyLinkId
          && (current.info.nextPayday !== fresh.nextPayday || current.info.nextPaydayExpected !== fresh.nextPaydayExpected)
          ? { ...current, info: { ...current.info, nextPayday: fresh.nextPayday, nextPaydayExpected: fresh.nextPaydayExpected } }
          : current));
      }, () => undefined);
    };
    const onVisibilityChange = (): void => {
      if (document.visibilityState === 'visible') revalidate();
    };
    window.addEventListener('focus', revalidate);
    document.addEventListener('visibilitychange', onVisibilityChange);
    return () => {
      controller?.abort();
      window.removeEventListener('focus', revalidate);
      document.removeEventListener('visibilitychange', onVisibilityChange);
    };
  }, [api, readyLinkId]);

  const problem = state.status === 'problem' ? state.problem : null;

  // The API no longer accepts this session: sign out. If that fails, show the
  // error screen (Try again, Sign out) rather than an endless loading screen.
  useEffect(() => {
    if (problem !== 'signed_out') return;
    let current = true;
    void signOut().then((signedOut) => {
      if (!signedOut && current) setState({ status: 'problem', problem: 'error' });
    });
    return () => {
      current = false;
    };
  }, [problem, signOut]);

  const retry = useCallback((): void => setAttempt((n) => n + 1), []);

  // Come back on its own when the connection returns. If it came back before
  // this listener was added, retry once now. A load that then fails while
  // online shows the error screen, not offline, so this can't loop.
  useEffect(() => {
    if (problem !== 'offline') return;
    if (navigator.onLine) {
      retry();
      return;
    }
    window.addEventListener('online', retry);
    return () => window.removeEventListener('online', retry);
  }, [problem, retry]);

  const reportError = useCallback((error: unknown): void => {
    // New terms took effect mid-visit: reload the context, which asks for them.
    if (error instanceof EmployeeApiError && error.kind === 'terms_acceptance_required') {
      setAttempt((n) => n + 1);
      return;
    }
    setState({ status: 'problem', problem: problemFor(error, { opened: opened.current }) });
  }, []);

  useEffect(() => () => {
    const pending = switching.current;
    switching.current = null;
    pending?.abort();
  }, [api]);

  const chooseLinkId = useCallback((linkId: string | null): void => {
    if (switching.current || (state.status === 'ready' && linkId === state.link.id)) return;
    const move = (): void => {
      // This employer's data stays scoped to this session and its analytics instance.
      setMemory(new Map());
      resetAnalytics();
      opened.current = false;
      setChosenId(linkId);
      setAttempt((n) => n + 1);
    };

    setSwitchFailure(false);
    // While new terms wait for an answer the API refuses the draft discard
    // (terms_acceptance_required), and no draft can have been edited since.
    if (state.status !== 'ready' || !state.info.features.w4Drafts || viewOnly || support || state.info.terms?.accepted === false) {
      move();
      return;
    }
    const controller = new AbortController();
    switching.current = controller;
    const timer = window.setTimeout(() => controller.abort(), SESSION_LOAD_TIMEOUT_MS);
    // Token acquisition can hang independently of the cancellable DELETE.
    const cancelled = new Promise<never>((_, reject) => {
      controller.signal.addEventListener('abort', () => reject(new SessionLoadTimeout()), { once: true });
    });
    void Promise.race([api.discardW4Draft(state.link.id, controller.signal), cancelled]).then(() => {
      if (switching.current === controller) move();
    }, (error: unknown) => {
      if (switching.current !== controller) return;
      if (error instanceof EmployeeApiError && ['not_found', 'resource_not_found', 'terms_acceptance_required'].includes(error.kind)) move();
      else setSwitchFailure(true);
    }).finally(() => {
      window.clearTimeout(timer);
      if (switching.current === controller) switching.current = null;
    });
  }, [api, state, support, viewOnly]);

  // Tracked apart, so a view-only look at a former employee shows exactly what that employee sees.
  const isFormer = state.status === 'ready' && (state.link.status === 'former' || state.info.status === 'former');
  const isViewOnly = viewOnly || Boolean(support);

  const value = useMemo<EmployeeSessionValue>(
    () => ({ state, api, retry, reportError, chooseLink: chooseLinkId, switchFailure, isFormer, isViewOnly, readOnly: isFormer || isViewOnly, memory }),
    [state, api, retry, reportError, chooseLinkId, switchFailure, isFormer, isViewOnly, memory],
  );
  return <EmployeeSessionContext.Provider value={value}>{children}</EmployeeSessionContext.Provider>;
}

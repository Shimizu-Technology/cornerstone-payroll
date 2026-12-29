/* eslint-disable react-refresh/only-export-components */
import { createContext, useCallback, useContext, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type ReactNode, type Dispatch, type SetStateAction } from 'react';
import { createPortal } from 'react-dom';
import { WRITE_MAINTENANCE_EVENT } from '@/services/write-maintenance';
import { errorRecovery } from '@/lib/error-recovery';
import { AlertCircle, CheckCircle2, Info, TriangleAlert, X } from 'lucide-react';

// Legacy check dialogs use a body portal above the shared dialog tier.
export const ACTION_OVERLAY_LAYERS = { legacyDialog: 'z-[9999]', feedback: 'z-[10000]' } as const;

export type FeedbackTone = 'error' | 'success' | 'warning' | 'info';
type FeedbackInput = { tone: FeedbackTone; message: string; children?: ReactNode };
type FeedbackEntry = FeedbackInput & { id: string; revision: number; scope: string; owners: string[]; content?: () => ReactNode; writeMaintenance?: boolean };
interface FeedbackContextValue {
  notify: (input: FeedbackInput, owner?: string) => void;
  notifyCurrent: (input: FeedbackInput, owner?: string) => void;
  publish: (input: FeedbackInput, owner: string, content: () => ReactNode) => void;
  release: (owner: string) => void;
  dismissNotice: (input: FeedbackInput, owner: string) => void;
}
const FeedbackContext = createContext<FeedbackContextValue | null>(null);
const tones = {
  error: { label: 'Action needs attention', icon: AlertCircle, style: 'border-red-300 bg-white text-red-950', accent: 'bg-red-100 text-red-700' },
  success: { label: 'Completed', icon: CheckCircle2, style: 'border-emerald-300 bg-white text-emerald-950', accent: 'bg-emerald-100 text-emerald-700' },
  warning: { label: 'Review this action', icon: TriangleAlert, style: 'border-amber-300 bg-white text-amber-950', accent: 'bg-amber-100 text-amber-700' },
  info: { label: 'Update', icon: Info, style: 'border-blue-300 bg-white text-blue-950', accent: 'bg-blue-100 text-blue-700' },
};

/**
 * How far down the screen the page header that's showing reaches, in pixels,
 * so toasts open below its title and buttons instead of over them. 0 when no
 * header is on screen, or when one reaches past half the screen (a phone on
 * its side), where toasts keep their usual place rather than sit at the bottom.
 */
export function pageHeaderClearance(): number {
  if (typeof document === 'undefined' || typeof window === 'undefined') return 0;
  let bottom = 0;
  for (const header of document.querySelectorAll<HTMLElement>('[data-page-header]')) {
    const rect = header.getBoundingClientRect();
    if (rect.height > 0 && rect.bottom > 0) bottom = Math.max(bottom, rect.bottom);
  }
  return bottom > window.innerHeight / 2 ? 0 : Math.ceil(bottom);
}

// Headers change with the route and nothing announces it, so while a toast shows its place is checked this often.
const CLEARANCE_CHECK_MS = 300;

/** Ordinary feedback is scoped to the signed-in user and company. */
export function FeedbackProvider({ children, scopeKey = 'default' }: { children: ReactNode; scopeKey?: string }) {
  const [entries, setEntries] = useState<FeedbackEntry[]>([]);
  const sequence = useRef(0);
  const currentScope = useRef(scopeKey);
  currentScope.current = scopeKey;
  const enqueue = useCallback((input: FeedbackInput & { writeMaintenance?: boolean }, owner?: string, content?: () => ReactNode, replaceOwner = false) => {
    if (!input.message.trim() || currentScope.current !== scopeKey) return;
    setEntries((current) => {
      if (currentScope.current !== scopeKey) return current;
      const scoped = current.filter((entry) => entry.scope === scopeKey).flatMap((entry) => {
        if (input.writeMaintenance && entry.message === input.message && entry.tone === 'error') return [];
        if (!replaceOwner || !owner || !entry.owners.includes(owner) || (entry.tone !== 'error' && entry.tone !== 'warning')) return [entry];
        const owners = entry.owners.filter((value) => value !== owner);
        return owners.length ? [{ ...entry, owners }] : [];
      });
      // API errors can also be published by a form's catch or by ActionFeedback.
      if (input.tone === 'error' && scoped.some(entry => entry.writeMaintenance && entry.message === input.message)) return scoped;
      const rich = Boolean(input.children || content?.());
      const existing = scoped.find((entry) => entry.tone === input.tone && entry.message === input.message &&
        ((!rich && !entry.children && !entry.content?.()) || (owner && entry.owners.includes(owner))));
      // A repeat keeps one toast but restarts its lifetime, so a second save stays readable.
      if (existing) return scoped.map((entry) => entry.id === existing.id
        ? { ...entry, ...input, revision: entry.revision + 1, content: content || entry.content, writeMaintenance: input.writeMaintenance || entry.writeMaintenance, owners: owner ? [...new Set([...entry.owners, owner])] : entry.owners }
        : entry);
      return [{ ...input, scope: scopeKey, id: `feedback-${++sequence.current}`, revision: 0, owners: owner ? [owner] : [], content }, ...scoped];
    });
  }, [scopeKey]);
  const notify = useCallback((input: FeedbackInput, owner?: string) => enqueue(input, owner, undefined, true), [enqueue]);
  // Explicitly named results can follow the signed-in operator across clients.
  const currentNotify = useRef(notify);
  currentNotify.current = notify;
  const notifyCurrent = useCallback((input: FeedbackInput, owner?: string) => currentNotify.current(input, owner), []);
  useEffect(() => {
    const onMaintenance = (event: Event) => {
      if (event instanceof CustomEvent && typeof event.detail === 'string') {
        enqueue({ tone: 'info', message: event.detail, writeMaintenance: true });
      }
    };
    window.addEventListener(WRITE_MAINTENANCE_EVENT, onMaintenance);
    return () => window.removeEventListener(WRITE_MAINTENANCE_EVENT, onMaintenance);
  }, [enqueue]);
  const publish = useCallback((input: FeedbackInput, owner: string, content: () => ReactNode) => enqueue(input, owner, content), [enqueue]);
  const release = useCallback((owner: string) => {
    setEntries((current) => current.flatMap((entry) => {
      if (!entry.owners.includes(owner)) return [entry];
      const owners = entry.owners.filter((value) => value !== owner);
      // Successes remain visible across navigation. Errors disappear when their source resolves.
      return owners.length || entry.tone === 'success' || entry.tone === 'info' ? [{ ...entry, owners }] : [];
    }));
  }, []);
  const dismiss = useCallback((id: string) => {
    const active = document.activeElement;
    if (active instanceof HTMLElement && active.closest('[data-feedback-portal]')) {
      // Managed dialogs keep priority over the layout's mobile navigation.
      const dialog = document.querySelector<HTMLElement>('[data-dialog-portal]:not([inert]) [role="dialog"]')
        ?? Array.from(document.querySelectorAll<HTMLElement>('[role="dialog"][aria-modal="true"][tabindex]'))
          .find((candidate) => !candidate.closest('[inert]'));
      dialog?.focus();
    }
    setEntries((current) => current.filter((entry) => entry.id !== id));
  }, []);
  // Withdraws only this owner's claim, so another component showing the same message keeps its toast.
  const dismissNotice = useCallback((input: FeedbackInput, owner: string) => {
    setEntries((current) => current.flatMap((entry) => {
      if (entry.scope !== scopeKey || entry.tone !== input.tone || entry.message !== input.message || !entry.owners.includes(owner)) return [entry];
      const owners = entry.owners.filter((value) => value !== owner);
      return owners.length ? [{ ...entry, owners }] : [];
    }));
  }, [scopeKey]);
  const value = useMemo(() => ({ notify, notifyCurrent, publish, release, dismissNotice }), [notify, notifyCurrent, publish, release, dismissNotice]);
  useEffect(() => { setEntries((current) => current.filter((entry) => entry.scope === scopeKey)); }, [scopeKey]);
  const visible = entries.filter((entry) => entry.scope === scopeKey);
  const region = useRef<HTMLDivElement>(null);
  const showing = visible.length > 0;
  // Below the page header when one is on screen; otherwise the usual spot under the app bar.
  useLayoutEffect(() => {
    const element = region.current;
    if (!showing || !element) return;
    let last = -1;
    let frame: number | null = null;
    const place = () => {
      const clearance = pageHeaderClearance();
      if (clearance === last) return;
      last = clearance;
      element.style.setProperty('--feedback-header-clearance', `${clearance}px`);
    };
    // Scrolling fires many events a frame (any scrolling list counts); one measurement a frame is enough.
    const schedule = () => {
      if (frame !== null) return;
      frame = window.requestAnimationFrame(() => { frame = null; place(); });
    };
    place();
    window.addEventListener('scroll', schedule, { capture: true, passive: true });
    window.addEventListener('resize', schedule);
    const timer = window.setInterval(place, CLEARANCE_CHECK_MS);
    return () => {
      window.removeEventListener('scroll', schedule, { capture: true });
      window.removeEventListener('resize', schedule);
      window.clearInterval(timer);
      if (frame !== null) window.cancelAnimationFrame(frame);
    };
  }, [showing]);
  return <FeedbackContext.Provider value={value}>
    {children}
    {typeof document !== 'undefined' && createPortal(
      <div ref={region} data-feedback-portal role="region" aria-label="Notifications" className={`pointer-events-none fixed inset-x-0 [--feedback-top:max(calc(4.5rem+env(safe-area-inset-top)),calc(var(--feedback-header-clearance,0px)+0.75rem))] top-(--feedback-top) mx-auto ${ACTION_OVERLAY_LAYERS.feedback} flex max-h-[min(60dvh,36rem,calc(100dvh-var(--feedback-top)-max(1rem,env(safe-area-inset-bottom))))] w-[min(32rem,calc(100vw-2rem))] flex-col gap-3 overflow-y-auto overscroll-contain p-1 lg:inset-x-auto lg:right-6 lg:[--feedback-top:max(calc(6.5rem+env(safe-area-inset-top)),calc(var(--feedback-header-clearance,0px)+0.75rem))] lg:mx-0 lg:w-[min(28rem,calc(100vw-3rem))]`}>
        {visible.map((entry) => <FeedbackToast key={entry.id} entry={entry} dismiss={dismiss} />)}
      </div>, document.body)}
  </FeedbackContext.Provider>;
}

function FeedbackToast({ entry, dismiss }: { entry: FeedbackEntry; dismiss: (id: string) => void }) {
  const [hovered, setHovered] = useState(false);
  const [focused, setFocused] = useState(false);
  const remaining = useRef(10_000);
  const messageId = useId();
  const paused = hovered || focused;
  useEffect(() => { remaining.current = 10_000; }, [entry.revision]);
  useEffect(() => {
    if (paused || (entry.tone !== 'success' && entry.tone !== 'info')) return;
    const started = Date.now();
    const timer = window.setTimeout(() => dismiss(entry.id), remaining.current);
    return () => { window.clearTimeout(timer); remaining.current = Math.max(0, remaining.current - (Date.now() - started)); };
  }, [dismiss, entry.id, entry.revision, entry.tone, paused]);
  const { label, icon: Icon, style, accent } = tones[entry.tone];
  const recovery = entry.tone === 'error' ? errorRecovery(entry.message) : null;
  // Confirmations wait for the screen reader to finish; only errors interrupt.
  return <div role={entry.tone === 'error' ? 'alert' : 'status'} aria-live={entry.tone === 'error' ? 'assertive' : 'polite'} aria-atomic="true" data-feedback-tone={entry.tone}
    onMouseEnter={() => setHovered(true)} onMouseLeave={() => setHovered(false)}
    onFocusCapture={() => setFocused(true)} onBlurCapture={(event) => { if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setFocused(false); }}
    className={`pointer-events-auto flex items-start gap-3 rounded-2xl border p-3 shadow-xl shadow-neutral-950/15 motion-safe:animate-[feedback-enter_160ms_ease-out] ${style}`}>
    <span className={`mt-1 rounded-full p-2 ${accent}`}><Icon aria-hidden="true" className="h-5 w-5" /></span>
    <div className="min-w-0 flex-1 py-1"><p className="text-sm font-semibold">{label}</p><div id={messageId} className="mt-1 break-words text-sm leading-6 [&_a]:underline [&_button]:min-h-11 [&_button]:min-w-11">{entry.content?.() || entry.children || entry.message}</div>{recovery && <p className="mt-2 break-words text-sm leading-6 text-neutral-700"><span className="font-semibold">What to do: </span>{recovery}</p>}</div>
    {/* Named without the message, so a toast about "Truck loan" never shares a
        button name with the Truck loan row; the message is its description. */}
    <button type="button" aria-label="Dismiss notification" aria-describedby={messageId} className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl text-neutral-600 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500" onClick={() => dismiss(entry.id)}><X aria-hidden="true" className="h-5 w-5" /></button>
  </div>;
}

/**
 * Explicit replacement for transient action banners; rich details are preserved.
 * A success toast normally outlives its source; with withdrawOnClear, clearing
 * the message also removes the toast (for a page that shows an inline notice instead).
 */
export function ActionFeedback({ tone, message, children, retryKey, withdrawOnClear = false }: FeedbackInput & { retryKey?: number; withdrawOnClear?: boolean }) {
  const feedback = useContext(FeedbackContext);
  const owner = useId();
  const content = useRef(children);
  content.current = children;
  const publish = feedback?.publish;
  const release = feedback?.release;
  const dismissNotice = feedback?.dismissNotice;
  const cleared = useRef(false);
  cleared.current = withdrawOnClear && !message.trim();
  useEffect(() => {
    if (!message.trim() || !publish || !release || !dismissNotice) return;
    publish({ tone, message }, owner, () => content.current);
    return () => {
      if (cleared.current) dismissNotice({ tone, message }, owner);
      else release(owner);
    };
  }, [dismissNotice, message, owner, publish, release, tone, retryKey]);
  if (feedback || !message.trim()) return null;
  // Standalone tests and server-rendered components retain readable feedback.
  return <div role={tone === 'error' ? 'alert' : 'status'}>{children || message}</div>;
}

export function useFeedback({ acrossClients = false } = {}): { notify: (input: FeedbackInput) => void; dismiss: (input: FeedbackInput) => void } {
  const feedback = useContext(FeedbackContext);
  const owner = useId();
  const publish = acrossClients ? feedback?.notifyCurrent : feedback?.notify;
  const release = feedback?.release;
  useEffect(() => () => release?.(owner), [owner, release]);
  const notify = useCallback((input: FeedbackInput) => publish?.(input, acrossClients ? undefined : owner), [acrossClients, owner, publish]);
  const dismissNotice = feedback?.dismissNotice;
  const dismiss = useCallback((input: FeedbackInput) => dismissNotice?.(input, owner), [dismissNotice, owner]);
  return useMemo(() => ({ notify, dismiss }), [notify, dismiss]);
}


/** Retain error state while letting a repeated failed attempt show a dismissed toast again. */
export function useFeedbackState<T>(initial: T | (() => T)): [T, Dispatch<SetStateAction<T>>, number] {
  const [value, setValue] = useState<T>(initial);
  const [attempt, setAttempt] = useState(0);
  const setFeedback = useCallback<Dispatch<SetStateAction<T>>>((next) => {
    setValue(next);
    setAttempt((previous) => previous + 1);
  }, []);
  return [value, setFeedback, attempt];
}

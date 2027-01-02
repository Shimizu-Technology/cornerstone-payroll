import { useCallback, useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import type { TaxReturnRecordState } from '@/hooks/useTaxReturnRecord';
import { appScroller, onAppScroll } from '@/lib/app-scroll';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';

/** How often an open return asks whether anything on it changed: one small question while nothing did. */
export const RETURN_REFRESH_MS = 60_000;
/** The same while an email to the client is waiting to go, so what became of it shows soon after. */
export const WAITING_EMAIL_REFRESH_MS = 30_000;
/** How long after the last touch, key or scroll the page still counts as being used. */
const IDLE_MS = 2_000;
/** How long a text box with the cursor in it still counts as being typed in. What's in it is kept either way. */
const TYPING_MS = 60_000;
/** How long a list somebody went to still counts as being picked from: closing it without a change tells nobody. */
const PICKING_MS = 60_000;
/** How often a page in use looks whether it is free again. */
const LOOK_MS = 500;
/** How long cards that read their lists again may still be growing. */
const SETTLE_MS = 8_000;
const ACTIVITY = ['pointerdown', 'pointermove', 'keydown', 'wheel', 'touchmove', 'input'] as const;
const TYPED_IN = 'textarea, input:not([type="checkbox"]):not([type="radio"]):not([type="button"])';

/**
 * Whether the page may change under the person now. Not while a form is open,
 * the person is typing in a box, a list is open to pick from, or they touched
 * anything in the last moments. A picker counts until something is picked,
 * they leave it, or a while after they last touched it: the browser keeps the
 * focus on it long after.
 */
function useFree(page: RefObject<HTMLElement | null>): () => boolean {
  const active = useRef(false);
  const typing = useRef(false);
  const picking = useRef<Element | null>(null);
  useEffect(() => {
    const root = page.current;
    if (!root) return undefined;
    let timer: number | undefined;
    let typingTimer: number | undefined;
    let pickingTimer: number | undefined;
    const touched = () => {
      active.current = true;
      typing.current = true;
      window.clearTimeout(timer);
      window.clearTimeout(typingTimer);
      timer = window.setTimeout(() => { active.current = false; }, IDLE_MS);
      typingTimer = window.setTimeout(() => { typing.current = false; }, TYPING_MS);
    };
    const pick = (event: Event) => {
      if (!(event.target instanceof HTMLSelectElement)) return;
      picking.current = event.target;
      window.clearTimeout(pickingTimer);
      pickingTimer = window.setTimeout(() => { picking.current = null; }, PICKING_MS);
    };
    const picked = (event: Event) => { if (event.target === picking.current) picking.current = null; };
    ACTIVITY.forEach((name) => window.addEventListener(name, touched, { capture: true, passive: true }));
    const stopListening = onAppScroll(root, touched);
    ['focusin', 'pointerdown', 'keydown'].forEach((name) => root.addEventListener(name, pick));
    ['change', 'focusout'].forEach((name) => root.addEventListener(name, picked));
    return () => {
      window.clearTimeout(timer);
      window.clearTimeout(typingTimer);
      window.clearTimeout(pickingTimer);
      ACTIVITY.forEach((name) => window.removeEventListener(name, touched, true));
      stopListening();
      ['focusin', 'pointerdown', 'keydown'].forEach((name) => root.removeEventListener(name, pick));
      ['change', 'focusout'].forEach((name) => root.removeEventListener(name, picked));
    };
  }, [page]);

  return useCallback(() => {
    if (document.visibilityState !== 'visible' || active.current) return false;
    if (picking.current?.isConnected) return false;
    if (typing.current && document.activeElement?.matches(TYPED_IN)) return false;
    return !document.querySelector('[role="dialog"], [role="alertdialog"], button[aria-busy="true"]');
  }, []);
}

interface Place { element: HTMLElement; top: number }

/**
 * Where what the person is looking at is: what has the focus, or else the
 * topmost things in view. At the top of the page with nothing in focus, that
 * is the next step, which stays where it is by itself.
 */
function whereItIs(page: HTMLElement): Place[] {
  const inView = (element: HTMLElement) => {
    const { top, height } = element.getBoundingClientRect();
    return height > 0 && top >= 0 && top < window.innerHeight ? [{ element, top }] : [];
  };
  const focused = document.activeElement instanceof HTMLElement && page.contains(document.activeElement) ? inView(document.activeElement) : [];
  if (appScroller(page).scrollTop <= 0) return focused;
  const rest = Array.from(page.querySelectorAll<HTMLElement>('[data-return-card], [data-return-card] :is(h2, h3, li, dt)')).flatMap(inView);
  return [...focused, ...rest.sort((a, b) => a.top - b.top)];
}

/** Puts it back where it was, and holds it there while the cards above settle, until the person does something. */
function holdPlace(page: HTMLElement, places: Place[]): () => void {
  const scroller = appScroller(page);
  const anchoring = scroller.style.overflowAnchor;
  scroller.style.overflowAnchor = 'none';
  const line = () => {
    const place = places.find(({ element }) => element.isConnected && element.getBoundingClientRect().height > 0);
    if (!place) return;
    const moved = place.element.getBoundingClientRect().top - place.top;
    if (Math.abs(moved) >= 1) scroller.scrollTop += moved;
  };
  line();
  const observer = typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(line);
  const stop = () => {
    observer?.disconnect();
    scroller.style.overflowAnchor = anchoring;
    window.clearTimeout(timer);
    STOPS.forEach((name) => window.removeEventListener(name, stop, true));
  };
  const STOPS = ['wheel', 'touchstart', 'pointerdown', 'keydown'] as const;
  const timer = window.setTimeout(stop, SETTLE_MS);
  STOPS.forEach((name) => window.addEventListener(name, stop, { capture: true, passive: true }));
  [page, ...page.querySelectorAll('[data-return-card]')].forEach((element) => observer?.observe(element));
  return stop;
}

/**
 * Keeps an open return current: what somebody else did, a paper the client
 * just sent, or an email to the client that went out, shows by itself. While
 * nobody changed anything it asks one small question a minute (two while an
 * email waits to go), only in a tab somebody can see. What did change waits
 * until the person isn't typing, choosing, saving or in a form, and then shows
 * without moving what they're looking at or taking the focus.
 */
export function useLiveReturn({ page, taxReturn, record, onChanged }: {
  page: RefObject<HTMLElement | null>;
  taxReturn: TaxReturnDetail;
  record: TaxReturnRecordState;
  /** Something newer is about to show. */
  onChanged: (next: TaxReturnDetail) => void;
}): { outOfDate: boolean; tryAgain: () => void } {
  const { changesHere, refreshed, reached, forget, reload } = record;
  const free = useFree(page);
  const [outOfDate, setOutOfDate] = useState(false);
  const places = useRef<Place[] | null>(null);
  const release = useRef<() => void>(undefined);
  const shown = useRef(taxReturn);
  const before = useRef(0);
  useLayoutEffect(() => {
    shown.current = taxReturn;
    const kept = places.current;
    places.current = null;
    if (!kept?.length || !page.current) return;
    release.current?.();
    release.current = holdPlace(page.current, kept);
  }, [taxReturn, page]);
  useEffect(() => () => release.current?.(), []);

  const untilFree = (signal: AbortSignal) => new Promise<void>((resolve) => {
    const look = () => { if (signal.aborted || free()) resolve(); else window.setTimeout(look, LOOK_MS); };
    look();
  });

  useLiveRefresh({
    intervalMs: taxReturn.client_email_waiting ? WAITING_EMAIL_REFRESH_MS : RETURN_REFRESH_MS,
    enabled: taxReturn.version !== undefined,
    resetKey: taxReturn.id,
    onRefresh: async (signal) => {
      await untilFree(signal);
      if (signal.aborted || !shown.current.version) return;
      before.current = changesHere();
      const next = await taxPracticeApi.refreshReturn(taxReturn.id, shown.current.version, signal);
      if (signal.aborted) return;
      setOutOfDate(false);
      reached();
      if (!next) return;
      await untilFree(signal);
      // Something saved here in the meantime is newer than this answer. The next one has both.
      if (signal.aborted || changesHere() !== before.current || !page.current) return;
      places.current = whereItIs(page.current);
      onChanged(next);
      refreshed(next);
    },
    onError: (error) => {
      // What's shown may no longer be theirs to see.
      if (error instanceof ApiError && [401, 403, 404].includes(error.status)) forget();
      // Something saved or loaded here since it was asked is newer than this failure.
      else if (changesHere() === before.current) setOutOfDate(true);
    },
  });

  // Asked for by hand it loads the whole return, which says so itself if that fails too.
  const tryAgain = useCallback(() => { setOutOfDate(false); reload(); }, [reload]);
  return { outOfDate, tryAgain };
}

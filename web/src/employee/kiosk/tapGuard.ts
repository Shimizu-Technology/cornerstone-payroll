// Tap safety for every time clock screen (kiosk spec 4.22, 5 "Touch handling", 9).
//
// 1. Taps count on release: a press activates when the finger lifts inside the
//    control's box plus 12 px, however far it slid. A finger that lifts outside
//    gets a dashed "missed" outline for 250 ms, so no tap is dropped silently.
// 2. The forward lock: for 1 s after a screen change, buttons marked
//    data-lock="fwd" ignore taps and show a fill; when the lock ends (on an exact
//    timer) a 600 ms ready ring says they work. No aria-disabled is set.
// 3. The landing guard: for 2 s after a screen change, a press within 48 px of
//    the tap that caused it is dropped (Cancel excepted), and every press near
//    that spot, dropped or on empty space, moves the end to 2 s later.
//
// One document-level listener set serves every screen, so a screen only marks
// its controls: data-lock="fwd" on forward buttons, data-guard="off" on Cancel.
// Keyboard and assistive-technology activation still arrive as `click`; they
// wait for the lock like a tap but have no position, so the guard never sees them.

import { createContext, useCallback, useContext, useEffect, useLayoutEffect, useState } from 'react';
import { monotonicNow } from './timers';

export const INPUT_LOCK_MS = 1_000;
export const READY_CUE_MS = 600;
export const LANDING_GUARD_MS = 2_000;
export const LANDING_GUARD_PX = 48;
export const PRESS_SLOP_PX = 12;
export const FLASH_MS = 250;
/** A native click this soon after a pointer event is that press's echo, already handled on release. */
export const CLICK_ECHO_MS = 800;
/** The tap that caused a screen change counts only if it landed this recently (prototype, revision 5). */
export const CAUSE_WINDOW_MS = 1_500;

export type GuardPhase = 'locked' | 'ready' | 'open';
export type Point = { x: number; y: number };
export type Rect = { left: number; top: number; right: number; bottom: number };

/** The flash classes a dropped press shows (tokens.css). */
export const FLASH = { absorbed: 'k-absorbed', echoed: 'k-echoed', slid: 'k-slid', pressed: 'k-pressed' } as const;

export function distance(a: Point, b: Point): number {
  return Math.hypot(a.x - b.x, a.y - b.y);
}

/** Inside the box plus the slop on every side. */
export function insideWithSlop(point: Point, rect: Rect, slop = PRESS_SLOP_PX): boolean {
  return point.x >= rect.left - slop && point.x <= rect.right + slop && point.y >= rect.top - slop && point.y <= rect.bottom + slop;
}

export type Verdict = 'ok' | 'locked' | 'guarded';

/**
 * The timing rules on their own, with no DOM: every method takes the monotonic
 * time, so tests drive it directly.
 */
export class TapGuard {
  screenChangedAt = Number.NEGATIVE_INFINITY;
  guardPoint: Point | null = null;
  guardUntil = Number.NEGATIVE_INFINITY;
  private lastTap: (Point & { at: number }) | null = null;

  /** A new screen, a page change, or the Still-here dialog opening or closing. */
  screenChanged(now: number): void {
    this.screenChangedAt = now;
    const cause = this.lastTap;
    if (cause && now - cause.at < CAUSE_WINDOW_MS) {
      this.guardPoint = { x: cause.x, y: cause.y };
      this.guardUntil = now + LANDING_GUARD_MS;
    } else {
      // A timer, a server answer or a test jump isn't a tap: no guard point.
      this.guardPoint = null;
      this.guardUntil = Number.NEGATIVE_INFINITY;
    }
  }

  isLocked(now: number): boolean {
    return now - this.screenChangedAt < INPUT_LOCK_MS;
  }

  guardActive(now: number): boolean {
    return this.guardPoint !== null && now < this.guardUntil;
  }

  /**
   * A finger went down. Returns true when the landing guard drops it. A press
   * near the guard point restarts the 2 s whether it's dropped or not, so a
   * train of taps never walks through; Cancel (exempt) still restarts it.
   */
  pressDown(point: Point, now: number, exempt: boolean): boolean {
    if (!this.guardActive(now) || !this.guardPoint) return false;
    if (distance(point, this.guardPoint) >= LANDING_GUARD_PX) return false;
    this.guardUntil = now + LANDING_GUARD_MS;
    return !exempt;
  }

  /** Whether a release (or a keyboard click, with no point) may activate this control now. */
  verdict(control: { forward: boolean; exempt: boolean }, now: number): Verdict {
    if (control.exempt) return 'ok';
    if (control.forward && this.isLocked(now)) return 'locked';
    return 'ok';
  }

  /** A pointer tap activated a control: it's the cause of whatever screen comes next. */
  activated(point: Point | null, now: number): void {
    if (point) this.lastTap = { x: point.x, y: point.y, at: now };
  }
}

const CONTROL_SELECTOR = 'button, summary';
const SCOPE_SELECTOR = '.kiosk';

function controlFor(target: EventTarget | null): HTMLElement | null {
  if (!(target instanceof Element)) return null;
  const control = target.closest<HTMLElement>(CONTROL_SELECTOR);
  if (!control || !control.closest(SCOPE_SELECTOR)) return null;
  return control;
}

function inScope(target: EventTarget | null): boolean {
  return target instanceof Element && target.closest(SCOPE_SELECTOR) !== null;
}

function isDisabled(el: HTMLElement): boolean {
  return (el as HTMLButtonElement).disabled === true;
}

function traitsOf(el: HTMLElement): { forward: boolean; exempt: boolean } {
  return { forward: el.dataset.lock === 'fwd', exempt: el.dataset.guard === 'off' };
}

function flash(el: HTMLElement, cls: string): void {
  el.classList.add(cls);
  window.setTimeout(() => el.classList.remove(cls), FLASH_MS);
}

/**
 * Wires a TapGuard to the document, in the capture phase so it runs before
 * React's own listeners. Returns a function that removes every listener.
 */
export function attachTapGuard(doc: Document, guard: TapGuard, now: () => number = monotonicNow): () => void {
  let press: { el: HTMLElement; start: Point; pointerId: number; dropped: boolean; screenChangedAt: number } | null = null;
  let lastPointerAt = Number.NEGATIVE_INFINITY;
  let allowed: HTMLElement | null = null;

  const release = () => {
    if (press) press.el.classList.remove(FLASH.pressed);
    press = null;
  };

  const onPointerDown = (event: PointerEvent) => {
    if (!inScope(event.target)) return;
    // A second finger or a resting palm isn't a tap, and neither is a right or middle mouse button.
    if (!event.isPrimary) return;
    if (event.pointerType === 'mouse' && event.button > 0) return;
    // A new primary press ends any earlier one whose release never arrived, so k-pressed can't stick.
    release();
    const at = now();
    lastPointerAt = at;
    const point = { x: event.clientX, y: event.clientY };
    const el = controlFor(event.target);
    const exempt = el ? traitsOf(el).exempt : false;
    // Empty space near the guard point restarts it too (4.22 §2).
    const dropped = guard.pressDown(point, at, exempt);
    if (!el || isDisabled(el)) {
      press = null;
      return;
    }
    press = { el, start: point, pointerId: event.pointerId, dropped, screenChangedAt: guard.screenChangedAt };
    if (dropped) {
      flash(el, FLASH.echoed);
      return;
    }
    el.classList.add(FLASH.pressed);
  };

  const onPointerUp = (event: PointerEvent) => {
    if (!press || event.pointerId !== press.pointerId) return;
    const at = now();
    lastPointerAt = at;
    const current = press;
    release();
    if (current.dropped) return;
    const { el } = current;
    // The screen changed under the finger (even if React reused this node): nothing to activate.
    if (!el.isConnected || isDisabled(el) || guard.screenChangedAt !== current.screenChangedAt) return;
    if (!insideWithSlop({ x: event.clientX, y: event.clientY }, el.getBoundingClientRect())) {
      flash(el, FLASH.slid);
      return;
    }
    if (guard.verdict(traitsOf(el), at) === 'locked') {
      flash(el, FLASH.absorbed);
      return;
    }
    // The lift is where the finger was when the screen changed, so it's the spot the landing guard protects.
    guard.activated({ x: event.clientX, y: event.clientY }, at);
    allowed = el;
    try {
      el.click();
    } finally {
      allowed = null;
    }
  };

  // A pointercancel (the browser started a scroll) activates nothing.
  const onPointerCancel = (event: PointerEvent) => {
    if (press && event.pointerId === press.pointerId) release();
  };

  const onClick = (event: MouseEvent) => {
    const el = controlFor(event.target);
    if (!el) return;
    if (allowed === el) return;
    const at = now();
    const block = () => {
      event.preventDefault();
      event.stopImmediatePropagation();
    };
    // The browser's own click after a press we already handled on release (or dropped).
    if (event.detail > 0 && at - lastPointerAt < CLICK_ECHO_MS) {
      block();
      return;
    }
    // Keyboard, assistive technology or a test: no position, so only the lock applies.
    if (!isDisabled(el) && guard.verdict(traitsOf(el), at) === 'locked') {
      block();
      flash(el, FLASH.absorbed);
    }
  };

  doc.addEventListener('pointerdown', onPointerDown, true);
  doc.addEventListener('pointerup', onPointerUp, true);
  doc.addEventListener('pointercancel', onPointerCancel, true);
  doc.addEventListener('click', onClick, true);
  return () => {
    release();
    doc.removeEventListener('pointerdown', onPointerDown, true);
    doc.removeEventListener('pointerup', onPointerUp, true);
    doc.removeEventListener('pointercancel', onPointerCancel, true);
    doc.removeEventListener('click', onClick, true);
  };
}

export interface TapGuardHandle {
  phase: GuardPhase;
  /** For keys that mean a forward button (Enter): they wait for the lock like a tap. */
  isLocked: () => boolean;
  /** A step inside one screen that replaces its controls (the "I stopped earlier" picker): lock and guard again. */
  rearm: () => void;
}

export const TapGuardContext = createContext<TapGuardHandle>({ phase: 'open', isLocked: () => false, rearm: () => {} });

export function useTapGuardHandle(): TapGuardHandle {
  return useContext(TapGuardContext);
}

/**
 * One TapGuard for the whole time clock. `screenKey` changes on every screen
 * change, page change, and when the Still-here dialog opens or closes.
 */
export function useTapGuard(screenKey: string): TapGuardHandle {
  const [guard] = useState(() => new TapGuard());
  const [phase, setPhase] = useState<GuardPhase>('locked');
  const [rearmSeq, setRearmSeq] = useState(0);

  useEffect(() => attachTapGuard(document, guard), [guard]);

  useLayoutEffect(() => {
    guard.screenChanged(monotonicNow());
    setPhase('locked');
    // The lock ends on an exact timer, not the next tick (R3-N3), then the ready ring shows.
    const ready = window.setTimeout(() => setPhase('ready'), INPUT_LOCK_MS);
    const open = window.setTimeout(() => setPhase('open'), INPUT_LOCK_MS + READY_CUE_MS);
    return () => {
      window.clearTimeout(ready);
      window.clearTimeout(open);
    };
  }, [guard, screenKey, rearmSeq]);

  const isLocked = useCallback(() => guard.isLocked(monotonicNow()), [guard]);
  const rearm = useCallback(() => setRearmSeq((n) => n + 1), []);
  return { phase, isLocked, rearm };
}

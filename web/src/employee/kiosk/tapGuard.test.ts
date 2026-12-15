// @vitest-environment jsdom
import { act, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  attachTapGuard,
  CLICK_ECHO_MS,
  FLASH,
  FLASH_MS,
  INPUT_LOCK_MS,
  insideWithSlop,
  LANDING_GUARD_MS,
  LANDING_GUARD_PX,
  PRESS_SLOP_PX,
  READY_CUE_MS,
  TapGuard,
  useTapGuard,
} from './tapGuard';

describe('TapGuard timing (4.22, 11.1)', () => {
  it('locks forward controls for exactly 1 s after a screen change; never Cancel, Back, Exit, This isn\'t me or a digit', () => {
    const guard = new TapGuard();
    guard.screenChanged(10_000);
    const forward = { forward: true, exempt: false };
    for (const at of [100, 200, 500, 900, 999]) expect(guard.verdict(forward, 10_000 + at)).toBe('locked');
    expect(guard.verdict(forward, 10_000 + INPUT_LOCK_MS)).toBe('ok');
    // Every control without data-lock="fwd" goes through at once, and Cancel opts out of everything.
    for (const at of [100, 200, 500, 900]) {
      expect(guard.verdict({ forward: false, exempt: false }, 10_000 + at)).toBe('ok');
      expect(guard.verdict({ forward: true, exempt: true }, 10_000 + at)).toBe('ok');
    }
  });

  it('drops a press within 48 px of the tap that changed the screen for 2 s, and every press near it restarts the 2 s', () => {
    const guard = new TapGuard();
    guard.activated({ x: 300, y: 400 }, 1_000);
    guard.screenChanged(1_100);
    expect(guard.guardUntil).toBe(1_100 + LANDING_GUARD_MS);
    // 47 px away at 1.9 s: dropped, and the end moves to 2 s after it.
    expect(guard.pressDown({ x: 347, y: 400 }, 3_000, false)).toBe(true);
    expect(guard.guardUntil).toBe(3_000 + LANDING_GUARD_MS);
    // A train of taps never walks through: 1.5 s later it's still dropped.
    expect(guard.pressDown({ x: 300, y: 410 }, 4_500, false)).toBe(true);
    // 49 px away goes through at once.
    expect(guard.pressDown({ x: 300 + LANDING_GUARD_PX + 1, y: 400 }, 4_600, false)).toBe(false);
    // Past the guard's end, the same spot works.
    expect(guard.pressDown({ x: 300, y: 400 }, 4_500 + LANDING_GUARD_MS, false)).toBe(false);
  });

  it('never drops Cancel, but a press on Cancel still restarts the guard', () => {
    const guard = new TapGuard();
    guard.activated({ x: 100, y: 100 }, 0);
    guard.screenChanged(50);
    expect(guard.pressDown({ x: 100, y: 100 }, 300, true)).toBe(false);
    expect(guard.guardUntil).toBe(300 + LANDING_GUARD_MS);
  });

  it('a timer, a server answer or a test jump sets no guard point', () => {
    const guard = new TapGuard();
    guard.screenChanged(5_000);
    expect(guard.guardActive(5_100)).toBe(false);
    // A tap from long ago isn't the cause of this change either.
    guard.activated({ x: 10, y: 10 }, 0);
    guard.screenChanged(9_000);
    expect(guard.guardActive(9_100)).toBe(false);
    expect(guard.pressDown({ x: 10, y: 10 }, 9_100, false)).toBe(false);
  });

  it('counts a release inside the box plus 12 px, and nothing past it', () => {
    const rect = { left: 100, top: 100, right: 200, bottom: 160 };
    expect(insideWithSlop({ x: 100 - PRESS_SLOP_PX, y: 130 }, rect)).toBe(true);
    expect(insideWithSlop({ x: 200 + PRESS_SLOP_PX, y: 160 + PRESS_SLOP_PX }, rect)).toBe(true);
    expect(insideWithSlop({ x: 200 + PRESS_SLOP_PX + 1, y: 130 }, rect)).toBe(false);
    expect(insideWithSlop({ x: 150, y: 100 - PRESS_SLOP_PX - 1 }, rect)).toBe(false);
  });
});

describe('attachTapGuard on the document (4.22 §5, 9)', () => {
  let now = 0;
  let guard: TapGuard;
  let detach: () => void;
  let root: HTMLDivElement;

  function button(label: string, attrs: Record<string, string> = {}, rect = { left: 100, top: 100, right: 300, bottom: 188 }) {
    const el = document.createElement('button');
    el.type = 'button';
    el.textContent = label;
    for (const [key, value] of Object.entries(attrs)) el.setAttribute(key, value);
    el.getBoundingClientRect = () => ({ ...rect, width: rect.right - rect.left, height: rect.bottom - rect.top, x: rect.left, y: rect.top, toJSON: () => ({}) });
    const onClick = vi.fn();
    el.addEventListener('click', onClick);
    root.appendChild(el);
    return { el, onClick };
  }

  function press(el: Element, down: { x: number; y: number }, up: { x: number; y: number } = down, holdMs = 80) {
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: down.x, clientY: down.y, pointerId: 1, isPrimary: true }));
    now += holdMs;
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: up.x, clientY: up.y, pointerId: 1, isPrimary: true }));
    // The browser's own click follows a touch; the guard already handled the press on release.
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
  }

  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    now = 50_000;
    root = document.createElement('div');
    root.className = 'kiosk';
    document.body.appendChild(root);
    guard = new TapGuard();
    detach = attachTapGuard(document, guard, () => now);
  });

  afterEach(() => {
    detach();
    root.remove();
    vi.useRealTimers();
  });

  it('activates on release inside the box, however far the finger slid on the way (40 px)', () => {
    const { el, onClick } = button('Line cook');
    guard.screenChanged(now - 5_000);
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    expect(el.classList.contains(FLASH.pressed)).toBe(true);
    el.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, clientX: 190, clientY: 140, pointerId: 1, isPrimary: true }));
    now += 120;
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 190, clientY: 140, pointerId: 1, isPrimary: true }));
    expect(onClick).toHaveBeenCalledTimes(1);
    expect(el.classList.contains(FLASH.pressed)).toBe(false);
    // The browser's echo click is swallowed: still one activation.
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    expect(onClick).toHaveBeenCalledTimes(1);
  });

  it('a release 12 px outside the box plus slop activates nothing and shows the slid-off cue for 250 ms', () => {
    const { el, onClick } = button('Line cook');
    guard.screenChanged(now - 5_000);
    press(el, { x: 150, y: 120 }, { x: 300 + PRESS_SLOP_PX + 1, y: 120 });
    expect(onClick).not.toHaveBeenCalled();
    expect(el.classList.contains(FLASH.slid)).toBe(true);
    vi.advanceTimersByTime(FLASH_MS);
    expect(el.classList.contains(FLASH.slid)).toBe(false);
  });

  it('a pointercancel activates nothing', () => {
    const { el, onClick } = button('Line cook');
    guard.screenChanged(now - 5_000);
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    el.dispatchEvent(new PointerEvent('pointercancel', { bubbles: true, pointerId: 1, isPrimary: true }));
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    expect(onClick).not.toHaveBeenCalled();
  });

  it('absorbs a forward tap in the first second and marks it absorbed; the same tap after 1 s works', () => {
    const { el, onClick } = button('Clock in', { 'data-lock': 'fwd' });
    guard.screenChanged(now);
    press(el, { x: 150, y: 120 });
    expect(onClick).not.toHaveBeenCalled();
    expect(el.classList.contains(FLASH.absorbed)).toBe(true);
    expect(el.hasAttribute('aria-disabled')).toBe(false);
    now += INPUT_LOCK_MS + CLICK_ECHO_MS;
    press(el, { x: 150, y: 120 });
    expect(onClick).toHaveBeenCalledTimes(1);
  });

  it('a keyboard or assistive-technology click waits for the lock like a tap, with no guard point', () => {
    const { el, onClick } = button('Continue', { 'data-lock': 'fwd' });
    guard.screenChanged(now);
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 0 }));
    expect(onClick).not.toHaveBeenCalled();
    now += INPUT_LOCK_MS;
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 0 }));
    expect(onClick).toHaveBeenCalledTimes(1);
  });

  it('the landing guard drops a second tap on whatever appeared under the finger, but never Cancel', () => {
    const first = button('Back to work', { 'data-lock': 'fwd' });
    guard.screenChanged(now - 5_000);
    press(first.el, { x: 150, y: 120 });
    expect(first.onClick).toHaveBeenCalledTimes(1);
    // The screen changes; an answer now sits where the finger was.
    first.el.remove();
    guard.screenChanged(now);
    const answer = button('Yes, completely off duty', { 'data-lock': 'fwd' });
    const cancel = button('Cancel', { 'data-guard': 'off' }, { left: 100, top: 100, right: 300, bottom: 188 });
    for (const gap of [200, 500, 1_000, 1_200, 1_500]) {
      now += gap;
      press(answer.el, { x: 152, y: 122 });
    }
    expect(answer.onClick).not.toHaveBeenCalled();
    expect(answer.el.classList.contains(FLASH.echoed)).toBe(true);
    // Cancel at the same spot always works.
    now += 100;
    press(cancel.el, { x: 152, y: 122 });
    expect(cancel.onClick).toHaveBeenCalledTimes(1);
    // A deliberate tap 49 px away goes through at once (after the lock).
    now += INPUT_LOCK_MS;
    press(answer.el, { x: 152 + LANDING_GUARD_PX + 1, y: 122 });
    expect(answer.onClick).toHaveBeenCalledTimes(1);
  });

  it('ignores a second finger: the first finger\'s tap still counts and nothing is left pressed', () => {
    const { el, onClick } = button('Line cook');
    guard.screenChanged(now - 5_000);
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    // A palm lands: a different pointer, not primary.
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 160, clientY: 130, pointerId: 2, isPrimary: false }));
    expect(el.classList.contains(FLASH.pressed)).toBe(true);
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 160, clientY: 130, pointerId: 2, isPrimary: false }));
    now += 80;
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    expect(onClick).toHaveBeenCalledTimes(1);
    expect(el.classList.contains(FLASH.pressed)).toBe(false);
  });

  it('a new primary press releases an earlier one whose pointerup never came', () => {
    const first = button('Line cook');
    const second = button('Prep', {}, { left: 400, top: 100, right: 600, bottom: 188 });
    guard.screenChanged(now - 5_000);
    first.el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    expect(first.el.classList.contains(FLASH.pressed)).toBe(true);
    second.el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 450, clientY: 120, pointerId: 3, isPrimary: true }));
    expect(first.el.classList.contains(FLASH.pressed)).toBe(false);
    expect(second.el.classList.contains(FLASH.pressed)).toBe(true);
  });

  it('ignores a right or middle mouse button', () => {
    const { el, onClick } = button('Line cook');
    guard.screenChanged(now - 5_000);
    for (const mouseButton of [1, 2]) {
      el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true, pointerType: 'mouse', button: mouseButton }));
      expect(el.classList.contains(FLASH.pressed)).toBe(false);
      el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true, pointerType: 'mouse', button: mouseButton }));
    }
    expect(onClick).not.toHaveBeenCalled();
    // The left button still works.
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true, pointerType: 'mouse', button: 0 }));
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true, pointerType: 'mouse', button: 0 }));
    expect(onClick).toHaveBeenCalledTimes(1);
  });

  it('a screen change under the finger activates nothing, even on a node React reused for the next screen', () => {
    const { el, onClick } = button('Clock in', { 'data-lock': 'fwd' });
    guard.screenChanged(now - 5_000);
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    now += 80;
    // The next screen draws, and the same button node stays in the DOM.
    guard.screenChanged(now);
    now += INPUT_LOCK_MS;
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    expect(onClick).not.toHaveBeenCalled();
    expect(el.classList.contains(FLASH.pressed)).toBe(false);
  });

  it('detaching releases a press that is still down', () => {
    const { el } = button('Line cook');
    guard.screenChanged(now - 5_000);
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 150, clientY: 120, pointerId: 1, isPrimary: true }));
    expect(el.classList.contains(FLASH.pressed)).toBe(true);
    detach();
    expect(el.classList.contains(FLASH.pressed)).toBe(false);
    detach = attachTapGuard(document, guard, () => now);
  });

  it('the landing guard uses the lift point of the tap that caused the screen change', () => {
    const { el } = button('Back to work', { 'data-lock': 'fwd' });
    guard.screenChanged(now - 5_000);
    press(el, { x: 110, y: 110 }, { x: 190, y: 150 });
    guard.screenChanged(now);
    expect(guard.guardPoint).toEqual({ x: 190, y: 150 });
  });

  it('ignores controls outside the time clock', () => {
    const outside = document.createElement('button');
    const onClick = vi.fn();
    outside.addEventListener('click', onClick);
    document.body.appendChild(outside);
    guard.screenChanged(now);
    outside.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 0 }));
    expect(onClick).toHaveBeenCalledTimes(1);
    outside.remove();
  });
});

describe('useTapGuard: the fill, then the ready ring (4.22 §3)', () => {
  afterEach(() => vi.useRealTimers());

  it('is locked for exactly 1 s after each screen change, then ready for 600 ms, then open', () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'performance'] });
    const { result, rerender } = renderHook(({ key }) => useTapGuard(key), { initialProps: { key: 'a' } });
    expect(result.current.phase).toBe('locked');
    expect(result.current.isLocked()).toBe(true);
    act(() => { vi.advanceTimersByTime(INPUT_LOCK_MS - 1); });
    expect(result.current.phase).toBe('locked');
    act(() => { vi.advanceTimersByTime(1); });
    expect(result.current.phase).toBe('ready');
    expect(result.current.isLocked()).toBe(false);
    act(() => { vi.advanceTimersByTime(READY_CUE_MS - 1); });
    expect(result.current.phase).toBe('ready');
    act(() => { vi.advanceTimersByTime(1); });
    expect(result.current.phase).toBe('open');
    // A page change or the Still-here dialog opening is a screen change too.
    rerender({ key: 'b' });
    expect(result.current.phase).toBe('locked');
    expect(result.current.isLocked()).toBe(true);
  });
});

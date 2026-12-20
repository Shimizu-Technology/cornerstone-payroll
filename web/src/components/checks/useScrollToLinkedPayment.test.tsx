// @vitest-environment jsdom
import { cleanup, render } from '@testing-library/react';
import { StrictMode, useRef } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { SETTLE_MS, useScrollToLinkedPayment } from './useScrollToLinkedPayment';

let resized: (() => void) | undefined;
let observers = 0;
const scroll = vi.fn();

beforeEach(() => {
  vi.useFakeTimers();
  scroll.mockReset();
  observers = 0;
  Element.prototype.scrollIntoView = scroll;
  vi.stubGlobal('ResizeObserver', class {
    constructor(callback: () => void) { resized = callback; }
    observe() { observers += 1; }
    disconnect() { resized = undefined; }
  });
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

function Page({ paymentId, ready }: { paymentId: number | null; ready: boolean }) {
  const page = useRef<HTMLDivElement>(null);
  const target = useRef<HTMLDivElement>(null);
  useScrollToLinkedPayment(target, page, paymentId, ready);
  return <div ref={page}><div ref={target}>Linked payment</div></div>;
}

it('waits for the payment to load, then lands on it once', () => {
  const view = render(<Page paymentId={32} ready={false} />);
  expect(scroll).not.toHaveBeenCalled();
  view.rerender(<Page paymentId={32} ready />);
  expect(scroll).toHaveBeenCalledTimes(1);
  view.rerender(<Page paymentId={32} ready={false} />);
  view.rerender(<Page paymentId={32} ready />);
  expect(scroll).toHaveBeenCalledTimes(1);
  // A different linked payment lands again.
  view.rerender(<Page paymentId={33} ready />);
  expect(scroll).toHaveBeenCalledTimes(2);
});

it('keeps the payment in view while the panels above load, until the person scrolls', () => {
  render(<Page paymentId={32} ready />);
  resized?.();
  expect(scroll).toHaveBeenCalledTimes(2);
  window.dispatchEvent(new Event('wheel'));
  expect(resized).toBeUndefined();
});

it('stops following the page once it has settled', () => {
  render(<Page paymentId={32} ready />);
  vi.advanceTimersByTime(SETTLE_MS);
  expect(resized).toBeUndefined();
  expect(scroll).toHaveBeenCalledTimes(1);
});

it('keeps following the page through a StrictMode remount, then stops when the time is up', () => {
  render(<StrictMode><Page paymentId={32} ready /></StrictMode>);
  expect(scroll).toHaveBeenCalledTimes(1);
  expect(observers).toBe(2);
  expect(resized).toBeDefined();
  vi.advanceTimersByTime(SETTLE_MS);
  expect(resized).toBeUndefined();
});

it('resumes only for the time left after being briefly not ready, and never after the person scrolls', () => {
  const view = render(<Page paymentId={32} ready />);
  vi.advanceTimersByTime(SETTLE_MS / 2);
  view.rerender(<Page paymentId={32} ready={false} />);
  expect(resized).toBeUndefined();
  view.rerender(<Page paymentId={32} ready />);
  expect(resized).toBeDefined();
  vi.advanceTimersByTime(SETTLE_MS / 2);
  expect(resized).toBeUndefined();

  view.rerender(<Page paymentId={33} ready />);
  window.dispatchEvent(new Event('pointerdown'));
  view.rerender(<Page paymentId={33} ready={false} />);
  view.rerender(<Page paymentId={33} ready />);
  expect(resized).toBeUndefined();
  expect(scroll).toHaveBeenCalledTimes(2);
});

it('lands again on an earlier link after a link that never loaded', () => {
  const view = render(<Page paymentId={31} ready />);
  view.rerender(<Page paymentId={32} ready={false} />);
  view.rerender(<Page paymentId={31} ready />);
  expect(scroll).toHaveBeenCalledTimes(2);
});

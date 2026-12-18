// @vitest-environment jsdom
import { cleanup, render } from '@testing-library/react';
import { useRef } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { SETTLE_MS, useScrollToLinkedPayment } from './useScrollToLinkedPayment';

let resized: (() => void) | undefined;
const scroll = vi.fn();

beforeEach(() => {
  vi.useFakeTimers();
  scroll.mockReset();
  Element.prototype.scrollIntoView = scroll;
  vi.stubGlobal('ResizeObserver', class {
    constructor(callback: () => void) { resized = callback; }
    observe() {}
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

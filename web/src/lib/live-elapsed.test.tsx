// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { LiveDuration } from '@/components/timekeeping/LiveDuration';
import { monotonicNowMs, msUntilNextBoundary, useLiveSeconds } from './live-elapsed';

function setVisibility(state: 'visible' | 'hidden') {
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => state });
  document.dispatchEvent(new Event('visibilitychange'));
}

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date', 'performance'] });
  setVisibility('visible');
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  setVisibility('visible');
});

const text = () => screen.getByTestId('live').textContent;

describe('msUntilNextBoundary', () => {
  it('waits until just past the next whole minute or second', () => {
    expect(msUntilNextBoundary(125, 'minute')).toBe(55_050);
    expect(msUntilNextBoundary(120, 'minute')).toBe(60_050);
    expect(msUntilNextBoundary(1.25, 'second')).toBe(800);
  });

  it('never returns NaN for a reading that is not a number', () => {
    expect(msUntilNextBoundary(Number.NaN, 'minute')).toBe(60_000);
    expect(msUntilNextBoundary(Number.POSITIVE_INFINITY, 'second')).toBe(1_000);
  });
});

describe('LiveDuration', () => {
  it('counts up from the server reading and turns over right at the minute', () => {
    // 3h 11m 50s as of now: 10 seconds to the next minute.
    render(<LiveDuration seconds={11_510} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    expect(text()).toBe('3h 11m');
    act(() => { vi.advanceTimersByTime(9_000); });
    expect(text()).toBe('3h 11m');
    act(() => { vi.advanceTimersByTime(1_100); });
    expect(text()).toBe('3h 12m');
    act(() => { vi.advanceTimersByTime(120_000); });
    expect(text()).toBe('3h 14m');
  });

  it('rebases on a new poll without stepping backwards, but shows a real correction at once', () => {
    const start = monotonicNowMs();
    const { rerender } = render(<LiveDuration seconds={11_510} baseAtMs={start} identity="a" testId="live" />);
    act(() => { vi.advanceTimersByTime(15_000); });
    expect(text()).toBe('3h 12m');
    // The next poll arrives a little behind (request latency): the shown minute holds.
    rerender(<LiveDuration seconds={11_515} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    expect(text()).toBe('3h 12m');
    act(() => { vi.advanceTimersByTime(60_000); });
    expect(text()).toBe('3h 12m');
    act(() => { vi.advanceTimersByTime(5_100); });
    expect(text()).toBe('3h 13m');
    // A manager moved the clock-in later: an hour less shows straight away.
    rerender(<LiveDuration seconds={7_980} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    expect(text()).toBe('2h 13m');
  });

  it('shows a one-minute correction on the next poll', () => {
    const { rerender } = render(<LiveDuration seconds={11_530} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    expect(text()).toBe('3h 12m');
    // A manager moved the clock-in a minute later: 60 seconds less, beyond request latency.
    rerender(<LiveDuration seconds={11_470} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    expect(text()).toBe('3h 11m');
  });

  it('shows a correction at once while held still (worked time during a lunch)', () => {
    const { rerender } = render(<LiveDuration seconds={7_230} baseAtMs={monotonicNowMs()} identity="a" running={false} testId="live" />);
    expect(text()).toBe('2h');
    rerender(<LiveDuration seconds={7_195} baseAtMs={monotonicNowMs()} identity="a" running={false} testId="live" />);
    expect(text()).toBe('1h 59m');
  });

  it('starts afresh when the start time behind it changes', () => {
    const { rerender } = render(<LiveDuration seconds={11_530} baseAtMs={monotonicNowMs()} identity="501:in:06:48" testId="live" />);
    rerender(<LiveDuration seconds={11_525} baseAtMs={monotonicNowMs()} identity="501:in:06:49" testId="live" />);
    act(() => { vi.advanceTimersByTime(1_000); });
    expect(text()).toBe('3h 12m');
    rerender(<LiveDuration seconds={11_515} baseAtMs={monotonicNowMs()} identity="501:in:06:49:10" testId="live" />);
    expect(text()).toBe('3h 11m');
  });

  it('moves the next turnover when a poll says the shift is further along', () => {
    const { rerender } = render(<LiveDuration seconds={11_525} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    // The server is 15 seconds ahead of the last reading: the minute turns 15 seconds sooner.
    rerender(<LiveDuration seconds={11_540} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    act(() => { vi.advanceTimersByTime(40_100); });
    expect(text()).toBe('3h 13m');
  });

  it('starts afresh when it becomes another duration', () => {
    const { rerender } = render(<LiveDuration seconds={1_200} baseAtMs={monotonicNowMs()} identity="shift:in" testId="live" />);
    expect(text()).toBe('20m');
    rerender(<LiveDuration seconds={30} baseAtMs={monotonicNowMs()} identity="shift:break" testId="live" />);
    expect(text()).toBe('< 1m');
  });

  it('holds still when not running', () => {
    render(<LiveDuration seconds={1_200} baseAtMs={monotonicNowMs()} identity="a" running={false} testId="live" />);
    act(() => { vi.advanceTimersByTime(300_000); });
    expect(text()).toBe('20m');
    expect(vi.getTimerCount()).toBe(0);
  });

  it('can tick each second', () => {
    render(<LiveDuration seconds={0} baseAtMs={monotonicNowMs()} identity="a" resolution="second" format={(s) => `${Math.floor(s)}s`} testId="live" />);
    act(() => { vi.advanceTimersByTime(3_100); });
    expect(text()).toBe('3s');
  });

  it('is not a live region, so a screen reader is never interrupted by the count', () => {
    render(<LiveDuration seconds={60} baseAtMs={monotonicNowMs()} identity="a" testId="live" />);
    expect(screen.getByTestId('live').closest('[aria-live]')).toBeNull();
  });
});

describe('useLiveSeconds', () => {
  function Probe({ read }: { read: () => number | null }) {
    const renders = (Probe as unknown as { count: number });
    renders.count = (renders.count ?? 0) + 1;
    const value = useLiveSeconds(read);
    return <span data-testid="live">{value === null ? 'none' : Math.floor(value / 60)}</span>;
  }

  it('stops while the tab is hidden and catches up the moment it is visible', () => {
    const start = monotonicNowMs();
    render(<Probe read={() => (monotonicNowMs() - start) / 1000} />);
    expect(text()).toBe('0');
    act(() => { setVisibility('hidden'); });
    expect(vi.getTimerCount()).toBe(0);
    act(() => { vi.advanceTimersByTime(600_000); });
    expect(text()).toBe('0');
    act(() => { setVisibility('visible'); });
    expect(text()).toBe('10');
    expect(vi.getTimerCount()).toBe(1);
  });

  it('re-renders once a minute, not every second', () => {
    const start = monotonicNowMs();
    (Probe as unknown as { count: number }).count = 0;
    render(<Probe read={() => (monotonicNowMs() - start) / 1000} />);
    act(() => { vi.advanceTimersByTime(180_000); });
    expect((Probe as unknown as { count: number }).count).toBeLessThanOrEqual(4);
    expect(text()).toBe('3');
  });

  it('sets no timer when nothing is running', () => {
    render(<Probe read={() => null} />);
    expect(text()).toBe('none');
    expect(vi.getTimerCount()).toBe(0);
  });
});

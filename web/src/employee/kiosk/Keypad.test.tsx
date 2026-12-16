// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { Keypad } from './Keypad';
import { PinDots, REVEAL_MS } from './PinDots';

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

function renderKeypad(disabled = false) {
  const handlers = { onDigit: vi.fn(), onDelete: vi.fn(), onErase: vi.fn(), onEnter: vi.fn() };
  render(<Keypad disabled={disabled} {...handlers} />);
  return handlers;
}

describe('Keypad', () => {
  it('has the exact accessible names, 1-2-3 on top, and SVG icons only', () => {
    renderKeypad();
    const names = screen.getAllByRole('button').map((b) => b.getAttribute('aria-label'));
    expect(names).toEqual(['1', '2', '3', '4', '5', '6', '7', '8', '9', 'Erase all digits', '0', 'Delete last digit']);
    expect(screen.getByRole('button', { name: 'Erase all digits' }).textContent).toBe(' Erase all');
    expect(screen.getByRole('button', { name: 'Erase all digits' }).querySelector('svg[data-icon="erase"]')).not.toBeNull();
    expect(screen.getByRole('button', { name: 'Delete last digit' }).querySelector('svg[data-icon="del"]')).not.toBeNull();
    // UI-05: no emoji anywhere on the keypad.
    expect(document.body.textContent).not.toMatch(/\p{Extended_Pictographic}/u);
  });

  it('counts the same key twice within 150 ms once, and 200 ms apart twice', () => {
    let now = 1_000;
    vi.spyOn(performance, 'now').mockImplementation(() => now);
    const { onDigit } = renderKeypad();
    fireEvent.click(screen.getByRole('button', { name: '5' }));
    now += 100;
    fireEvent.click(screen.getByRole('button', { name: '5' }));
    expect(onDigit).toHaveBeenCalledTimes(1);
    now += 200;
    fireEvent.click(screen.getByRole('button', { name: '5' }));
    expect(onDigit).toHaveBeenCalledTimes(2);
    now += 10;
    fireEvent.click(screen.getByRole('button', { name: '6' }));
    expect(onDigit.mock.calls.map(([d]) => d)).toEqual(['5', '5', '6']);
  });

  it('takes keyboard digits, Backspace, Escape and Enter', () => {
    let now = 0;
    vi.spyOn(performance, 'now').mockImplementation(() => (now += 500));
    const { onDigit, onDelete, onErase, onEnter } = renderKeypad();
    fireEvent.keyDown(document.body, { key: '7' });
    fireEvent.keyDown(document.body, { key: '0' });
    fireEvent.keyDown(document.body, { key: 'Backspace' });
    fireEvent.keyDown(document.body, { key: 'Escape' });
    fireEvent.keyDown(document.body, { key: 'Enter' });
    fireEvent.keyDown(document.body, { key: 'a' });
    expect(onDigit.mock.calls.map(([d]) => d)).toEqual(['7', '0']);
    expect(onDelete).toHaveBeenCalledTimes(1);
    expect(onErase).toHaveBeenCalledTimes(1);
    expect(onEnter).toHaveBeenCalledTimes(1);
  });

  it('shows a pressed state on touch-down and ignores everything while disabled', () => {
    const { onDigit } = renderKeypad(true);
    const key = screen.getByRole('button', { name: '3' });
    expect((key as HTMLButtonElement).disabled).toBe(true);
    fireEvent.keyDown(document.body, { key: '3' });
    expect(onDigit).not.toHaveBeenCalled();
    cleanup();
    renderKeypad(false);
    const live = screen.getByRole('button', { name: '3' });
    fireEvent.pointerDown(live);
    expect(live.classList.contains('k-pressed')).toBe(true);
    fireEvent.pointerUp(live);
    expect(live.classList.contains('k-pressed')).toBe(false);
  });
});

describe('PinDots', () => {
  it('reveals the newest digit for 400 ms, then masks it', () => {
    vi.useFakeTimers();
    const { rerender, container } = render(<PinDots mode={{ kind: 'pin', length: 6 }} value="" ready={false} shake={0} />);
    rerender(<PinDots mode={{ kind: 'pin', length: 6 }} value="2" ready={false} shake={0} />);
    expect(container.querySelector('[data-dot="reveal"]')?.textContent).toBe('2');
    act(() => { vi.advanceTimersByTime(REVEAL_MS - 1); });
    expect(container.querySelector('[data-dot="reveal"]')).not.toBeNull();
    act(() => { vi.advanceTimersByTime(1); });
    expect(container.querySelector('[data-dot="reveal"]')).toBeNull();
    rerender(<PinDots mode={{ kind: 'pin', length: 6 }} value="24" ready={false} shake={0} />);
    expect(container.querySelector('[data-dot="reveal"]')?.textContent).toBe('4');
    expect(container.querySelectorAll('[data-dot="on"]')).toHaveLength(1);
    expect(container.querySelectorAll('[data-dot="off"]')).toHaveLength(4);
  });

  it('never says or exposes the digits: the live region counts, the dots are hidden', () => {
    const { rerender } = render(<PinDots mode={{ kind: 'pin', length: 6 }} value="246" ready={false} shake={0} />);
    const live = screen.getByRole('status');
    expect(live.getAttribute('aria-live')).toBe('polite');
    expect(live.textContent).toBe('3 of 6 digits entered');
    rerender(<PinDots mode={{ kind: 'pin', length: 6 }} value="246810" ready shake={0} />);
    expect(screen.getByRole('status').textContent).toBe('6 of 6 digits entered. Tap Continue.');
    expect(screen.getByRole('status').textContent).not.toMatch(/[2468]{2}/);
    expect(document.querySelector('[data-kiosk-dots]')?.getAttribute('aria-hidden')).toBe('true');
  });

  it('shakes once per wrong PIN, for 300 ms', () => {
    vi.useFakeTimers();
    const { rerender, container } = render(<PinDots mode={{ kind: 'pin', length: 6 }} value="" ready={false} shake={0} />);
    const dots = () => container.querySelector('[data-kiosk-dots]') as HTMLElement;
    expect(dots().classList.contains('k-shake')).toBe(false);
    rerender(<PinDots mode={{ kind: 'pin', length: 6 }} value="" ready={false} shake={1} />);
    expect(dots().classList.contains('k-shake')).toBe(true);
    act(() => { vi.advanceTimersByTime(300); });
    expect(dots().classList.contains('k-shake')).toBe(false);
  });

  it('shows a worker number plainly and shrinks it past 10 digits', () => {
    const { rerender, container } = render(<PinDots mode={{ kind: 'code' }} value="1042" ready shake={0} />);
    expect(container.querySelector('[data-kiosk-code]')?.textContent).toBe('1042');
    expect(container.querySelector('.k-long')).toBeNull();
    rerender(<PinDots mode={{ kind: 'code' }} value={'1'.repeat(24)} ready shake={0} />);
    expect(container.querySelector('[data-kiosk-code]')?.classList.contains('k-long')).toBe(true);
    expect(screen.getByRole('status').textContent).toBe('24 digits entered');
  });
});

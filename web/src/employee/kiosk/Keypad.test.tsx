// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { Keypad } from './Keypad';
import { PinDots, type PinDotsMode } from './PinDots';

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

  it.each(['3', 'Erase all digits', 'Delete last digit'])('drops the pressed state of %s on up, leave and cancel', (name) => {
    renderKeypad();
    const key = screen.getByRole('button', { name });
    for (const release of [fireEvent.pointerUp, fireEvent.pointerLeave, fireEvent.pointerCancel]) {
      fireEvent.pointerDown(key);
      expect(key.classList.contains('k-pressed')).toBe(true);
      release(key);
      expect(key.classList.contains('k-pressed')).toBe(false);
    }
  });
});

describe('PinDots', () => {
  const MASKED: Array<{ name: string; mode: PinDotsMode; pin: string; of: string; slots: number | null }> = [
    { name: 'fixed length', mode: { kind: 'pin', length: 6 }, pin: '482957', of: '6', slots: 6 },
    { name: '4 to 8 digits', mode: { kind: 'pinRange', min: 4, max: 8 }, pin: '39572957', of: '4 to 8', slots: null },
  ];

  it.each(MASKED)('masks every digit the moment it is typed ($name)', ({ mode, pin, of, slots }) => {
    vi.useFakeTimers();
    const view = (value: string, ready = false) => <PinDots mode={mode} value={value} ready={ready} shake={0} />;
    const { rerender, container } = render(view(''));
    const dots = () => container.querySelector('[data-kiosk-dots]') as HTMLElement;
    const count = (state: string) => container.querySelectorAll(`[data-dot="${state}"]`).length;
    const expectMasked = (entered: number, liveText: string) => {
      expect(count('reveal')).toBe(0);
      expect(count('on')).toBe(entered);
      expect(count('off')).toBe(slots === null ? 0 : slots - entered);
      expect(dots().textContent).toBe('');
      expect(screen.getByRole('status').textContent).toBe(liveText);
    };

    for (let n = 1; n <= pin.length; n += 1) {
      const ready = n === pin.length;
      const liveText = `${n} of ${of} digits entered${ready ? '. Tap Continue.' : ''}`;
      rerender(view(pin.slice(0, n), ready));
      expectMasked(n, liveText);
      // No timer changes what shows, either.
      act(() => { vi.advanceTimersByTime(1_000); });
      expectMasked(n, liveText);
      // The typed digits are nowhere in the markup, attributes included.
      if (n >= 2) expect(container.innerHTML).not.toContain(pin.slice(0, n));
    }

    // Delete takes one dot away at once, and typing again still never shows the digit.
    rerender(view(pin.slice(0, 3)));
    expectMasked(3, `3 of ${of} digits entered`);
    rerender(view(pin.slice(0, 2)));
    expectMasked(2, `2 of ${of} digits entered`);
    rerender(view(pin.slice(0, 3)));
    expectMasked(3, `3 of ${of} digits entered`);

    // Erase all.
    rerender(view(''));
    expect(count('on')).toBe(0);
    expect(count('reveal')).toBe(0);
    expect(count('off')).toBe(slots ?? 0);
    expect(screen.getByRole('status').textContent).toBe(`0 of ${of} digits entered`);
  });

  it('never puts a single typed digit in the dots or the live region', () => {
    // 7, 8 and 9 are in none of the counts the live region may say here.
    for (const mode of [{ kind: 'pin', length: 6 }, { kind: 'pinRange', min: 4, max: 6 }] as PinDotsMode[]) {
      const { rerender, container, unmount } = render(<PinDots mode={mode} value="" ready={false} shake={0} />);
      for (const value of ['7', '78', '789']) {
        rerender(<PinDots mode={mode} value={value} ready={false} shake={0} />);
        expect(container.querySelector('[data-kiosk-dots]')?.textContent).toBe('');
        expect(container.querySelector('[data-kiosk-live]')?.textContent).not.toMatch(/[789]/);
      }
      unmount();
    }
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

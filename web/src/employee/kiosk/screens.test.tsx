// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import type { ComponentProps } from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { IdleScreen } from './IdleScreen';
import { freshEntry, type IdleMessage, type KioskState } from './state';
import { StopScreen } from './StopScreen';

afterEach(cleanup);

const TZ = 'Pacific/Guam';
const SERVER_NOW = Date.parse('2026-12-07T05:46:00+10:00');
const pinOnly = { mode: 'pin_only', pin_length: 6 } as const;

function stopProps(overrides: Partial<ComponentProps<typeof StopScreen>> = {}): ComponentProps<typeof StopScreen> {
  return {
    reason: 'offline',
    requiresManager: false,
    until: null,
    interrupted: null,
    phoneClockAllowed: true,
    siteName: 'Kitchen Main',
    serverNow: SERVER_NOW,
    timeZone: TZ,
    focusSeq: 1,
    onSetup: vi.fn(),
    ...overrides,
  };
}

describe('StopScreen (11.2 #14)', () => {
  it.each([
    ['offline', "This time clock can't reach the internet.", false],
    ['paused', 'Too many wrong PINs were typed here. It opens again at 1:05 PM, or sooner if a manager unlocks it.', false],
    ['expired', "This time clock's setup has ended.", true],
    ['revoked', 'This time clock was turned off in Payroll.', true],
    ['switchedOff', 'Time tracking is turned off for this company.', false],
    ['siteClosed', 'This work site is closed in Payroll.', true],
  ] as const)('%s shows the clock and the worker block first; setup only inside For managers: %s', (reason, reasonLine, setup) => {
    const onSetup = vi.fn();
    render(<StopScreen {...stopProps({ reason, until: '2026-12-07T13:05:00+10:00', onSetup })} />);
    expect(screen.getByRole('main').getAttribute('data-stop-reason')).toBe(reason);
    expect(document.querySelector('[data-kiosk-clock]')?.textContent).toBe('5:46 AM');
    expect(screen.getByText('Monday, December 7')).toBeTruthy();
    const heading = screen.getByRole('heading', { level: 1 });
    expect(heading.textContent).toBe(reason === 'paused' ? 'This time clock is paused' : "You can't clock in or out here right now");
    expect(screen.getByText("Remember this time: 5:46 AM. Tell your manager. They'll add it for you.")).toBeTruthy();
    expect(screen.getByText('You can take a photo of this screen.')).toBeTruthy();
    expect(screen.getByText(reasonLine)).toBeTruthy();

    // Manager steps, and the setup button where it can help, live inside the closed For managers disclosure.
    const details = document.querySelector('details') as HTMLDetailsElement;
    expect(details.open).toBe(false);
    const setupButton = screen.queryByRole('button', { name: 'Set up this time clock', hidden: true });
    if (setup) {
      expect(setupButton).not.toBeNull();
      expect(details.contains(setupButton)).toBe(true);
      fireEvent.click(setupButton as HTMLElement);
      expect(onSetup).toHaveBeenCalled();
    } else {
      expect(setupButton).toBeNull();
    }
    expect(document.body.textContent).not.toMatch(/pairing code\b.*K7M9P/);
  });

  it('the paused screen says the worker cannot clock in or out here, and the hold copy needs a manager', () => {
    render(<StopScreen {...stopProps({ reason: 'paused', until: '2026-12-07T13:05:00+10:00' })} />);
    expect(screen.getByText("You can't clock in or out here right now.")).toBeTruthy();
    cleanup();
    render(<StopScreen {...stopProps({ reason: 'paused', requiresManager: true })} />);
    expect(screen.getByText('Too many wrong PINs were typed here today. It stays paused until a manager unlocks it.')).toBeTruthy();
    expect(screen.getByText('In Payroll, open the company, then Time-clock kiosks › Kitchen Main. Check the alert, then tap Unlock.')).toBeTruthy();
  });

  it("names a manager's Lock all as a lock, never as wrong PINs (AP-2)", () => {
    render(<StopScreen {...stopProps({ reason: 'paused', requiresManager: true, managerLock: true })} />);
    expect(screen.getByRole('heading', { level: 1 }).textContent).toBe('This time clock is locked');
    expect(screen.getByText('A manager locked every time clock. It stays locked until a manager unlocks it.')).toBeTruthy();
    expect(screen.getByText('In Payroll, open the company, then Time-clock kiosks, then Unlock all time clocks.')).toBeTruthy();
    expect(screen.queryByText(/wrong PINs/)).toBeNull();
    expect(screen.getByRole('main').hasAttribute('data-manager-lock')).toBe(true);
  });

  it('offers the phone line, covering clock out and breaks, only offline or paused and only when allowed', () => {
    const phone = 'You can use your phone instead. Sign in on your phone to clock in, clock out or end a break.';
    for (const reason of ['offline', 'paused'] as const) {
      render(<StopScreen {...stopProps({ reason })} />);
      expect(screen.getByText(phone)).toBeTruthy();
      cleanup();
      render(<StopScreen {...stopProps({ reason, phoneClockAllowed: false })} />);
      expect(screen.queryByText(phone)).toBeNull();
      cleanup();
    }
    render(<StopScreen {...stopProps({ reason: 'expired' })} />);
    expect(screen.queryByText(phone)).toBeNull();
  });

  it('offline shows Try again with the next automatic try in words; an interrupted count says it was NOT saved', () => {
    const onRetry = vi.fn();
    render(<StopScreen {...stopProps({ interrupted: 'clock_out', offline: { busy: false, secondsLeft: 12, onRetry } })} />);
    expect(screen.getByText('Trying again in 12 seconds')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(onRetry).toHaveBeenCalled();
    expect(screen.getByRole('alert').textContent).toContain('Your clock-out was NOT saved.');
  });
});

function idleState(overrides: Partial<Extract<KioskState, { kind: 'idle' }>> = {}): Extract<KioskState, { kind: 'idle' }> {
  return { kind: 'idle', entry: freshEntry(pinOnly), message: null, messageUntil: null, wait: null, keyedAt: null, ...overrides };
}

function idleProps(overrides: Partial<ComponentProps<typeof IdleScreen>> = {}): ComponentProps<typeof IdleScreen> {
  return {
    state: idleState(),
    identification: pinOnly,
    shake: 0,
    now: 1_000,
    serverNow: Date.parse('2026-12-06T07:04:00+10:00'),
    timeZone: TZ,
    renewBy: '2027-01-05T07:00:00+10:00',
    focusSeq: 1,
    onDigit: vi.fn(),
    onDelete: vi.fn(),
    onErase: vi.fn(),
    onContinue: vi.fn(),
    onChangeCode: vi.fn(),
    ...overrides,
  };
}

describe('IdleScreen exit messages (4.14, 11.2 #16)', () => {
  it.each<[IdleMessage, string, string]>([
    [{ kind: 'done', still: 'still.working' }, 'Nothing was changed.', 'neutral'],
    [{ kind: 'notMe' }, 'Screen cleared. Nothing was saved.', 'info'],
    [{ kind: 'privacy', still: 'still.clocked_out' }, 'The screen closed to keep your information private.', 'info'],
    [{ kind: 'breakNotEnded' }, 'Your break did NOT end.', 'brk'],
    [{ kind: 'closedMidCount', action: 'clock_out', slept: false }, 'Your clock-out was NOT saved.', 'err'],
    [{ kind: 'closedMidCount', action: 'clock_out', slept: true }, 'Your clock-out was NOT saved.', 'err'],
    [{ kind: 'keepTrying', action: 'clock_in', actionKey: 'kiosk-in-1' }, "We don't know if your clock-in was saved.", 'info'],
    [{ kind: 'unconfirmed', action: 'clock_in' }, "We don't know if your clock-in was saved.", 'err'],
    [{ kind: 'savedLate', action: 'clock_in' }, 'Your clock-in was saved.', 'ok'],
  ])('%o shows "%s" in the information column', (message, title, tone) => {
    render(<IdleScreen {...idleProps({ state: idleState({ message, messageUntil: 16_000 }) })} />);
    const info = document.querySelector('[data-kiosk-zone="info"]') as HTMLElement;
    const panel = info.querySelector('.k-panel') as HTMLElement;
    expect(panel.getAttribute('data-tone')).toBe(tone);
    expect(within(panel).getByText(title)).toBeTruthy();
    expect(document.querySelector('[data-kiosk-zone="keypad"] .k-panel')).toBeNull();
  });

  it('Exit is a neutral panel: never .k-p-ok, never a check icon', () => {
    render(<IdleScreen {...idleProps({ state: idleState({ message: { kind: 'done', still: 'still.working' }, messageUntil: 16_000 }) })} />);
    const panel = document.querySelector('.k-panel') as HTMLElement;
    expect(panel.classList.contains('k-p-neutral')).toBe(true);
    expect(panel.classList.contains('k-p-ok')).toBe(false);
    expect(panel.querySelector('svg[data-icon="check"]')).toBeNull();
    expect(panel.querySelector('svg[data-icon="info"]')).not.toBeNull();
    expect(panel.textContent).toContain("You're still clocked in.");
  });

  it('hides the renewal notices while any worker message shows', () => {
    const urgent = idleProps({ renewBy: '2026-12-07T07:00:00+10:00' });
    render(<IdleScreen {...urgent} />);
    expect(screen.getByText('Manager: this time clock stops working on December 7.')).toBeTruthy();
    cleanup();
    render(<IdleScreen {...urgent} state={idleState({ message: { kind: 'wrong', nextWaitSeconds: null }, messageUntil: 31_000 })} />);
    expect(screen.queryByText(/stops working/)).toBeNull();
    cleanup();
    render(<IdleScreen {...idleProps({ renewBy: '2026-12-11T07:00:00+10:00' })} />);
    expect(screen.getByText("Manager: this time clock's setup ends December 11. Renew it in Payroll › Time-clock kiosks.")).toBeTruthy();
  });
});

describe('UI-07: feedback never moves or resizes the keypad or Continue', () => {
  const feedback: [string, Partial<ComponentProps<typeof IdleScreen>>][] = [
    ['wrong PIN', { state: idleState({ message: { kind: 'wrong', nextWaitSeconds: 5 }, messageUntil: 31_000 }), shake: 1 }],
    ['wait', { state: idleState({ wait: 11_000 }) }],
    ['exit message', { state: idleState({ message: { kind: 'privacy', still: 'still.working' }, messageUntil: 16_000 }) }],
    ['offline sign-in', { state: idleState({ message: { kind: 'signInOffline' }, messageUntil: 16_000 }) }],
    ['renewal warning', { renewBy: '2026-12-07T07:00:00+10:00' }],
    ['checking, slow', { state: { kind: 'checking', entry: { ...freshEntry(pinOnly), digits: '246810' }, startedAt: 0, slow: true } }],
  ];

  function snapshotKeypadColumn() {
    const zone = document.querySelector('[data-kiosk-zone="keypad"]') as HTMLElement;
    return {
      zone,
      keys: [...zone.querySelectorAll('.k-key')],
      cont: zone.querySelector('[data-kiosk-continue]') as HTMLElement,
      shape: [...zone.children].map((child) => `${child.tagName}.${child.className}`),
      keyClasses: [...zone.querySelectorAll('.k-key')].map((key) => key.className),
    };
  }

  it.each(feedback)('%s: same nodes, same structure, message only in the information column', (_label, change) => {
    const base = idleProps();
    const { rerender } = render(<IdleScreen {...base} />);
    const before = snapshotKeypadColumn();
    expect(before.keys).toHaveLength(12);
    expect(before.shape).toEqual(['DIV.k-keypad', 'BUTTON.k-btn k-btn-ink k-continue', 'P.k-help']);

    rerender(<IdleScreen {...base} {...change} />);
    const after = snapshotKeypadColumn();
    // Nothing in the keypad column was re-created, added, removed or restyled.
    expect(after.zone).toBe(before.zone);
    after.keys.forEach((key, i) => expect(key).toBe(before.keys[i]));
    expect(after.cont).toBe(before.cont);
    expect(after.shape).toEqual(before.shape);
    expect(after.keyClasses).toEqual(before.keyClasses);
    expect(after.cont.className).toBe(before.cont.className);
    // The feedback itself is in the information column, above (portrait/phone) or beside (landscape) the keypad.
    const info = document.querySelector('[data-kiosk-zone="info"]') as HTMLElement;
    expect(info.querySelector('.k-panel')).not.toBeNull();
    expect(after.zone.querySelector('.k-panel')).toBeNull();
    expect(info.compareDocumentPosition(after.zone) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('the CSS anchors the keypad column to the bottom and gives Continue one fixed height on every layout', () => {
    const css = readFileSync(path.resolve(__dirname, 'tokens.css'), 'utf8');
    const rule = (selector: string) => {
      const match = css.match(new RegExp(`(?:^|\\n)\\s*${selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*\\{([^}]*)\\}`));
      return match ? match[1] : '';
    };
    // The information column grows into the room above the keypad, so the keypad column sits at the
    // bottom; nothing is cut off, and only if it can't fit does the screen scroll from the top.
    expect(rule('.k-idle > .k-info')).toMatch(/flex: 1 0 auto;\s*justify-content: flex-end/);
    expect(rule('.k-body.k-idle')).toContain('overflow-y: auto');
    expect(rule('.k-idle')).toContain('grid-template-rows: minmax(min-content, 1fr)');
    expect(rule('.k-act-idle')).toMatch(/flex: none;.*justify-content: flex-end/);
    expect(rule('.k-continue')).toMatch(/height: var\(--k-btn-h\);\s*min-height: var\(--k-btn-h\)/);
    expect(rule('.k-key')).toContain('height: var(--k-key-h)');
    // On phones the help line under Continue keeps its space while a message shows.
    expect(css).toContain('.k-has-msg .k-help { visibility: hidden; }');
    // No message state restyles anything in the keypad column.
    const messageRules = [...css.matchAll(/\.k-has-(?:msg|renew)[^{]*\{[^}]*\}/g)].map(([r]) => r);
    expect(messageRules.length).toBeGreaterThan(3);
    for (const r of messageRules) expect(r).not.toMatch(/k-key|k-keypad|k-continue|k-act-idle/);
  });

  it('omits untrusted wall-clock time on StopScreen when server time is unknown and moves focus to h1', () => {
    render(<StopScreen {...stopProps({ reason: 'expired', serverNow: null })} />);
    expect(screen.getByText("Tell your manager what time you got here. They'll add it for you.")).toBeTruthy();
    expect(screen.queryByText(/Remember this time:/)).toBeNull();
    expect(document.activeElement).toBe(screen.getByRole('heading', { level: 1 }));
  });

  it('announces the wait panel via role="status" with aria-live="off" on the ticking timer', () => {
    const base = idleProps({ state: idleState({ wait: 11_000 }), now: 1_000, focusSeq: 2 });
    const { rerender } = render(<IdleScreen {...base} />);
    expect(document.activeElement).toBe(screen.getByRole('heading', { level: 1 }));
    expect(screen.queryByRole('alert')).toBeNull();
    const waitText = screen.getByText('Please wait 10 seconds');
    expect(waitText.getAttribute('aria-live')).toBe('off');
    expect(waitText.closest('[role="status"]')).not.toBeNull();

    rerender(<IdleScreen {...base} now={6_000} />);
    expect(screen.getByText('Please wait 5 seconds').getAttribute('aria-live')).toBe('off');
  });
});

describe('IdleScreen with AIRE PINs of 4 to 8 digits', () => {
  it('shows a 4 to 8 digit range and turns Continue on at 4 digits', () => {
    const identification = { mode: 'pin_only' as const, pin_length: 6, pin_min: 4, pin_max: 8 };
    const onContinue = vi.fn();
    render(<IdleScreen {...idleProps({ identification, onContinue, state: idleState({ entry: { ...freshEntry(identification), digits: '4826' } }) })} />);
    expect(document.querySelector('[data-kiosk-zone="info"]')?.textContent).toContain('4 to 8');
    const continueButton = document.querySelector('[data-kiosk-continue]') as HTMLButtonElement;
    expect(continueButton.disabled).toBe(false);
    fireEvent.click(continueButton);
    expect(onContinue).toHaveBeenCalledTimes(1);
  });

  it('names the real range in the empty-PIN hint, not a fixed 4 to 8', () => {
    const identification = { mode: 'pin_only' as const, pin_length: 6, pin_min: 6, pin_max: 8 };
    render(<IdleScreen {...idleProps({ identification, state: idleState({ entry: freshEntry(identification) }) })} />);
    const hint = document.querySelector('.k-hint');
    expect(hint?.textContent).toBe('6 to 8 digits');
    expect(document.body.textContent).not.toContain('4 to 8');
  });
});

// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import type { ComponentProps } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { KioskDeviceInfo } from '../kiosk-api';
import { t } from './i18n';
import { BAD_CHAR_MS } from './pairing';
import { SetupReadyScreen } from './SetupReadyScreen';
import { SetupScreen } from './SetupScreen';

const CSS = readFileSync(path.resolve(__dirname, 'tokens.css'), 'utf8');

function cssRule(selector: string): string {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const match = new RegExp(`(?:^|\\n|\\}|,)\\s*${escaped}\\s*\\{([^}]*)\\}`).exec(CSS);
  expect(match, `CSS rule for ${selector}`).not.toBeNull();
  return match![1];
}

function setupProps(overrides: Partial<ComponentProps<typeof SetupScreen>> = {}): ComponentProps<typeof SetupScreen> {
  return { fromStop: false, busy: false, error: null, focusSeq: 1, onConnect: vi.fn(), onEdit: vi.fn(), ...overrides };
}

const input = () => screen.getByLabelText('Pairing code') as HTMLInputElement;
const connect = () => screen.getByRole('button', { name: /Connect this time clock|Connecting…/ }) as HTMLButtonElement;
const badLine = () => document.querySelector('[data-kiosk-badchar]') as HTMLElement;
const cells = () => [...document.querySelectorAll<HTMLElement>('[data-cell]')].map((cell) => cell.textContent);

/** Types like a keyboard: each keystroke is the field's current value plus one character. */
function typeKeys(keys: string) {
  for (const key of keys) fireEvent.change(input(), { target: { value: input().value + key } });
}

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('SetupScreen (4.17, 11.2 #13)', () => {
  it('keeps each step sentence and its bold Payroll name inside one text block (audit SF-1)', () => {
    render(<SetupScreen {...setupProps()} />);
    const items = [...document.querySelectorAll('.k-steps > li')];
    expect(items).toHaveLength(3);
    for (const item of items) expect(item.children).toHaveLength(1); // one flex item, not prose split into columns
    expect(items[0].querySelector('.k-step-text b')?.textContent).toBe('Time-clock kiosks');
    expect(items[1].querySelector('.k-step-text b')?.textContent).toBe('Create pairing code');
  });

  it('shows the rule before typing, 10 empty boxes in two groups of 5, and no example code anywhere', () => {
    render(<SetupScreen {...setupProps()} />);
    expect(screen.getByRole('heading', { name: 'Set up this time clock' })).toBe(document.activeElement);
    expect(screen.getByText('10 letters and numbers. Codes never use O, 0, I or 1.')).toBeTruthy();
    expect(input().value).toBe('');
    expect(cells()).toEqual(Array(10).fill(''));

    // A fixed dash after the 5th box.
    const box = document.querySelector('[data-kiosk-codebox]')!;
    const children = [...box.children].filter((el) => el.tagName === 'SPAN');
    expect(children[5].className).toBe('k-dash');
    expect(children.filter((el) => el.classList.contains('k-cell'))).toHaveLength(10);

    // No placeholder, and nothing shaped like a code (today's K7M9P-2Q4WX read as pre-filled).
    expect(input().getAttribute('placeholder')).toBeNull();
    expect(document.body.textContent).not.toMatch(/\b[2-9A-HJ-NP-Z]{5}-?[2-9A-HJ-NP-Z]{5}\b/);
    expect(document.body.innerHTML).not.toMatch(/K7M9P/);
  });

  it('uses one real input that suits a tablet keyboard', () => {
    render(<SetupScreen {...setupProps()} />);
    const field = input();
    expect(field.tagName).toBe('INPUT');
    expect(field.getAttribute('aria-label')).toBe('Pairing code, 10 letters and numbers');
    expect(field.getAttribute('autocapitalize')).toBe('characters');
    expect(field.getAttribute('autocomplete')).toBe('off');
    expect(field.getAttribute('spellcheck')).toBe('false');
    expect(field.getAttribute('inputmode')).toBe('text');
    expect(field.getAttribute('aria-describedby')).toBe('k-pair-help k-pair-bad');
    // 16 px or more, so iOS doesn't zoom.
    expect(cssRule('.k-codebox input')).toMatch(/font-size:\s*16px/);
  });

  it('fills the boxes as typed, uppercases, and ignores spaces and dashes', () => {
    render(<SetupScreen {...setupProps()} />);
    typeKeys('kx7 m9');
    expect(cells()).toEqual(['K', 'X', '7', 'M', '9', '', '', '', '', '']);
    typeKeys('-p2q4w');
    expect(cells()).toEqual(['K', 'X', '7', 'M', '9', 'P', '2', 'Q', '4', 'W']);
    expect(input().value).toBe('KX7M9P2Q4W');
  });

  it.each(['O', '0', 'I', '1'])('names %s at once, keeps the message through valid keys, and clears it after 8 s', (char) => {
    vi.useFakeTimers();
    render(<SetupScreen {...setupProps()} />);
    typeKeys('KX7');
    expect(badLine().textContent).toBe('');
    typeKeys(char);
    const message = `${char} is never in codes. Codes never use O, 0, I or 1. Check that letter or number.`;
    expect(badLine().textContent).toBe(message);
    expect(badLine().getAttribute('role')).toBe('status');
    expect(cells().join('')).toBe('KX7');

    // A fast typist keeps going: the message stays.
    act(() => { vi.advanceTimersByTime(3_000); });
    typeKeys('M9');
    expect(badLine().textContent).toBe(message);
    act(() => { vi.advanceTimersByTime(BAD_CHAR_MS - 3_000 - 1); });
    expect(badLine().textContent).toBe(message);
    act(() => { vi.advanceTimersByTime(1); });
    expect(badLine().textContent).toBe('');
  });

  it('clears the bad-character message as soon as the 10-character code is complete', () => {
    vi.useFakeTimers();
    render(<SetupScreen {...setupProps()} />);
    typeKeys('KX7M9P2QO');
    expect(badLine().textContent).toContain('O is never in codes.');
    typeKeys('4');
    expect(badLine().textContent).toContain('O is never in codes.');
    typeKeys('W');
    expect(badLine().textContent).toBe('');
  });

  it('turns Connect on at 10 characters; a click or Enter sends the code', () => {
    const onConnect = vi.fn();
    render(<SetupScreen {...setupProps({ onConnect })} />);
    typeKeys('KX7M9P2Q4');
    expect(connect().disabled).toBe(true);
    fireEvent.keyDown(input(), { key: 'Enter' });
    expect(onConnect).not.toHaveBeenCalled();
    typeKeys('W');
    expect(connect().disabled).toBe(false);
    fireEvent.keyDown(input(), { key: 'Enter' });
    expect(onConnect).toHaveBeenCalledWith('KX7M9P2Q4W');
    fireEvent.click(connect());
    expect(onConnect).toHaveBeenCalledTimes(2);
  });

  it('reads Connecting… while busy, on the same button, with the field read-only', () => {
    const { rerender } = render(<SetupScreen {...setupProps()} />);
    typeKeys('KX7M9P2Q4W');
    const before = connect();
    rerender(<SetupScreen {...setupProps({ busy: true })} />);
    expect(connect()).toBe(before);
    expect(before.textContent).toContain('Connecting…');
    expect(before.disabled).toBe(true);
    expect(input().readOnly).toBe(true);
    const onConnect = vi.fn();
    rerender(<SetupScreen {...setupProps({ busy: true, onConnect })} />);
    fireEvent.keyDown(input(), { key: 'Enter' });
    expect(onConnect).not.toHaveBeenCalled();
  });

  it('scrolls Connect into view on focus and on every visual-viewport resize while focused', () => {
    const viewport = new EventTarget();
    Object.defineProperty(window, 'visualViewport', { value: viewport, configurable: true });
    const scrollIntoView = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoView;
    try {
      render(<SetupScreen {...setupProps()} />);
      viewport.dispatchEvent(new Event('resize'));
      expect(scrollIntoView).not.toHaveBeenCalled();

      act(() => { input().focus(); });
      expect(scrollIntoView).toHaveBeenCalledTimes(1);
      expect(scrollIntoView.mock.contexts[0]).toBe(connect());
      expect(scrollIntoView).toHaveBeenCalledWith({ block: 'nearest' });

      viewport.dispatchEvent(new Event('resize'));
      expect(scrollIntoView).toHaveBeenCalledTimes(2);
      expect(scrollIntoView.mock.contexts[1]).toBe(connect());

      // iOS pans the visual viewport when the keyboard opens, without always resizing it.
      viewport.dispatchEvent(new Event('scroll'));
      expect(scrollIntoView).toHaveBeenCalledTimes(3);
    } finally {
      // @ts-expect-error jsdom has no scrollIntoView of its own
      delete Element.prototype.scrollIntoView;
      Object.defineProperty(window, 'visualViewport', { value: undefined, configurable: true });
    }
  });

  it('puts the page back at the top when the keyboard closes', () => {
    const scrollTo = vi.spyOn(window, 'scrollTo').mockImplementation(() => {});
    try {
      render(<SetupScreen {...setupProps()} />);
      act(() => { input().focus(); });
      act(() => { input().blur(); });
      expect(scrollTo).toHaveBeenCalledWith(0, 0);
    } finally {
      scrollTo.mockRestore();
    }
  });

  it.each([
    ['codeExpired', 'That code expired', 'Codes last 15 minutes. Make a new one in Payroll and type it here.'],
    ['codeInvalid', "That code didn't work", 'Check each letter and number. Codes never use O, 0, I or 1.'],
  ] as const)('%s shows its red banner above the steps', (error, title, body) => {
    render(<SetupScreen {...setupProps({ error })} />);
    const banner = screen.getByRole('alert');
    expect(banner.getAttribute('data-tone')).toBe('err');
    expect(banner.textContent).toBe(`${title}${body}`);
    const heading = screen.getByRole('heading', { name: 'Set up this time clock' });
    expect(banner.compareDocumentPosition(heading) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(banner.compareDocumentPosition(screen.getByRole('list')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('never blames the code for a dropped connection or a closed site', () => {
    const { rerender } = render(<SetupScreen {...setupProps({ error: 'offline' })} />);
    expect(screen.getByRole('alert').textContent).toBe("This time clock can't reach the internetCheck the Wi-Fi, then tap Connect again.");
    rerender(<SetupScreen {...setupProps({ error: 'siteClosed' })} />);
    expect(screen.getByRole('alert').textContent).toContain('This work site is closed in Payroll.');
  });

  it('clears an expired code, keeps one that did not work, and clears the banner on the next key', () => {
    const onEdit = vi.fn();
    const { rerender } = render(<SetupScreen {...setupProps({ onEdit })} />);
    typeKeys('KX7M9P2Q4W');
    rerender(<SetupScreen {...setupProps({ onEdit, error: 'codeInvalid' })} />);
    expect(input().value).toBe('KX7M9P2Q4W');
    rerender(<SetupScreen {...setupProps({ onEdit, error: 'codeExpired' })} />);
    expect(input().value).toBe('');
    typeKeys('K');
    expect(onEdit).toHaveBeenCalledTimes(1);
  });

  it('shows the workers line on a first launch only, and Back only when opened from a stop screen', () => {
    const onBack = vi.fn();
    const { rerender } = render(<SetupScreen {...setupProps()} />);
    expect(screen.getByText("Workers: this time clock isn't set up yet. Tell your manager.")).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Back' })).toBeNull();
    rerender(<SetupScreen {...setupProps({ fromStop: true, onBack })} />);
    expect(screen.queryByText(/Workers: this time clock/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Back' }));
    expect(onBack).toHaveBeenCalledTimes(1);
    rerender(<SetupScreen {...setupProps({ fromStop: true, onBack, busy: true })} />);
    expect((screen.getByRole('button', { name: 'Back' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('uses SVG icons only, never emoji (UI-05)', () => {
    render(<SetupScreen {...setupProps({ fromStop: true, onBack: vi.fn(), error: 'codeInvalid' })} />);
    expect(document.querySelectorAll('svg.k-i').length).toBeGreaterThanOrEqual(2);
    expect(document.body.textContent).not.toMatch(/\p{Extended_Pictographic}/u);
  });
});

describe('SetupScreen and UI-07: feedback never moves or resizes Connect', () => {
  it('reserves the bad-character line up front, so the message never changes what sits above Connect', () => {
    render(<SetupScreen {...setupProps()} />);
    const line = badLine();
    const button = connect();
    const reserve = document.querySelector('.k-badchar-size')!;
    const siblingsBefore = [...button.parentElement!.children];

    // The hidden copy is the full message, in the same grid cell as the live line.
    expect(reserve.textContent).toBe(t('setup.badChar', { char: 'O' }));
    expect(reserve.getAttribute('aria-hidden')).toBe('true');
    expect(reserve.parentElement).toBe(line.parentElement);
    expect(line.parentElement!.nextElementSibling).toBe(button);
    expect(cssRule('.k-badchar')).toMatch(/display:\s*grid/);
    expect(cssRule('.k-badchar > *')).toMatch(/grid-area:\s*1\s*\/\s*1/);
    expect(cssRule('.k-badchar-size')).toMatch(/visibility:\s*hidden/);

    typeKeys('KX7O');
    expect(line.textContent).toContain('O is never in codes.');
    // Same nodes, same order: nothing was inserted above Connect.
    expect(badLine()).toBe(line);
    expect(connect()).toBe(button);
    expect([...button.parentElement!.children]).toEqual(siblingsBefore);
  });

  it('keeps Connect at one fixed height whatever its label says', () => {
    const rule = cssRule('.k-connect');
    expect(rule).toMatch(/[^-]height:\s*var\(--k-btn-h\)/);
    expect(rule).toMatch(/min-height:\s*var\(--k-btn-h\)/);
    expect(rule).toMatch(/flex:\s*none/);
    // 88 px tablet, 72 px phone primaries.
    expect(CSS).toMatch(/@media \(min-width: 600px\) \{\s*\.kiosk \{[^}]*--k-btn-h: 88px/);
    // Phones: the primary scales with the visible height and tops out at 72 px.
    expect(CSS).toMatch(/--k-btn-h: clamp\(48px, [^;]*, 72px\);/);
  });

  it('puts the steps on an auto margin and sticks the banner in one column so it stays visible on short phones', () => {
    expect(CSS).toMatch(/@media \(max-width: 599px\), \(orientation: portrait\) \{\s*\.k-mgr-end > \.k-mgr-info \{ margin-top: auto; \}\s*\.k-setup-banner \{ position: sticky; top: 0; z-index: 2; \}/);
    render(<SetupScreen {...setupProps()} />);
    expect(screen.getByRole('main').classList.contains('k-mgr-end')).toBe(true);
  });

  it('shows the switched-off banner when module_switched_off occurs during setup', () => {
    render(<SetupScreen {...setupProps({ error: 'switchedOff' })} />);
    expect(screen.getByRole('alert').textContent).toContain('Time tracking is turned off for this company.');
  });

  it('corrects the scroll when a banner pushes Connect down in a scrolled body', () => {
    let top = 400;
    vi.spyOn(HTMLButtonElement.prototype, 'getBoundingClientRect').mockImplementation(
      () => ({ top, bottom: top + 88, left: 0, right: 0, width: 0, height: 88, x: 0, y: top, toJSON: () => ({}) }),
    );
    const { rerender } = render(<SetupScreen {...setupProps()} />);
    const main = screen.getByRole('main');
    main.scrollTop = 50;
    typeKeys('KX7M9P2Q4W');
    fireEvent.click(connect());
    rerender(<SetupScreen {...setupProps({ busy: true })} />);
    // The banner arrives and lays out 120 px of new content above Connect.
    top = 520;
    rerender(<SetupScreen {...setupProps({ error: 'codeInvalid' })} />);
    expect(main.scrollTop).toBe(170);
  });

  it('lets manager screens scroll, so the keyboard or open rows never clip a button', () => {
    expect(cssRule('.k-body.k-scroll')).toMatch(/overflow-y:\s*auto/);
    render(<SetupScreen {...setupProps()} />);
    expect(screen.getByRole('main').classList.contains('k-scroll')).toBe(true);
  });
});

const device: KioskDeviceInfo = {
  id: '10',
  name: 'Counter Tablet',
  company_name: 'Harbor Finch Kitchen',
  site_id: '5',
  site_name: 'Kitchen Main',
  timezone: 'Pacific/Guam',
  paired_at: '2026-12-07T08:00:00+10:00',
  expires_at: '2027-01-06T08:00:00+10:00',
};

describe('SetupReadyScreen (4.18)', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  function renderReady(onStart = vi.fn()) {
    render(<SetupReadyScreen device={device} renewBy={device.expires_at} timeZone="Pacific/Guam" focusSeq={1} onStart={onStart} />);
    return onStart;
  }

  it('says it is ready, for which site and company, and until when', () => {
    renderReady();
    const heading = screen.getByRole('heading', { level: 1, name: 'This time clock is ready' });
    expect(heading).toBe(document.activeElement);
    expect(heading.querySelector('svg[data-icon="check"]')).not.toBeNull();
    expect(screen.getByText('Kitchen Main · Harbor Finch Kitchen')).toBeTruthy();
    expect(screen.getByText('Setup lasts until January 6, 2027. Payroll will remind you 7 days before. Renew it there.')).toBeTruthy();
  });

  it('lists the five rows under Before you leave it, with the exact copy', () => {
    renderReady();
    expect(screen.getByRole('heading', { level: 2, name: 'Before you leave it' })).toBeTruthy();
    const rows = [...document.querySelectorAll('details[data-ready-row]')];
    expect(rows.map((row) => row.querySelector('summary')!.textContent!.trim())).toEqual([
      'iPad: turn on Guided Access',
      'Android: turn on screen pinning',
      'Mount it where everyone can reach it',
      'Keep it plugged in and bright',
      'Gloves',
    ]);
    expect(rows.every((row) => !(row as HTMLDetailsElement).open)).toBe(true);
    const text = rows.map((row) => row.querySelector('.k-d-body')!.textContent).join(' ');
    expect(text).toContain('Settings › Accessibility › Guided Access › On. Open this page, then triple-click the top button and tap Start.');
    expect(text).toContain('Settings › Security › App pinning › On. Open Overview, tap the app icon, then Pin.');
    expect(text).toContain('Put every button between 15 and 48 inches from the floor.');
    expect(text).toContain("Turn it a little away from where the line waits, so people behind can't watch PINs.");
    expect(text).toContain('Keep it away from sink and dish splash. Put paper towels nearby.');
    expect(text).toContain('Set brightness high and turn off auto-lock. If it sits on a stand, lock the rotation.');
    expect(text).toContain('Tie a touch-screen stylus next to the tablet.');
  });

  it('keeps Start the time clock reachable with every row open, inside a scrolling body', () => {
    const onStart = renderReady();
    for (const summary of document.querySelectorAll('summary')) fireEvent.click(summary);
    const main = screen.getByRole('main');
    expect(main.classList.contains('k-scroll')).toBe(true);
    const start = screen.getByRole('button', { name: 'Start the time clock' });
    expect(main.contains(start)).toBe(true);
    // Start comes after every row, in the same scrolling column.
    const rows = [...document.querySelectorAll('details')];
    expect(rows.every((row) => row.compareDocumentPosition(start) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true);
    fireEvent.click(start);
    expect(onStart).toHaveBeenCalledTimes(1);
  });

  it('leaves out the expiry line when the server sent no date', () => {
    render(<SetupReadyScreen device={device} renewBy={null} timeZone="Pacific/Guam" focusSeq={1} onStart={vi.fn()} />);
    expect(screen.queryByText(/Setup lasts until/)).toBeNull();
  });
});

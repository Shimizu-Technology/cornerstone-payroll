// @vitest-environment jsdom
// #879: the phone clock's cutoff notice follows the link and the phone clock switch, and a 409 on
// acknowledge shows the current notice instead of leaving a stale button.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type PhoneCutoffNotice, type PhoneCutoffState, type PhoneWaitingForApproval } from './api';
import { PhoneCutoffNoticeBlock } from './cutoffNotice';

const session = vi.hoisted(() => ({
  current: null as unknown as { api: Record<string, unknown>; state: { link: { id: string }; info: { features: { phoneClock: boolean }; workerType?: string } }; isViewOnly: boolean },
}));
vi.mock('./contexts', () => ({ useReadySession: () => session.current }));

function notice(over: Partial<PhoneCutoffNotice> = {}): PhoneCutoffNotice {
  return {
    noticeId: '143.0.1797490800', stage: '24h', cutoffAt: '2026-12-17T17:00:00+10:00', timeZone: 'Pacific/Guam',
    period: { startDate: '2026-12-01', endDate: '2026-12-15' }, acknowledged: false, ...over,
  };
}

/** What GET /employee/clock/cutoff_notice answers. */
function state(over: Partial<PhoneCutoffNotice> | null = {}, waitingForApproval: PhoneWaitingForApproval | null = null): PhoneCutoffState {
  return { notice: over && notice(over), waitingForApproval };
}

function waiting(over: Partial<PhoneWaitingForApproval> = {}): PhoneWaitingForApproval {
  return {
    count: 2, cutoffAt: '2026-12-17T17:00:00+10:00', cutoffPassed: false, timeZone: 'Pacific/Guam',
    period: { startDate: '2026-12-01', endDate: '2026-12-15' }, ...over,
  };
}

function setSession(api: Record<string, unknown>, over: { linkId?: string; phoneClock?: boolean; workerType?: string } = {}) {
  session.current = {
    api, isViewOnly: false,
    state: { link: { id: over.linkId ?? 'link-1' }, info: { features: { phoneClock: over.phoneClock ?? true }, workerType: over.workerType } },
  };
}

async function settle() {
  await act(async () => { await Promise.resolve(); });
}

beforeEach(() => vi.restoreAllMocks());
afterEach(() => cleanup());

describe('PhoneCutoffNoticeBlock (#879)', () => {
  it('names the company, never a manager, to a contractor (review 1, point 5)', async () => {
    const cutoffNotice = vi.fn().mockResolvedValue(state(null, waiting()));
    setSession({ cutoffNotice, acknowledgeCutoffNotice: vi.fn() }, { workerType: '1099' });
    render(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText(/^The company reviews your time for Dec 1–15\./)).toBeTruthy();
    cleanup();

    setSession({ cutoffNotice: vi.fn().mockResolvedValue(state({ stage: 'locked' }, waiting({ cutoffPassed: true, period: { startDate: '2026-11-15', endDate: '2026-11-30' } }))), acknowledgeCutoffNotice: vi.fn() }, { workerType: '1099' });
    render(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText(/The company can still review them\./)).toBeTruthy();
    expect(screen.getByText(/Tell the company about any missed punch\./)).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/manager/i);
  });

  it('shows the current notice after a 409 on acknowledge instead of swallowing it', async () => {
    const cutoffNotice = vi.fn()
      .mockResolvedValueOnce(state())
      .mockResolvedValueOnce(state({ noticeId: '143.1.1797577200', stage: '4h' }));
    const acknowledgeCutoffNotice = vi.fn().mockRejectedValue(new EmployeeApiError('conflict', 409));
    setSession({ cutoffNotice, acknowledgeCutoffNotice });
    render(<PhoneCutoffNoticeBlock available />);
    await settle();

    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await settle();
    expect(acknowledgeCutoffNotice).toHaveBeenCalledWith('link-1', expect.objectContaining({ noticeId: '143.0.1797490800' }));
    expect(cutoffNotice).toHaveBeenCalledTimes(2);
    expect(screen.getByText('Time cutoff for Dec 1–15 is soon, Thu, Dec 17, 5:00 PM.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Got it' })).toBeTruthy();
  });

  it('clears the notice at once when the link changes or the phone clock turns off', async () => {
    const cutoffNotice = vi.fn()
      .mockResolvedValueOnce(state())
      .mockReturnValueOnce(new Promise(() => undefined));
    const api = { cutoffNotice, acknowledgeCutoffNotice: vi.fn() };
    setSession(api);
    const { rerender } = render(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeTruthy();

    setSession(api, { linkId: 'link-2' });
    rerender(<PhoneCutoffNoticeBlock available />);
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();
    expect(cutoffNotice).toHaveBeenLastCalledWith('link-2', expect.any(AbortSignal));

    setSession({ cutoffNotice: vi.fn().mockResolvedValue(state()), acknowledgeCutoffNotice: vi.fn() });
    rerender(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeTruthy();
    setSession({ cutoffNotice: vi.fn(), acknowledgeCutoffNotice: vi.fn() }, { phoneClock: false });
    rerender(<PhoneCutoffNoticeBlock available />);
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();
  });

  it('skips fetching and clears any notice when cutoff controls are off', async () => {
    const cutoffNotice = vi.fn().mockResolvedValue(state());
    const api = { cutoffNotice, acknowledgeCutoffNotice: vi.fn() };
    setSession(api);
    const { rerender } = render(<PhoneCutoffNoticeBlock available={false} />);
    await settle();
    expect(cutoffNotice).not.toHaveBeenCalled();
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();

    rerender(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(cutoffNotice).toHaveBeenCalledTimes(1);
    expect(screen.getByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeTruthy();

    rerender(<PhoneCutoffNoticeBlock available={false} />);
    await settle();
    expect(cutoffNotice).toHaveBeenCalledTimes(1);
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();
  });

  it('ignores a late answer for a link that is no longer showing', async () => {
    let resolveFirst: (value: PhoneCutoffState) => void = () => undefined;
    const cutoffNotice = vi.fn()
      .mockReturnValueOnce(new Promise<PhoneCutoffState>((resolve) => { resolveFirst = resolve; }))
      .mockResolvedValueOnce(state(null));
    const api = { cutoffNotice, acknowledgeCutoffNotice: vi.fn() };
    setSession(api);
    const { rerender } = render(<PhoneCutoffNoticeBlock available />);
    setSession(api, { linkId: 'link-2' });
    rerender(<PhoneCutoffNoticeBlock available />);
    await settle();
    await act(async () => { resolveFirst(state()); await Promise.resolve(); });
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();
  });

  it('reassures workers they can still punch after the cutoff passes and marks acknowledgment clearly', async () => {
    const passed = notice({ stage: 'locked' });
    const cutoffNotice = vi.fn().mockResolvedValue({ notice: passed, waitingForApproval: null });
    const acknowledgeCutoffNotice = vi.fn().mockResolvedValue({ ...passed, acknowledged: true });
    setSession({ cutoffNotice, acknowledgeCutoffNotice });
    render(<PhoneCutoffNoticeBlock available />);
    await settle();

    expect(screen.getByText('Time cutoff for Dec 1–15 has passed.')).toBeTruthy();
    expect(screen.getByText('You can still clock in and out. Tell your manager about any missed punch.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await settle();
    expect(screen.getByText('Marked as read.')).toBeTruthy();
  });

  it('says how many of their shifts wait for approval, with a notice or on its own', async () => {
    const cutoffNotice = vi.fn().mockResolvedValue(state({}, waiting()));
    const acknowledgeCutoffNotice = vi.fn().mockResolvedValue(notice({ acknowledged: true }));
    setSession({ cutoffNotice, acknowledgeCutoffNotice });
    const view = render(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText('2 shifts waiting for approval.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await settle();
    expect(screen.getByText('Marked as read.')).toBeTruthy();
    expect(screen.getByText('2 shifts waiting for approval.')).toBeTruthy();
    view.unmount();

    setSession({ cutoffNotice: vi.fn().mockResolvedValue(state(null, waiting({ count: 1 }))), acknowledgeCutoffNotice });
    render(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText('1 shift waiting for approval.')).toBeTruthy();
    expect(screen.getByText('Your manager reviews your time for Dec 1–15. Time cutoff is Thu, Dec 17, 5:00 PM.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Got it' })).toBeNull();
  });

  it('shows nothing when no shift waits, and recounts in place after a clock-out', async () => {
    const cutoffNotice = vi.fn()
      .mockResolvedValueOnce(state(null, waiting({ count: 0 })))
      .mockResolvedValueOnce(state(null, waiting({ count: 1, cutoffPassed: true })));
    setSession({ cutoffNotice, acknowledgeCutoffNotice: vi.fn() });
    const { container, rerender } = render(<PhoneCutoffNoticeBlock available refreshKey="clocked_in" />);
    await settle();
    expect(container.firstChild).toBeNull();
    rerender(<PhoneCutoffNoticeBlock available refreshKey="clocked_out" />);
    await settle();
    expect(screen.getByText('1 shift waiting for approval.')).toBeTruthy();
    expect(screen.getByText('Time cutoff for Dec 1–15 has passed. Your manager can still review them.')).toBeTruthy();
    expect(cutoffNotice).toHaveBeenCalledTimes(2);
  });

  it('keeps a newer count when a slow acknowledgement finishes after a recount', async () => {
    let finish: (value: PhoneCutoffNotice) => void = () => undefined;
    const cutoffNotice = vi.fn()
      .mockResolvedValueOnce(state({}, waiting({ count: 0 })))
      .mockResolvedValueOnce(state({}, waiting({ count: 1 })));
    setSession({ cutoffNotice, acknowledgeCutoffNotice: vi.fn(() => new Promise<PhoneCutoffNotice>((resolve) => { finish = resolve; })) });
    const { rerender } = render(<PhoneCutoffNoticeBlock available refreshKey="a" />);
    await settle();
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    rerender(<PhoneCutoffNoticeBlock available refreshKey="b" />);
    await settle();
    expect(screen.getByText('1 shift waiting for approval.')).toBeTruthy();
    await act(async () => { finish(notice({ acknowledged: true })); await Promise.resolve(); });
    expect(screen.getByText('Marked as read.')).toBeTruthy();
    expect(screen.getByText('1 shift waiting for approval.')).toBeTruthy();
  });

  it('does not mark a newer notice as read when an older acknowledgement finishes', async () => {
    let finish: (value: PhoneCutoffNotice) => void = () => undefined;
    const cutoffNotice = vi.fn().mockResolvedValueOnce(state()).mockResolvedValueOnce(state({ noticeId: '143.1.1797577200' }));
    setSession({ cutoffNotice, acknowledgeCutoffNotice: vi.fn(() => new Promise<PhoneCutoffNotice>((resolve) => { finish = resolve; })) });
    const { rerender } = render(<PhoneCutoffNoticeBlock available refreshKey="a" />);
    await settle();
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    rerender(<PhoneCutoffNoticeBlock available refreshKey="b" />);
    await settle();
    await act(async () => { finish(notice({ acknowledged: true })); await Promise.resolve(); });
    expect(screen.queryByText('Marked as read.')).toBeNull();
    expect(screen.getByRole('button', { name: 'Got it' })).toBeTruthy();
  });

  it.each([
    ['2026-11-16', '2026-11-30', 'Nov 16–30'],
    ['2026-12-01', '2026-12-07', 'Dec 1–7'],
  ])('says which pay period the waiting shifts are in when it is not the one in the notice (%s to %s)', async (startDate, endDate, label) => {
    const earlier = waiting({ count: 1, cutoffPassed: true, period: { startDate, endDate } });
    setSession({ cutoffNotice: vi.fn().mockResolvedValue(state({}, earlier)), acknowledgeCutoffNotice: vi.fn() });
    render(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText(`Time cutoff for ${label} has passed. Your manager can still review them.`)).toBeTruthy();
  });
});

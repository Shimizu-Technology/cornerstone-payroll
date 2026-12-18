// @vitest-environment jsdom
// #879: the phone clock's cutoff notice follows the link and the phone clock switch, and a 409 on
// acknowledge shows the current notice instead of leaving a stale button.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type PhoneCutoffNotice } from './api';
import { PhoneCutoffNoticeBlock } from './cutoffNotice';

const session = vi.hoisted(() => ({
  current: null as unknown as { api: Record<string, unknown>; state: { link: { id: string }; info: { features: { phoneClock: boolean } } }; isViewOnly: boolean },
}));
vi.mock('./contexts', () => ({ useReadySession: () => session.current }));

function notice(over: Partial<PhoneCutoffNotice> = {}): PhoneCutoffNotice {
  return {
    noticeId: '143.0.1797490800', stage: '24h', cutoffAt: '2026-12-17T17:00:00+10:00', timeZone: 'Pacific/Guam',
    period: { startDate: '2026-12-01', endDate: '2026-12-15' }, acknowledged: false, ...over,
  };
}

function setSession(api: Record<string, unknown>, over: { linkId?: string; phoneClock?: boolean } = {}) {
  session.current = {
    api, isViewOnly: false,
    state: { link: { id: over.linkId ?? 'link-1' }, info: { features: { phoneClock: over.phoneClock ?? true } } },
  };
}

async function settle() {
  await act(async () => { await Promise.resolve(); });
}

beforeEach(() => vi.restoreAllMocks());
afterEach(() => cleanup());

describe('PhoneCutoffNoticeBlock (#879)', () => {
  it('shows the current notice after a 409 on acknowledge instead of swallowing it', async () => {
    const cutoffNotice = vi.fn()
      .mockResolvedValueOnce(notice())
      .mockResolvedValueOnce(notice({ noticeId: '143.1.1797577200', stage: '4h' }));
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
      .mockResolvedValueOnce(notice())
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

    setSession({ cutoffNotice: vi.fn().mockResolvedValue(notice()), acknowledgeCutoffNotice: vi.fn() });
    rerender(<PhoneCutoffNoticeBlock available />);
    await settle();
    expect(screen.getByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeTruthy();
    setSession({ cutoffNotice: vi.fn(), acknowledgeCutoffNotice: vi.fn() }, { phoneClock: false });
    rerender(<PhoneCutoffNoticeBlock available />);
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();
  });

  it('skips fetching and clears any notice when cutoff controls are off', async () => {
    const cutoffNotice = vi.fn().mockResolvedValue(notice());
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
    let resolveFirst: (value: PhoneCutoffNotice) => void = () => undefined;
    const cutoffNotice = vi.fn()
      .mockReturnValueOnce(new Promise<PhoneCutoffNotice>((resolve) => { resolveFirst = resolve; }))
      .mockResolvedValueOnce(null);
    const api = { cutoffNotice, acknowledgeCutoffNotice: vi.fn() };
    setSession(api);
    const { rerender } = render(<PhoneCutoffNoticeBlock available />);
    setSession(api, { linkId: 'link-2' });
    rerender(<PhoneCutoffNoticeBlock available />);
    await settle();
    await act(async () => { resolveFirst(notice()); await Promise.resolve(); });
    expect(screen.queryByText(/cutoff for Dec 1–15 is Thu, Dec 17/)).toBeNull();
  });

  it('reassures workers they can still punch after the cutoff passes and marks acknowledgment clearly', async () => {
    const passed = notice({ stage: 'locked' });
    const cutoffNotice = vi.fn().mockResolvedValue(passed);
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
});

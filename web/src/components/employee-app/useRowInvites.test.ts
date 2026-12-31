// @vitest-environment jsdom

import { act, cleanup, renderHook } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { InviteBatch } from '@/services/employee-app-rollout-api';
import { UNCONFIRMED_AFTER_MS, useRowInvites } from './useRowInvites';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
vi.mock('@/services/api', () => ({ apiClient: { get: mocks.get, post: mocks.post }, ApiError: class ApiError extends Error {} }));

const running: InviteBatch = {
  id: 90, operation: 'invite', state: 'running', total: 1, done: 0, sent: 0, problems: 0,
  started_at: '2026-12-12T01:00:00Z', finished_at: null, started_by: 'Restaurant Owner', results: [],
};
const sent: InviteBatch = { ...running, state: 'finished', done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] };
type Answer = { give: (value: { data: InviteBatch }) => void; fail: (error: Error) => void };

describe('useRowInvites', () => {
  afterEach(() => { cleanup(); vi.useRealTimers(); vi.resetAllMocks(); });

  it.each([
    ['a failure', (late: Answer) => late.fail(Object.assign(new Error('Unavailable'), { status: 503 }))],
    ['an old running answer', (late: Answer) => late.give({ data: running })],
  ])('keeps a confirmed send when %s lands before the page has drawn it', async (_name, land) => {
    vi.useFakeTimers();
    mocks.post.mockResolvedValue({ data: running });
    mocks.get.mockRejectedValue(Object.assign(new Error('Unavailable'), { status: 503 }));
    const answers: Answer[] = [];
    // The first answer settles the row; the other one arrives in that same moment.
    const onFinished = vi.fn(() => land(answers[1]));
    const { result } = renderHook(() => useRowInvites({ companyId: 7, audience: 'client', onFinished }));
    await act(async () => { await result.current.invite(21); });
    await act(async () => { await vi.advanceTimersByTimeAsync(UNCONFIRMED_AFTER_MS + 1_000); });
    expect(result.current.step(21).kind).toBe('unconfirmed');

    mocks.get.mockImplementation(() => new Promise((give, fail) => { answers.push({ give, fail }); }));
    const { checkAgain } = result.current;
    await act(async () => {
      const checks = [checkAgain(21), checkAgain(21)];
      answers[0].give({ data: sent });
      await Promise.all(checks);
    });

    expect(onFinished).toHaveBeenCalledTimes(1);
    expect(result.current.step(21)).toEqual({ kind: 'done', text: 'Invite email sent.', problem: false });
  });
});

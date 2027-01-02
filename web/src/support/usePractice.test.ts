// @vitest-environment jsdom
import { act, cleanup, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { PRACTICE_OVER_EVENT, PRACTICE_STOP_EVENT } from './practice';
import { usePractice } from './usePractice';

vi.mock('./practice', async (original) => ({ ...await original<typeof import('./practice')>(), practicePass: 'practice_pass' }));

const base = 'https://api.example.com/api/v1';
const session = (minutes = 480) => ({
  name: 'Marisol Example', company_id: 14, company_name: 'Harbor Finch Kitchen', staff_url: null,
  expires_at: new Date(Date.now() + minutes * 60_000).toISOString(),
});
const answers = (...list: Array<() => Response>) => {
  const fetchMock = vi.fn(async () => (list.length > 1 ? list.shift()! : list[0])());
  vi.stubGlobal('fetch', fetchMock);
  return fetchMock;
};
const over = (certain: boolean) => act(() => { window.dispatchEvent(new CustomEvent(PRACTICE_OVER_EVENT, { detail: { certain } })); });
const ended = () => Response.json({ code: 'practice_session_ended' }, { status: 401 });

afterEach(() => { cleanup(); vi.useRealTimers(); vi.unstubAllGlobals(); });

describe('usePractice', () => {
  it('asks with the pass alone, and ends when the time runs out', async () => {
    vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'] });
    const fetchMock = answers(() => Response.json(session(5)));
    const { result } = renderHook(() => usePractice(base, () => true));
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(result.current.details?.name).toBe('Marisol Example');
    expect(fetchMock.mock.calls[0]).toMatchObject([expect.anything(), { headers: { Authorization: 'Bearer practice_pass' }, redirect: 'error' }]);
    await act(async () => { await vi.advanceTimersByTimeAsync(5 * 60_000); });
    expect(result.current).toMatchObject({ problem: 'ended', details: null });
  });

  it('checks with the server before ending on an unexplained 401', async () => {
    answers(() => Response.json(session()), () => Response.json(session()), ended);
    const { result } = renderHook(() => usePractice(base, () => true));
    await waitFor(() => expect(result.current.details).not.toBeNull());
    over(false);
    await waitFor(() => expect(fetch).toHaveBeenCalledTimes(2));
    expect(result.current.details).not.toBeNull();
    over(false);
    await waitFor(() => expect(result.current.problem).toBe('ended'));
  });

  it('keeps the person where they are when a re-check can’t reach the server', async () => {
    answers(() => Response.json(session()), () => { throw new TypeError('Failed to fetch'); });
    const { result } = renderHook(() => usePractice(base, () => true));
    await waitFor(() => expect(result.current.details).not.toBeNull());
    over(false);
    await waitFor(() => expect(fetch).toHaveBeenCalledTimes(2));
    expect(result.current).toMatchObject({ problem: null, details: { name: 'Marisol Example' } });
  });

  it('leaves only after the server has ended it, and treats an ended session as stopped', async () => {
    const leave = vi.fn(() => true);
    answers(() => Response.json(session()), () => new Response(null, { status: 503 }), ended);
    const { result } = renderHook(() => usePractice(base, leave));
    await waitFor(() => expect(result.current.details).not.toBeNull());
    await act(async () => { expect(await result.current.stop()).toBe(false); });
    expect(result.current.stopFailed).toBe(true);
    expect(leave).not.toHaveBeenCalled();
    // Sign out, anywhere in the app, stops practicing.
    act(() => { window.dispatchEvent(new Event(PRACTICE_STOP_EVENT)); });
    await waitFor(() => expect(leave).toHaveBeenCalledOnce());
  });
  it('with nowhere to go back to, clears the tab and says the session ended', async () => {
    window.sessionStorage.setItem('left-by-the-practice-person', 'draft');
    answers(() => Response.json(session()), () => new Response(null, { status: 204 }));
    const { result } = renderHook(() => usePractice(base, () => false));
    await waitFor(() => expect(result.current.details).not.toBeNull());
    await act(async () => { expect(await result.current.stop()).toBe(true); });
    expect(result.current).toMatchObject({ problem: 'ended', details: null, stopping: false });
    expect(window.sessionStorage).toHaveLength(0);
  });
});

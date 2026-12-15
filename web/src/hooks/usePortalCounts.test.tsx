// @vitest-environment jsdom
import { act, cleanup, render, renderHook, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { createMemoryRouter, MemoryRouter, RouterProvider, useNavigate } from 'react-router';
import { refreshPortalCounts, usePortalCounts } from './usePortalCounts';
const mocks = vi.hoisted(() => ({ role: 'manager', userId: 3 as number | null, companyId: 2, counts: vi.fn(), unreadCount: vi.fn(), summary: vi.fn(), subscribe: vi.fn() }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.userId === null ? null : { id: mocks.userId, role: mocks.role } }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: mocks.companyId }) }));
vi.mock('@/services/clientInbox', () => ({ clientInboxApi: { counts: mocks.counts } }));
vi.mock('@/services/api', () => ({ clientPortalThreadsApi: { unreadCount: mocks.unreadCount }, clientDashboardApi: { summary: mocks.summary } }));
vi.mock('@/services/clientPortalCable', () => ({ subscribeToClientPortalThreads: mocks.subscribe }));
beforeEach(() => { vi.clearAllMocks(); mocks.role = 'manager'; mocks.userId = 3; mocks.companyId = 2; mocks.subscribe.mockResolvedValue(vi.fn()); mocks.summary.mockResolvedValue({ data: { enabled: false } }); });
// Unmounting the last badge closes the shared feed on the next microtask.
afterEach(async () => { cleanup(); await act(async () => { await Promise.resolve(); }); });
it('uses summary counts for staff and refreshes after live invalidation', async () => {
  mocks.counts.mockResolvedValue({ data: { unread_count: 210, waiting_count: 220 } });
  const { result } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.waiting_count).toBe(220));
  expect(mocks.unreadCount).not.toHaveBeenCalled();
  mocks.counts.mockResolvedValue({ data: { unread_count: 211, waiting_count: 221 } });
  await act(async () => { window.dispatchEvent(new Event('portal-work-changed')); });
  await waitFor(() => expect(result.current?.waiting_count).toBe(221));
});
it('uses the personal unread-count endpoint for client Messages', async () => {
  mocks.role = 'client';
  mocks.unreadCount.mockResolvedValue({ data: { unread_count: 207 } });
  const { result } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.unread_count).toBe(207));
  expect(result.current?.pending_changes).toBe(0);
  expect(mocks.counts).not.toHaveBeenCalled();
});

it('re-reads client Messages after the client reads a conversation, without a page change or portal-work-changed', async () => {
  mocks.role = 'client';
  mocks.unreadCount.mockResolvedValue({ data: { unread_count: 1 } });
  const workChanged = vi.fn();
  window.addEventListener('portal-work-changed', workChanged);
  const { result } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.unread_count).toBe(1));
  mocks.unreadCount.mockResolvedValue({ data: { unread_count: 0 } });
  await act(async () => { refreshPortalCounts(); });
  await waitFor(() => expect(result.current?.unread_count).toBe(0));
  // A conversation reloads on portal-work-changed, which could mark it read again.
  expect(workChanged).not.toHaveBeenCalled();
  window.removeEventListener('portal-work-changed', workChanged);
});

it('uses live client pending changes while payroll.firm_ops is on', async () => {
  mocks.role = 'client';
  mocks.unreadCount.mockResolvedValue({ data: { unread_count: 1 } });
  mocks.summary.mockResolvedValue({ data: { enabled: true, can_act: true, pending_changes: 3, attention_items: [] } });
  const { result } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.pending_changes).toBe(3));
  expect(mocks.summary).toHaveBeenCalledWith({ fields: 'counts' }, 2);
});

it('keeps client unread counts when the pending changes lookup fails', async () => {
  mocks.role = 'client';
  mocks.unreadCount.mockResolvedValue({ data: { unread_count: 4 } });
  mocks.summary.mockRejectedValue(new Error('unavailable'));
  const { result } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.unread_count).toBe(4));
  expect(result.current?.pending_changes).toBe(0);
});

it('shares one read and one live connection between badges, and coalesces an event burst', async () => {
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 1 } });
  const first = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  const second = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(second.result.current?.unread_count).toBe(1));
  await waitFor(() => expect(first.result.current?.unread_count).toBe(1));
  // The sidebar and Home both show the counts: one read, one connection (one cable ticket).
  expect(mocks.counts).toHaveBeenCalledOnce();
  expect(mocks.subscribe).toHaveBeenCalledOnce();
  const before = mocks.counts.mock.calls.length;
  const event = vi.fn();
  window.addEventListener('portal-work-changed', event);
  try {
    mocks.counts.mockResolvedValue({ data: { unread_count: 2, waiting_count: 2 } });
    act(() => { for (const [, callbacks] of mocks.subscribe.mock.calls) { callbacks.onInboxChanged(); callbacks.onInboxChanged(); callbacks.onThread(); } });
    await waitFor(() => expect(first.result.current?.unread_count).toBe(2));
    expect(second.result.current?.unread_count).toBe(2);
    expect(event).toHaveBeenCalledOnce();
    expect(mocks.counts.mock.calls.length - before).toBe(1);
  } finally { window.removeEventListener('portal-work-changed', event); }
});

function Badges() {
  const counts = usePortalCounts();
  const navigate = useNavigate();
  return <>
    <span data-testid="waiting">{counts?.waiting_count ?? '-'}</span>
    <button onClick={() => navigate(`/page-${Math.random()}`)}>Next page</button>
  </>;
}
function Home() {
  const counts = usePortalCounts();
  return <span data-testid="home">{counts?.waiting_count ?? '-'}</span>;
}
function renderApp() {
  const router = createMemoryRouter([
    { path: '/app', element: <><Badges /><Home /></> },
    { path: '*', element: <Badges /> },
  ], { initialEntries: ['/app'] });
  render(<RouterProvider router={router} />);
  return router;
}
async function connect() {
  await act(async () => { mocks.subscribe.mock.calls.at(-1)![1].onConnected(); });
}

it('keeps the live connection and reads nothing when moving between pages while connected', async () => {
  const unsubscribe = vi.fn();
  mocks.subscribe.mockResolvedValue(unsubscribe);
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 5 } });
  const router = renderApp();
  await waitFor(() => expect(screen.getByTestId('home').textContent).toBe('5'));
  await connect();
  await waitFor(() => expect(mocks.counts).toHaveBeenCalledTimes(2));
  for (let page = 0; page < 3; page += 1) {
    await act(async () => { screen.getByRole('button', { name: 'Next page' }).click(); });
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 150)); });
  }
  expect(router.state.location.pathname).toMatch(/^\/page-/);
  expect(screen.getByTestId('waiting').textContent).toBe('5');
  // No new cable ticket, no reconnect, no extra count read.
  expect(mocks.subscribe).toHaveBeenCalledOnce();
  expect(unsubscribe).not.toHaveBeenCalled();
  expect(mocks.counts).toHaveBeenCalledTimes(2);
});

it('reads the counts once per page change while the live connection is down', async () => {
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 5 } });
  renderApp();
  await waitFor(() => expect(screen.getByTestId('home').textContent).toBe('5'));
  await act(async () => { mocks.subscribe.mock.calls[0][1].onError(); });
  expect(mocks.counts).toHaveBeenCalledOnce();
  await act(async () => { screen.getByRole('button', { name: 'Next page' }).click(); });
  await waitFor(() => expect(mocks.counts).toHaveBeenCalledTimes(2));
  expect(mocks.subscribe).toHaveBeenCalledOnce();
});

it('reconnects only when the client changes', async () => {
  const unsubscribe = vi.fn();
  mocks.subscribe.mockResolvedValue(unsubscribe);
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 5 } });
  const { rerender } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(mocks.subscribe).toHaveBeenCalledOnce());
  rerender();
  expect(mocks.subscribe).toHaveBeenCalledOnce();
  mocks.companyId = 7;
  rerender();
  await waitFor(() => expect(mocks.subscribe).toHaveBeenCalledTimes(2));
  expect(mocks.subscribe.mock.calls[1][0]).toBe(7);
  await waitFor(() => expect(unsubscribe).toHaveBeenCalledOnce());
});

async function flushMicrotasks() {
  await act(async () => { await Promise.resolve(); await Promise.resolve(); });
}

it('closes the live connection on sign-out and shows no counts', async () => {
  const unsubscribe = vi.fn();
  mocks.subscribe.mockResolvedValue(unsubscribe);
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 5 } });
  const { result, rerender } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.waiting_count).toBe(5));
  mocks.userId = null;
  rerender();
  await flushMicrotasks();
  expect(result.current).toBeNull();
  expect(unsubscribe).toHaveBeenCalledOnce();
  expect(mocks.subscribe).toHaveBeenCalledOnce();
});

it.each([
  ['another user in the same tab', () => { mocks.userId = 4; }],
  ['a role change', () => { mocks.role = 'admin'; }],
])('starts a fresh feed and closes the old connection after %s', async (_label, change) => {
  const first = vi.fn();
  const second = vi.fn();
  mocks.subscribe.mockResolvedValueOnce(first).mockResolvedValueOnce(second);
  mocks.counts.mockResolvedValueOnce({ data: { unread_count: 1, waiting_count: 5 } }).mockResolvedValue({ data: { unread_count: 1, waiting_count: 9 } });
  const { result, rerender } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(result.current?.waiting_count).toBe(5));
  change();
  rerender();
  // The old account's counts are never shown for the new one.
  expect(result.current).toBeNull();
  await waitFor(() => expect(result.current?.waiting_count).toBe(9));
  await flushMicrotasks();
  expect(mocks.subscribe).toHaveBeenCalledTimes(2);
  expect(first).toHaveBeenCalledOnce();
  expect(second).not.toHaveBeenCalled();
});

it('closes a connection that finishes opening after its feed stopped', async () => {
  let resolveSubscription!: (cleanup: () => void) => void;
  mocks.subscribe.mockReturnValue(new Promise((resolve) => { resolveSubscription = resolve; }));
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 5 } });
  const { unmount } = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(mocks.subscribe).toHaveBeenCalledOnce());
  unmount();
  await flushMicrotasks();
  const late = vi.fn();
  await act(async () => { resolveSubscription(late); });
  expect(late).toHaveBeenCalledOnce();
});

it('stops a feed once when its last two badges leave together, and a new feed for the same identity stays live', async () => {
  const first = vi.fn();
  const second = vi.fn();
  mocks.subscribe.mockResolvedValueOnce(first).mockResolvedValueOnce(second);
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 5 } });
  function Pair() { usePortalCounts(); usePortalCounts(); return null; }
  const pair = render(<MemoryRouter><Pair /></MemoryRouter>);
  await waitFor(() => expect(mocks.subscribe).toHaveBeenCalledOnce());
  pair.unmount();
  await flushMicrotasks();
  expect(first).toHaveBeenCalledOnce();

  const again = renderHook(usePortalCounts, { wrapper: MemoryRouter });
  await waitFor(() => expect(again.result.current?.waiting_count).toBe(5));
  await waitFor(() => expect(mocks.subscribe).toHaveBeenCalledTimes(2));
  await flushMicrotasks();
  expect(second).not.toHaveBeenCalled();
  // The new feed still answers live changes.
  mocks.counts.mockResolvedValue({ data: { unread_count: 1, waiting_count: 6 } });
  await act(async () => { mocks.subscribe.mock.calls[1][1].onThread(); });
  await waitFor(() => expect(again.result.current?.waiting_count).toBe(6));
  expect(first).toHaveBeenCalledOnce();
});

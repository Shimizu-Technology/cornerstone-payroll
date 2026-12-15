// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useReleaseNotesUnreadSource } from './useReleaseNotesUnread';
import {
  buildReleaseNotesIdentity,
  notifyReleaseNotesChanged,
  type ReleaseNotesUnreadResponse,
} from '@/services/release-notes-api';

const unreadCountMock = vi.hoisted(() => vi.fn());
const markReadMock = vi.hoisted(() => vi.fn());
const authState = vi.hoisted(() => ({ id: 5, role: 'client' }));
const companyState = vi.hoisted(() => ({ activeCompanyId: 10 as number | null }));

vi.mock('@/services/release-notes-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/release-notes-api')>();
  return {
    ...actual,
    releaseNotesApi: {
      ...actual.releaseNotesApi,
      unreadCount: unreadCountMock,
      markRead: markReadMock,
    },
  };
});

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: authState.id, role: authState.role, name: 'Test User' } }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: companyState.activeCompanyId }),
}));

function createDeferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

function Probe({ onReady }: { onReady?: (api: ReturnType<typeof useReleaseNotesUnreadSource>) => void }) {
  const state = useReleaseNotesUnreadSource(true);
  onReady?.(state);
  return (
    <div>
      <span data-testid="count">{state.unreadCount}</span>
      <span data-testid="major">{state.majorNote?.id ?? 'none'}</span>
    </div>
  );
}

beforeEach(() => {
  unreadCountMock.mockReset();
  markReadMock.mockReset();
  authState.id = 5;
  authState.role = 'client';
  companyState.activeCompanyId = 10;
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('useReleaseNotesUnreadSource', () => {
  it('discards stale unreadCount and refresh responses that predate a read or dismiss update', async () => {
    const initialFetch = createDeferred<ReleaseNotesUnreadResponse>();
    unreadCountMock.mockReturnValueOnce(initialFetch.promise);

    let hookApi: ReturnType<typeof useReleaseNotesUnreadSource> | null = null;
    render(<Probe onReady={(api) => { hookApi = api; }} />);

    await waitFor(() => expect(unreadCountMock).toHaveBeenCalledTimes(1));

    // A markRead summary arrives while initial unreadCount is still in flight.
    const identity = buildReleaseNotesIdentity(5, 'client', 10);
    act(() => {
      notifyReleaseNotesChanged({
        identity,
        summary: { unread_count: 0, has_unread: false, major_note: null },
      });
    });

    // The earlier unreadCount now resolves with stale data and must be ignored.
    await act(async () => {
      initialFetch.resolve({
        unread_count: 2,
        has_unread: true,
        major_note: {
          id: 77,
          title: 'Stale major note',
          what_changed: 'Should not reappear.',
          released_on: '2026-12-08',
          category: 'new',
          where_label: null,
          where_path: null,
        },
      });
      await Promise.resolve();
    });

    expect(screen.getByTestId('count').textContent).toBe('0');
    expect(screen.getByTestId('major').textContent).toBe('none');

    // A refresh() that starts before a dismissal must also be discarded if it resolves late.
    const staleRefresh = createDeferred<ReleaseNotesUnreadResponse>();
    unreadCountMock.mockReturnValueOnce(staleRefresh.promise);
    markReadMock.mockResolvedValueOnce({
      unread_count: 1,
      has_unread: true,
      major_note: null,
    });

    let refreshPromise: Promise<void> | undefined;
    act(() => {
      refreshPromise = hookApi?.refresh();
    });
    await act(async () => {
      await hookApi?.dismissMajorNote(88);
    });
    await act(async () => {
      staleRefresh.resolve({
        unread_count: 1,
        has_unread: true,
        major_note: {
          id: 88,
          title: 'Dismissed major note',
          what_changed: 'Already dismissed.',
          released_on: '2026-12-08',
          category: 'changed',
          where_label: null,
          where_path: null,
        },
      });
      await refreshPromise;
    });

    expect(screen.getByTestId('count').textContent).toBe('1');
    expect(screen.getByTestId('major').textContent).toBe('none');

    // A subsequent fresh refresh() still applies newly published notes.
    unreadCountMock.mockResolvedValueOnce({
      unread_count: 2,
      has_unread: true,
      major_note: {
        id: 99,
        title: 'Fresh major note',
        what_changed: 'Published after dismissal.',
        released_on: '2026-12-08',
        category: 'new',
        where_label: null,
        where_path: null,
      },
    });
    await act(async () => {
      await hookApi?.refresh();
    });

    expect(screen.getByTestId('count').textContent).toBe('2');
    expect(screen.getByTestId('major').textContent).toBe('99');
  });

  it('ignores summary events from a different identity while applying matching ones immediately', async () => {
    companyState.activeCompanyId = 20;
    unreadCountMock.mockResolvedValueOnce({
      unread_count: 3,
      has_unread: true,
      major_note: {
        id: 202,
        title: 'Company B major update',
        what_changed: 'Only for Company B.',
        released_on: '2026-12-08',
        category: 'new',
        where_label: null,
        where_path: null,
      },
    });

    render(<Probe />);

    await waitFor(() => expect(screen.getByTestId('count').textContent).toBe('3'));
    expect(screen.getByTestId('major').textContent).toBe('202');

    // Late markRead event from Company A (id 10) must not overwrite Company B (id 20).
    act(() => {
      notifyReleaseNotesChanged({
        identity: buildReleaseNotesIdentity(5, 'client', 10),
        summary: { unread_count: 0, has_unread: false, major_note: null },
      });
    });

    expect(screen.getByTestId('count').textContent).toBe('3');
    expect(screen.getByTestId('major').textContent).toBe('202');

    // Event for the active identity (Company B) applies immediately.
    act(() => {
      notifyReleaseNotesChanged({
        identity: buildReleaseNotesIdentity(5, 'client', 20),
        summary: { unread_count: 0, has_unread: false, major_note: null },
      });
    });

    expect(screen.getByTestId('count').textContent).toBe('0');
    expect(screen.getByTestId('major').textContent).toBe('none');
  });
});

// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MajorReleaseBanner } from './MajorReleaseBanner';

const unreadCountMock = vi.hoisted(() => vi.fn());
const markReadMock = vi.hoisted(() => vi.fn());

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
  useAuth: () => ({ user: { id: 5, role: 'admin', name: 'Staff User' } }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 12 }),
}));

beforeEach(() => {
  unreadCountMock.mockReset();
  markReadMock.mockReset();
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('MajorReleaseBanner', () => {
  it('shows an unread major note banner linking to the entry and dismisses it permanently via mark_read', async () => {
    unreadCountMock.mockResolvedValue({
      unread_count: 2,
      has_unread: true,
      major_note: {
        id: 77,
        title: 'Simpler payroll approval flow',
        what_changed: 'Review and approve payroll in one step.',
        released_on: '2026-12-08',
        category: 'changed',
        where_label: 'Pay Runs',
        where_path: '/pay-periods',
      },
    });
    markReadMock.mockResolvedValue({
      unread_count: 2,
      has_unread: true,
      last_seen_at: null,
      major_note: null,
    });

    render(<MemoryRouter initialEntries={['/app']}><MajorReleaseBanner /></MemoryRouter>);

    expect(await screen.findByTestId('major-release-banner')).toBeTruthy();
    expect(screen.getByText('Simpler payroll approval flow')).toBeTruthy();
    const link = screen.getByRole('link', { name: 'See what changed' });
    expect(link.getAttribute('href')).toBe('/app/whats-new#note-77');

    fireEvent.click(screen.getByRole('button', { name: 'Dismiss update announcement' }));

    await waitFor(() => expect(screen.queryByTestId('major-release-banner')).toBeNull());
    expect(markReadMock).toHaveBeenCalledWith({ dismiss_major_note_id: 77 }, undefined);
  });

  it('does not render when already on the What’s new page', async () => {
    unreadCountMock.mockResolvedValue({
      unread_count: 1,
      has_unread: true,
      major_note: {
        id: 77,
        title: 'Simpler payroll approval flow',
        what_changed: 'Review and approve payroll in one step.',
        released_on: '2026-12-08',
        category: 'changed',
        where_label: null,
        where_path: null,
      },
    });

    render(<MemoryRouter initialEntries={['/app/whats-new']}><MajorReleaseBanner /></MemoryRouter>);

    await waitFor(() => expect(unreadCountMock).toHaveBeenCalled());
    expect(screen.queryByTestId('major-release-banner')).toBeNull();
  });
});

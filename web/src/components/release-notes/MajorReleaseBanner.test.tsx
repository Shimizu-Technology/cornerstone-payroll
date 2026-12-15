// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ReleaseNotesUnreadProvider } from '@/contexts/ReleaseNotesUnreadContext';
import { useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';
import { MajorReleaseBanner, MajorReleaseBannerContent } from './MajorReleaseBanner';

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
      major_note: null,
    });

    render(<MemoryRouter initialEntries={['/app']}><MajorReleaseBanner /></MemoryRouter>);

    const banner = await screen.findByTestId('major-release-banner');
    expect(banner.className).toContain('bg-warning-50');
    expect(banner.className).toContain('border-warning-200');
    expect(screen.getByText("What's new").className).toContain('text-[15px]');
    expect(screen.getByText('Simpler payroll approval flow')).toBeTruthy();
    const link = screen.getByRole('link', { name: 'See what changed' });
    expect(link.getAttribute('href')).toBe('/app/whats-new#note-77');
    expect(link.className).toContain('rounded-full');
    expect(link.className).toContain('min-h-11');

    const dismissBtn = screen.getByRole('button', { name: 'Dismiss update announcement' });
    expect(dismissBtn.className).toContain('rounded-full');
    expect(dismissBtn.className).toContain('min-h-11');
    fireEvent.click(dismissBtn);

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

  it('shares unread polling through ReleaseNotesUnreadProvider so multiple consumers send one request per mount and focus', async () => {
    unreadCountMock.mockResolvedValue({
      unread_count: 1,
      has_unread: true,
      major_note: {
        id: 88,
        title: 'Shared unread state',
        what_changed: 'Fetched once for the whole shell.',
        released_on: '2026-12-08',
        category: 'new',
        where_label: null,
        where_path: null,
      },
    });

    function SidebarDotProbe() {
      const { hasUnread } = useReleaseNotesUnread();
      return <span data-testid="dot-probe">{hasUnread ? 'unread' : 'read'}</span>;
    }

    render(
      <MemoryRouter initialEntries={['/app']}>
        <ReleaseNotesUnreadProvider>
          <SidebarDotProbe />
          <MajorReleaseBanner />
        </ReleaseNotesUnreadProvider>
      </MemoryRouter>,
    );

    expect(await screen.findByTestId('major-release-banner')).toBeTruthy();
    expect(screen.getByTestId('dot-probe').textContent).toBe('unread');
    expect(unreadCountMock).toHaveBeenCalledTimes(1);

    fireEvent(window, new Event('focus'));
    await waitFor(() => expect(unreadCountMock).toHaveBeenCalledTimes(2));
  });

  it('renders a static warm-amber preview when previewOnly is enabled', () => {
    render(
      <MemoryRouter>
        <MajorReleaseBannerContent
          note={{ id: 0, title: 'Preview headline', what_changed: 'Preview summary.' }}
          previewOnly
        />
      </MemoryRouter>,
    );

    const preview = screen.getByTestId('major-release-banner-preview');
    expect(preview.className).toContain('bg-warning-50');
    expect(screen.getByText('Preview headline')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'See what changed' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Dismiss update announcement' })).toBeNull();
  });
});

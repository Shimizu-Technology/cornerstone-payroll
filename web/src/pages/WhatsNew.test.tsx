// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { WhatsNew } from './WhatsNew';
import {
  formatReleaseNoteWhoItAffects,
  RELEASE_NOTES_CHANGED_EVENT,
  resolveReleaseNotePath,
  resolveReleaseNoteWhoItAffects,
  type ReleaseNotesChangedDetail,
  type ReleaseNotesIndexResponse,
  type ReleaseNotesMarkReadResponse,
} from '@/services/release-notes-api';

const listMock = vi.hoisted(() => vi.fn());
const markReadMock = vi.hoisted(() => vi.fn());
const fetchScreenshotBlobMock = vi.hoisted(() => vi.fn());
const authState = vi.hoisted(() => ({ role: 'admin', id: 10 }));
const companyState = vi.hoisted(() => ({ activeCompanyId: 42 as number | null }));

vi.mock('@/services/release-notes-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/release-notes-api')>();
  return {
    ...actual,
    releaseNotesApi: {
      ...actual.releaseNotesApi,
      list: listMock,
      markRead: markReadMock,
      fetchScreenshotBlob: fetchScreenshotBlobMock,
    },
  };
});
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: authState.id, role: authState.role, name: 'Test User' } }),
}));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: companyState.activeCompanyId,
    activeCompany: { id: companyState.activeCompanyId, name: 'Harbor Foods' },
  }),
}));

beforeEach(() => {
  listMock.mockReset();
  markReadMock.mockReset();
  fetchScreenshotBlobMock.mockReset();
  authState.role = 'admin';
  authState.id = 10;
  companyState.activeCompanyId = 42;
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('WhatsNew page', () => {
  it('shows the empty state when no notes have been published', async () => {
    const empty: ReleaseNotesIndexResponse = {
      release_notes: [],
      earlier_changes: [],
      pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 1, has_more: false },
      unread_count: 0,
      snapshot_unread_note_ids: [],
    };
    listMock.mockResolvedValue(empty);

    render(<MemoryRouter><WhatsNew /></MemoryRouter>);

    expect(await screen.findByText('No updates yet.')).toBeTruthy();
    expect(screen.getByText("When new updates are ready, you'll see them here.")).toBeTruthy();
    const homeLink = screen.getByRole('link', { name: 'Back to Home' });
    expect(homeLink.getAttribute('href')).toBe('/app');
    expect(markReadMock).not.toHaveBeenCalled();
  });

  it('shows CardSkeleton placeholders while loading and inline error Alert with Try again on failure', async () => {
    let rejectFirst!: (reason?: unknown) => void;
    listMock
      .mockImplementationOnce(() => new Promise((_, reject) => { rejectFirst = reject; }))
      .mockResolvedValueOnce({
        release_notes: [],
        earlier_changes: [],
        pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 1, has_more: false },
        unread_count: 0,
        snapshot_unread_note_ids: [],
      });

    render(<MemoryRouter><WhatsNew /></MemoryRouter>);

    expect(screen.getByRole('status', { name: 'Loading updates' })).toBeTruthy();

    rejectFirst(new Error('Service temporarily unavailable'));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain("We couldn't load updates right now.");
    expect(alert.textContent).not.toContain('Please try again in a moment.');
    expect(alert.textContent).toContain('Service temporarily unavailable');
    const retryBtn = alert.querySelector('button');
    expect(retryBtn?.textContent).toBe('Try again');

    fireEvent.click(retryBtn!);
    expect(await screen.findByText('No updates yet.')).toBeTruthy();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('renders collapsible Earlier changes with bullet lists and omits duplicate date and default audience', async () => {
    listMock.mockResolvedValue({
      release_notes: [],
      earlier_changes: [
        {
          id: 151,
          title: 'December 2026',
          what_changed: '• Two-step sign-in required for everyone\n• Firm run board, client dashboard and team access',
          why: 'Roundup of December improvements.',
          where_label: null,
          where_path: null,
          who_it_affects: 'Firm staff',
          audience: 'firm_staff',
          category: 'summary',
          released_on: '2026-12-08',
          published_at: '2026-12-08T00:00:00Z',
          major: false,
          unread: false,
          screenshots: [],
        },
      ],
      pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 1, has_more: false },
      unread_count: 0,
      snapshot_unread_note_ids: [],
    });

    render(<MemoryRouter><WhatsNew /></MemoryRouter>);

    const details = await screen.findByTestId('earlier-change-151') as HTMLDetailsElement;
    expect(details.tagName).toBe('DETAILS');
    expect(details.open).toBe(false);
    expect(details.className).toContain('scroll-mt-24');
    expect(screen.getByText('December 2026')).toBeTruthy();
    expect(screen.queryByText('December 8, 2026')).toBeNull();
    expect(screen.queryByText(/Who it affects:/i)).toBeNull();

    const bullets = details.querySelectorAll('ul > li');
    expect(bullets).toHaveLength(2);
    expect(bullets[0].textContent).toBe('Two-step sign-in required for everyone');
    expect(bullets[1].textContent).toBe('Firm run board, client dashboard and team access');
  });

  it('opens and scrolls to the matching Earlier changes details when hash-linked with #note-<summaryId>', async () => {
    const scrolledIds: string[] = [];
    const scrollIntoViewMock = vi.fn(function (this: Element) {
      scrolledIds.push(this.id);
    });
    Element.prototype.scrollIntoView = scrollIntoViewMock;

    listMock.mockResolvedValue({
      release_notes: [],
      earlier_changes: [
        {
          id: 151,
          title: 'November 2026',
          what_changed: '• Earlier November improvement',
          why: 'November roundup.',
          where_label: null,
          where_path: null,
          who_it_affects: 'Firm staff',
          audience: 'firm_staff',
          category: 'summary',
          released_on: '2026-11-30',
          published_at: '2026-11-30T00:00:00Z',
          major: false,
          unread: false,
          screenshots: [],
        },
        {
          id: 152,
          title: 'December 2026',
          what_changed: '• Highlighted December improvement',
          why: 'December roundup.',
          where_label: null,
          where_path: null,
          who_it_affects: 'Firm staff',
          audience: 'firm_staff',
          category: 'summary',
          released_on: '2026-12-08',
          published_at: '2026-12-08T00:00:00Z',
          major: false,
          unread: false,
          screenshots: [],
        },
      ],
      pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 1, has_more: true },
      unread_count: 0,
      snapshot_unread_note_ids: [],
    });

    render(<MemoryRouter initialEntries={['/app/whats-new#note-152']}><WhatsNew /></MemoryRouter>);

    const otherDetails = await screen.findByTestId('earlier-change-151') as HTMLDetailsElement;
    const targetDetails = screen.getByTestId('earlier-change-152') as HTMLDetailsElement;

    expect(otherDetails.open).toBe(false);
    expect(targetDetails.tagName).toBe('DETAILS');
    expect(targetDetails.id).toBe('note-152');
    expect(targetDetails.open).toBe(true);
    expect(targetDetails.className).toContain('bg-primary-50/40');
    await waitFor(() => expect(scrollIntoViewMock).toHaveBeenCalledTimes(1));
    expect(scrolledIds).toEqual(['note-152']);
    expect(listMock).toHaveBeenCalledTimes(1);
  });

  it('renders release notes with plain-language fields, Take me there button, Earlier changes, and marks read', async () => {
    const payload: ReleaseNotesIndexResponse = {
      release_notes: [
        {
          id: 201,
          title: 'Faster remittance check-off',
          what_changed: 'You can now mark a remittance as paid directly from the queue.',
          why: 'Saves extra clicks when recording weekly tax deposits.',
          where_label: 'Remittance Queue',
          where_path: '/app/remittance-queue',
          who_it_affects: 'Firm staff using Remittance queue',
          audience: 'firm_staff',
          category: 'new',
          released_on: '2026-12-08',
          published_at: '2026-12-08T03:00:00Z',
          major: true,
          unread: true,
          screenshots: [],
        },
        {
          id: 200,
          title: 'Company policies moved to one screen',
          what_changed: 'Policy versions and employee sign-offs now live on one page.',
          why: 'Makes it easier to see who still needs to sign.',
          where_label: 'Company Policies',
          where_path: '/companies/:companyId/policies',
          who_it_affects: 'Firm staff using Policies',
          audience: 'firm_staff',
          category: 'moved',
          released_on: '2026-12-04',
          published_at: '2026-12-04T03:00:00Z',
          major: false,
          unread: false,
          screenshots: [],
        },
      ],
      earlier_changes: [
        {
          id: 150,
          title: 'November 2026 summary',
          what_changed: 'Added clearer pay run previews and faster document uploads.',
          why: 'Roundup of improvements shipped in November.',
          where_label: null,
          where_path: null,
          who_it_affects: 'Firm staff',
          audience: 'firm_staff',
          category: 'summary',
          released_on: '2026-11-30',
          published_at: '2026-11-30T23:00:00Z',
          major: false,
          unread: false,
          screenshots: [],
        },
      ],
      pagination: { page: 1, per_page: 20, total_count: 2, total_pages: 1, has_more: false },
      unread_count: 1,
      snapshot_unread_note_ids: [201],
    };
    const markReadResp: ReleaseNotesMarkReadResponse = {
      unread_count: 0,
      has_unread: false,
      major_note: null,
    };
    listMock.mockResolvedValue(payload);
    markReadMock.mockResolvedValue(markReadResp);

    render(<MemoryRouter><WhatsNew /></MemoryRouter>);

    expect(await screen.findByText('Faster remittance check-off')).toBeTruthy();
    expect(screen.getByText('December 8, 2026')).toBeTruthy();
    expect(screen.getByText('New')).toBeTruthy();
    expect(screen.getByText('New').className).toContain('text-[15px]');
    expect(screen.getByText('New for you').className).toContain('text-[15px]');
    expect(screen.getByText('Moved')).toBeTruthy();
    expect(screen.getByText('You can now mark a remittance as paid directly from the queue.')).toBeTruthy();
    expect(screen.getByText('Saves extra clicks when recording weekly tax deposits.')).toBeTruthy();
    expect(screen.getByText('Firm staff using Remittance queue')).toBeTruthy();

    const unreadCard = screen.getByTestId('release-note-201');
    expect(unreadCard.className).toContain('border-primary-300');
    expect(unreadCard.className).toContain('scroll-mt-24');
    const readCard = screen.getByTestId('release-note-200');
    expect(readCard.className).toContain('border-neutral-200');

    const firstLink = screen.getByRole('link', { name: 'Take me there: Remittance Queue' });
    expect(firstLink.getAttribute('href')).toBe('/app/remittance-queue');
    expect(firstLink.className).toContain('rounded-full');

    const scopedLink = screen.getByRole('link', { name: 'Take me there: Company Policies' });
    expect(scopedLink.getAttribute('href')).toBe('/companies/42/policies');

    expect(screen.getByRole('heading', { name: 'Earlier changes' })).toBeTruthy();
    expect(screen.getByText('November 2026 summary')).toBeTruthy();

    await waitFor(() => expect(markReadMock).toHaveBeenCalledWith({ note_ids: [201] }, undefined));
  });

  it('loads the next page when Show older updates is clicked', async () => {
    listMock
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 301,
            title: 'Page one note',
            what_changed: 'First page detail.',
            why: 'Reason one.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'changed',
            released_on: '2026-12-08',
            published_at: '2026-12-08T03:00:00Z',
            major: false,
            unread: false,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 1, per_page: 1, total_count: 2, total_pages: 2, has_more: true },
        unread_count: 1,
        snapshot_unread_note_ids: [300],
      })
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 300,
            title: 'Page two note',
            what_changed: 'Second page detail.',
            why: 'Reason two.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'fixed',
            released_on: '2026-12-01',
            published_at: '2026-12-01T03:00:00Z',
            major: false,
            unread: true,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 2, per_page: 1, total_count: 2, total_pages: 2, has_more: false },
        unread_count: 0,
      });
    markReadMock.mockResolvedValue({
      unread_count: 0,
      has_unread: false,
      major_note: null,
    });

    render(<MemoryRouter><WhatsNew /></MemoryRouter>);

    expect(await screen.findByText('Page one note')).toBeTruthy();
    await waitFor(() => expect(markReadMock).toHaveBeenCalledWith({ note_ids: [300] }, undefined));
    fireEvent.click(screen.getByRole('button', { name: 'Show older updates' }));
    expect(await screen.findByText('Page two note')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Show older updates' })).toBeNull();
    expect(markReadMock).toHaveBeenCalledTimes(1);
  });

  it('auto-pages until a hash-linked major note is found and scrolls to it', async () => {
    const scrollIntoViewMock = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoViewMock;

    listMock
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 501,
            title: 'Newer non-major note',
            what_changed: 'Detail 1.',
            why: 'Reason 1.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'changed',
            released_on: '2026-12-08',
            published_at: '2026-12-08T03:00:00Z',
            major: false,
            unread: false,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 1, per_page: 1, total_count: 3, total_pages: 3, has_more: true },
        unread_count: 1,
        snapshot_unread_note_ids: [500],
      })
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 500,
            title: 'Older linked major note',
            what_changed: 'Major change detail.',
            why: 'Major reason.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'new',
            released_on: '2026-12-02',
            published_at: '2026-12-02T03:00:00Z',
            major: true,
            unread: true,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 2, per_page: 1, total_count: 3, total_pages: 3, has_more: true },
        unread_count: 1,
      });
    markReadMock.mockResolvedValue({
      unread_count: 0,
      has_unread: false,
      major_note: null,
    });

    render(<MemoryRouter initialEntries={['/app/whats-new#note-500']}><WhatsNew /></MemoryRouter>);

    expect(await screen.findByText('Older linked major note')).toBeTruthy();
    await waitFor(() => expect(scrollIntoViewMock).toHaveBeenCalledTimes(1));
    // Stops auto-paging once the target is loaded even though page 3 still exists.
    expect(listMock).toHaveBeenCalledTimes(2);
    const highlightedCard = screen.getByTestId('release-note-500');
    expect(highlightedCard.className).toContain('border-primary-500');
    expect(highlightedCard.className).toContain('scroll-mt-24');
    expect(highlightedCard.className).toContain('lg:scroll-mt-32');
  });

  it('stops auto-paging when has_more is false and the banner target never appears', async () => {
    const scrollIntoViewMock = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoViewMock;

    listMock
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 601,
            title: 'First page update',
            what_changed: 'Detail 1.',
            why: 'Reason 1.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'changed',
            released_on: '2026-12-08',
            published_at: '2026-12-08T03:00:00Z',
            major: false,
            unread: false,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 1, per_page: 1, total_count: 2, total_pages: 2, has_more: true },
        unread_count: 0,
        snapshot_unread_note_ids: [],
      })
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 600,
            title: 'Last page update',
            what_changed: 'Detail 2.',
            why: 'Reason 2.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'fixed',
            released_on: '2026-12-01',
            published_at: '2026-12-01T03:00:00Z',
            major: false,
            unread: false,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 2, per_page: 1, total_count: 2, total_pages: 2, has_more: false },
        unread_count: 0,
      });

    render(<MemoryRouter initialEntries={['/app/whats-new#note-999']}><WhatsNew /></MemoryRouter>);

    expect(await screen.findByText('Last page update')).toBeTruthy();
    await waitFor(() => expect(listMock).toHaveBeenCalledTimes(2));
    expect(listMock).toHaveBeenNthCalledWith(1, { page: 1, per_page: 20 }, undefined);
    expect(listMock).toHaveBeenNthCalledWith(2, { page: 2, per_page: 20 }, undefined);
    expect(scrollIntoViewMock).not.toHaveBeenCalled();
    expect(markReadMock).not.toHaveBeenCalled();
  });

  it('keeps the page-1 mark-read response when page-2 auto-paging starts and only marks read once per load', async () => {
    const scrollIntoViewMock = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoViewMock;

    let resolveMarkRead!: (value: ReleaseNotesMarkReadResponse) => void;
    markReadMock.mockImplementation(
      () => new Promise<ReleaseNotesMarkReadResponse>((resolve) => {
        resolveMarkRead = resolve;
      }),
    );

    const events: ReleaseNotesChangedDetail[] = [];
    const onChanged = (event: Event) => {
      const custom = event as CustomEvent<ReleaseNotesChangedDetail | undefined>;
      if (custom.detail) events.push(custom.detail);
    };
    window.addEventListener(RELEASE_NOTES_CHANGED_EVENT, onChanged);

    listMock
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 701,
            title: 'Newest update',
            what_changed: 'Detail 1.',
            why: 'Reason 1.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'changed',
            released_on: '2026-12-08',
            published_at: '2026-12-08T03:00:00Z',
            major: false,
            unread: true,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 1, per_page: 1, total_count: 2, total_pages: 2, has_more: true },
        unread_count: 2,
        snapshot_unread_note_ids: [701, 700],
      })
      .mockResolvedValueOnce({
        release_notes: [
          {
            id: 700,
            title: 'Older major update',
            what_changed: 'Detail 2.',
            why: 'Reason 2.',
            where_label: null,
            where_path: null,
            who_it_affects: 'Firm staff',
            audience: 'firm_staff',
            category: 'new',
            released_on: '2026-12-02',
            published_at: '2026-12-02T03:00:00Z',
            major: true,
            unread: true,
            screenshots: [],
          },
        ],
        earlier_changes: [],
        pagination: { page: 2, per_page: 1, total_count: 2, total_pages: 2, has_more: false },
        unread_count: 2,
      });

    try {
      render(<MemoryRouter initialEntries={['/app/whats-new#note-700']}><WhatsNew /></MemoryRouter>);

      // Wait until page 2 auto-paging has both started and finished while page-1 markRead is still in flight.
      expect(await screen.findByText('Older major update')).toBeTruthy();
      expect(markReadMock).toHaveBeenCalledTimes(1);
      expect(markReadMock).toHaveBeenCalledWith({ note_ids: [701, 700] }, undefined);
      expect(events).toHaveLength(0);

      // Resolving page-1 markRead after page 2 loaded still broadcasts the cleared unread summary.
      resolveMarkRead({
        unread_count: 0,
        has_unread: false,
        major_note: null,
      });

      await waitFor(() => expect(events).toHaveLength(1));
      expect(events[0].summary).toEqual({
        unread_count: 0,
        has_unread: false,
        major_note: null,
      });
    } finally {
      window.removeEventListener(RELEASE_NOTES_CHANGED_EVENT, onChanged);
    }
  });

  it('renders private authenticated screenshots with alt text and rejects untrusted external URLs', async () => {
    const createObjectURLSpy = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:private-shot-1');
    const revokeObjectURLSpy = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);
    fetchScreenshotBlobMock.mockResolvedValue(new Blob(['png'], { type: 'image/png' }));

    listMock.mockResolvedValue({
      release_notes: [
        {
          id: 401,
          title: 'Note with private and untrusted screenshots',
          what_changed: 'Details.',
          why: 'Reason.',
          where_label: null,
          where_path: null,
          who_it_affects: 'Firm staff',
          audience: 'firm_staff',
          category: 'new',
          released_on: '2026-12-08',
          published_at: '2026-12-08T03:00:00Z',
          major: false,
          unread: false,
          screenshots: [
            { id: 11, url: '/api/v1/release_notes/401/screenshots/11', caption: 'Demo company summary screen' },
            { id: 12, url: 'https://evil.example/pixel.png', caption: 'Untrusted external URL' },
          ],
        },
      ],
      earlier_changes: [],
      pagination: { page: 1, per_page: 20, total_count: 1, total_pages: 1, has_more: false },
      unread_count: 0,
    });

    const { unmount } = render(<MemoryRouter><WhatsNew /></MemoryRouter>);

    expect(await screen.findByText('Note with private and untrusted screenshots')).toBeTruthy();
    const img = await screen.findByAltText('Demo company summary screen');
    expect(img.getAttribute('src')).toBe('blob:private-shot-1');
    expect(fetchScreenshotBlobMock).toHaveBeenCalledTimes(1);
    expect(fetchScreenshotBlobMock).toHaveBeenCalledWith('/api/v1/release_notes/401/screenshots/11', undefined);
    expect(screen.queryByAltText('Untrusted external URL')).toBeNull();

    unmount();
    expect(createObjectURLSpy).toHaveBeenCalledTimes(1);
    expect(revokeObjectURLSpy).toHaveBeenCalledWith('blob:private-shot-1');
  });

  it('rejects external or protocol-relative paths in resolveReleaseNotePath', () => {
    expect(resolveReleaseNotePath('/pay-periods', 42)).toBe('/pay-periods');
    expect(resolveReleaseNotePath('/companies/:companyId/policies', 42)).toBe('/companies/42/policies');
    expect(resolveReleaseNotePath('/companies/:companyId/policies', null)).toBeNull();
    expect(resolveReleaseNotePath('https://evil.example', 42)).toBeNull();
    expect(resolveReleaseNotePath('//evil.example/path', 42)).toBeNull();
    expect(resolveReleaseNotePath('javascript:alert(1)', 42)).toBeNull();
  });

  it('deduplicates Client portal users using Client Portal in who-it-affects helpers', () => {
    expect(
      resolveReleaseNoteWhoItAffects(
        { audience: 'client_portal', module_switch_key: 'client_portal_enabled' },
        {
          module_switch_keys: [{ key: 'client_portal_enabled', label: 'Client Portal' }],
          platform_module_keys: [],
          required_capabilities: [],
        },
      ),
    ).toBe('Client portal users');
    expect(formatReleaseNoteWhoItAffects('Client portal users using Client Portal')).toBe('Client portal users');
    expect(formatReleaseNoteWhoItAffects('Firm staff using Client Portal')).toBe('Firm staff using Client Portal');
  });
});

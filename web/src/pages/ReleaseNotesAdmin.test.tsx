// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ReleaseNotesAdmin } from './ReleaseNotesAdmin';
import { ApiError } from '@/services/api';
import {
  adminReleaseNotesApi,
  releaseNotesApi,
  type AdminReleaseNoteItem,
  type ReleaseNoteGateOptions,
} from '@/services/release-notes-api';

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, actions }: { title: string; actions?: React.ReactNode }) => (
    <header>
      <h1>{title}</h1>
      {actions}
    </header>
  ),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 7,
    activeOrganizationId: 1,
    companies: [],
    activeCompany: null,
  }),
}));

vi.mock('@/services/release-notes-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/release-notes-api')>();
  return {
    ...actual,
    releaseNotesApi: {
      ...actual.releaseNotesApi,
      fetchScreenshotBlob: vi.fn(),
    },
    adminReleaseNotesApi: {
      list: vi.fn(),
      create: vi.fn(),
      update: vi.fn(),
      destroy: vi.fn(),
      approve: vi.fn(),
      publish: vi.fn(),
      unpublish: vi.fn(),
      uploadScreenshot: vi.fn(),
      deleteScreenshot: vi.fn(),
    },
  };
});

const GATE_OPTIONS: ReleaseNoteGateOptions = {
  module_switch_keys: [
    { key: 'client_portal_enabled', label: 'Client Portal' },
    { key: 'hr.checklists', label: 'Staff checklists' },
  ],
  platform_module_keys: [
    { key: 'company.timekeeping', label: 'Timekeeping' },
    { key: 'org.firm_ops', label: 'Firm Operations' },
  ],
  required_capabilities: [
    { key: 'manage_platform', label: 'Manage platform (Platform administrators)', audience_label: 'Platform administrators' },
    { key: 'manage_organization', label: 'Manage organization (Firm administrators)', audience_label: 'Firm administrators' },
  ],
};

function makeNote(overrides: Partial<AdminReleaseNoteItem> = {}): AdminReleaseNoteItem {
  return {
    id: 1,
    external_key: null,
    title: 'Clearer payroll summary',
    what_changed: 'Added totals before committing payroll.',
    why: 'Helps reviewers verify numbers in one pass.',
    where_label: 'Open Pay Periods',
    where_path: '/pay-periods',
    who_it_affects: null,
    resolved_who_it_affects: 'Firm staff',
    audience: 'firm_staff',
    category: 'new',
    released_on: '2026-12-08',
    status: 'draft',
    published_at: null,
    approved_at: null,
    approved_by_id: null,
    approved_by_name: null,
    created_by_name: 'Pat Admin',
    updated_by_name: 'Pat Admin',
    published_by_name: null,
    module_switch_key: null,
    platform_module_key: null,
    required_capability: null,
    major: false,
    screenshots: [],
    lock_version: 0,
    created_at: '2026-12-08T01:00:00Z',
    updated_at: '2026-12-08T01:00:00Z',
    ...overrides,
  };
}

beforeEach(() => {
  vi.clearAllMocks();
  vi.mocked(releaseNotesApi.fetchScreenshotBlob).mockResolvedValue(new Blob(['png'], { type: 'image/png' }));
  vi.stubGlobal('URL', {
    ...URL,
    createObjectURL: vi.fn(() => 'blob:mock-preview'),
    revokeObjectURL: vi.fn(),
  });
});

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

describe('ReleaseNotesAdmin', () => {
  it('lists drafts, approved, and published notes and filters by status and audience', async () => {
    const user = userEvent.setup();
    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [
        makeNote({ id: 1, title: 'Staff draft update', status: 'draft', audience: 'firm_staff' }),
        makeNote({
          id: 2,
          title: 'Approved client update',
          status: 'approved',
          audience: 'client_portal',
          approved_at: '2026-12-08T02:00:00Z',
          approved_by_name: 'Super Admin',
        }),
        makeNote({
          id: 3,
          title: 'Live staff update',
          status: 'published',
          audience: 'firm_staff',
          published_at: '2026-12-08T03:00:00Z',
        }),
      ],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Staff draft update')).toBeTruthy();
    expect(screen.getByText('Approved client update')).toBeTruthy();
    expect(screen.getByText('Live staff update')).toBeTruthy();

    await user.click(screen.getByRole('tab', { name: /Approved \(1\)/i }));
    expect(screen.getByText('Approved client update')).toBeTruthy();
    expect(screen.queryByText('Staff draft update')).toBeNull();

    await user.click(screen.getByRole('tab', { name: /All \(3\)/i }));
    await user.selectOptions(screen.getByLabelText('Audience'), 'client_portal');
    expect(screen.getByText('Approved client update')).toBeTruthy();
    expect(screen.queryByText('Live staff update')).toBeNull();
  });

  it('renders a live preview matching What’s new while creating a draft note', async () => {
    const user = userEvent.setup();
    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.create).mockResolvedValue({
      release_note: makeNote({
        id: 10,
        title: 'Faster check alignment',
        what_changed: 'Saved alignment stays pinned per printer.',
        why: 'Avoids re-entering offsets before printing checks.',
        where_label: 'Open Printer Settings',
        where_path: '/check-settings',
        module_switch_key: 'hr.checklists',
      }),
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    await screen.findByText('No release notes match the current filter.');
    await user.click(screen.getByRole('button', { name: /New release note/i }));

    await user.type(screen.getByLabelText('Title'), 'Faster check alignment');
    await user.type(screen.getByLabelText('What changed'), 'Saved alignment stays pinned per printer.');
    await user.type(screen.getByLabelText('Why'), 'Avoids re-entering offsets before printing checks.');
    await user.type(screen.getByLabelText('Where label (optional)'), 'Open Printer Settings');
    await user.type(screen.getByLabelText('Where path (optional)'), '/check-settings');
    await user.selectOptions(screen.getByLabelText('Feature switch'), 'hr.checklists');

    const preview = screen.getByTestId('release-note-preview-card');
    expect(within(preview).getByText('Faster check alignment')).toBeTruthy();
    expect(within(preview).getByText('Saved alignment stays pinned per printer.')).toBeTruthy();
    expect(within(preview).getByText('Avoids re-entering offsets before printing checks.')).toBeTruthy();
    expect(within(preview).getByText(/Firm staff using Staff checklists/i)).toBeTruthy();
    expect(within(preview).getByText(/Open Printer Settings/i)).toBeTruthy();

    await user.selectOptions(screen.getByLabelText('Staff capability'), 'manage_platform');
    expect(within(preview).getByText(/Platform administrators using Staff checklists/i)).toBeTruthy();

    await user.selectOptions(screen.getByLabelText('Feature switch'), '');
    expect(within(preview).getByText(/Platform administrators/i)).toBeTruthy();

    await user.selectOptions(screen.getByLabelText('Staff capability'), '');
    await user.selectOptions(screen.getByLabelText('Feature switch'), 'hr.checklists');

    await user.click(screen.getByRole('button', { name: 'Create draft' }));
    await waitFor(() => {
      expect(adminReleaseNotesApi.create).toHaveBeenCalledWith(
        expect.objectContaining({
          title: 'Faster check alignment',
          what_changed: 'Saved alignment stays pinned per printer.',
          why: 'Avoids re-entering offsets before printing checks.',
          where_label: 'Open Printer Settings',
          where_path: '/check-settings',
          module_switch_key: 'hr.checklists',
        }),
      );
    });
  });

  it('allows super admins to approve, publish, and unpublish client notes while restricting org admins from approving', async () => {
    const user = userEvent.setup();
    const clientDraft = makeNote({
      id: 21,
      title: 'Client upload improvements',
      audience: 'client_portal',
      status: 'draft',
    });
    const clientApproved = makeNote({
      ...clientDraft,
      status: 'approved',
      approved_at: '2026-12-08T04:00:00Z',
      approved_by_name: 'Leon Super',
    });
    const clientPublished = makeNote({
      ...clientApproved,
      status: 'published',
      published_at: '2026-12-08T05:00:00Z',
    });

    // Org admin cannot approve and cannot publish unapproved client note
    vi.mocked(adminReleaseNotesApi.list).mockResolvedValueOnce({
      release_notes: [clientDraft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: false },
    });

    const { unmount } = render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const orgCard = await screen.findByTestId('admin-release-note-21');
    expect(within(orgCard).queryByRole('button', { name: 'Approve' })).toBeNull();
    expect((within(orgCard).getByRole('button', { name: 'Publish' }) as HTMLButtonElement).disabled).toBe(true);
    unmount();

    // Super admin can approve, then publish, then unpublish
    vi.mocked(adminReleaseNotesApi.list).mockResolvedValueOnce({
      release_notes: [clientDraft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.approve).mockResolvedValue({ release_note: clientApproved });
    vi.mocked(adminReleaseNotesApi.publish).mockResolvedValue({ release_note: clientPublished });
    vi.mocked(adminReleaseNotesApi.unpublish).mockResolvedValue({ release_note: clientDraft });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const superCard = await screen.findByTestId('admin-release-note-21');
    await user.click(within(superCard).getByRole('button', { name: 'Approve' }));
    await waitFor(() => expect(adminReleaseNotesApi.approve).toHaveBeenCalledWith(21, 0));

    await user.click(within(screen.getByTestId('admin-release-note-21')).getByRole('button', { name: 'Publish' }));
    await waitFor(() => expect(adminReleaseNotesApi.publish).toHaveBeenCalledWith(21));

    await user.click(within(screen.getByTestId('admin-release-note-21')).getByRole('button', { name: 'Unpublish' }));
    await waitFor(() => expect(adminReleaseNotesApi.unpublish).toHaveBeenCalledWith(21));
  });

  it('shows stale-version conflict message and refreshes the note when approve returns 409', async () => {
    const user = userEvent.setup();
    const staleDraft = makeNote({
      id: 44,
      title: 'Initial draft copy',
      audience: 'client_portal',
      status: 'draft',
      lock_version: 2,
    });
    const refreshedDraft = makeNote({
      ...staleDraft,
      title: 'Updated draft copy from another admin',
      lock_version: 3,
    });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [staleDraft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.approve).mockRejectedValueOnce(
      new ApiError('This note changed since you opened it, review it again', 409, undefined, {
        code: 'stale_release_note',
        release_note: refreshedDraft,
      }),
    );

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const card = await screen.findByTestId('admin-release-note-44');
    await user.click(within(card).getByRole('button', { name: 'Approve' }));

    await waitFor(() => expect(adminReleaseNotesApi.approve).toHaveBeenCalledWith(44, 2));
    expect(await screen.findByText('This note changed since you opened it, review it again')).toBeTruthy();
    expect(await screen.findByText('Updated draft copy from another admin')).toBeTruthy();
  });

  it('requires alt text caption to upload a private screenshot and allows removing it', async () => {
    const user = userEvent.setup();
    const draft = makeNote({ id: 30, title: 'Demo screenshot test' });
    const withScreenshot = makeNote({
      ...draft,
      screenshots: [
        {
          id: 99,
          caption: 'Demo pay period checklist screen',
          url: '/api/v1/admin/release_notes/30/screenshots/99',
          original_filename: 'demo-checklist.png',
          byte_size: 4096,
        },
      ],
    });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [draft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.uploadScreenshot).mockResolvedValue({
      release_note: withScreenshot,
      screenshot_id: 99,
    });
    vi.mocked(adminReleaseNotesApi.deleteScreenshot).mockResolvedValue({
      release_note: draft,
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const card = await screen.findByTestId('admin-release-note-30');
    await user.click(within(card).getByRole('button', { name: 'Edit' }));

    const fileInput = screen.getByLabelText(/Screenshot image/i) as HTMLInputElement;
    const pngFile = new File(['png-bytes'], 'demo-checklist.png', { type: 'image/png' });
    fireEvent.change(fileInput, { target: { files: [pngFile] } });

    const uploadButton = screen.getByRole('button', { name: /Upload screenshot/i }) as HTMLButtonElement;
    expect(uploadButton.disabled).toBe(true);

    await user.type(screen.getByLabelText(/Caption \/ alt text/i), 'Demo pay period checklist screen');
    expect(uploadButton.disabled).toBe(false);

    await user.click(uploadButton);
    await waitFor(() => {
      expect(adminReleaseNotesApi.uploadScreenshot).toHaveBeenCalledWith(
        30,
        pngFile,
        'Demo pay period checklist screen',
      );
    });

    const preview = screen.getByTestId('release-note-preview-card');
    expect(await within(preview).findByAltText('Demo pay period checklist screen')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: /Remove/i }));
    await waitFor(() => expect(adminReleaseNotesApi.deleteScreenshot).toHaveBeenCalledWith(30, 99));
  });
});

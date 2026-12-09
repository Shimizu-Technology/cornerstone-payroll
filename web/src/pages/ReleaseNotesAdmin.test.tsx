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

const companyState = vi.hoisted(() => ({
  activeCompanyId: 7 as number | null,
  activeOrganizationId: 1 as number | null,
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: companyState.activeCompanyId,
    activeOrganizationId: companyState.activeOrganizationId,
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
  companyState.activeCompanyId = 7;
  companyState.activeOrganizationId = 1;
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
        makeNote({ id: 1, title: 'Staff draft update', status: 'draft', audience: 'firm_staff', external_key: '2026-12-staff-draft' }),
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
    expect(within(screen.getByTestId('admin-release-note-1')).getByText(/Key: 2026-12-staff-draft/)).toBeTruthy();
    expect(screen.getByText('Approved client update')).toBeTruthy();
    expect(screen.getByText('Live staff update')).toBeTruthy();

    const filterGroup = screen.getByRole('group', { name: 'Filter by status' });
    const approvedButton = within(filterGroup).getByRole('button', { name: /Approved \(1\)/i });
    const allButton = within(filterGroup).getByRole('button', { name: /All \(3\)/i });
    expect(allButton.getAttribute('aria-pressed')).toBe('true');
    expect(approvedButton.getAttribute('aria-pressed')).toBe('false');

    await user.click(approvedButton);
    expect(approvedButton.getAttribute('aria-pressed')).toBe('true');
    expect(screen.getByText('Approved client update')).toBeTruthy();
    expect(screen.queryByText('Staff draft update')).toBeNull();

    await user.click(allButton);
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
    await waitFor(() => expect(adminReleaseNotesApi.publish).toHaveBeenCalledWith(21, 0));

    await user.click(within(screen.getByTestId('admin-release-note-21')).getByRole('button', { name: 'Unpublish' }));
    await waitFor(() => expect(adminReleaseNotesApi.unpublish).toHaveBeenCalledWith(21, 0));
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

    await user.type(screen.getByLabelText(/Image description/i), 'Demo pay period checklist screen');
    expect(uploadButton.disabled).toBe(false);

    await user.click(uploadButton);
    await waitFor(() => {
      expect(adminReleaseNotesApi.uploadScreenshot).toHaveBeenCalledWith(
        30,
        pngFile,
        'Demo pay period checklist screen',
        0,
      );
    });

    const preview = screen.getByTestId('release-note-preview-card');
    expect(await within(preview).findByAltText('Demo pay period checklist screen')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: /Remove/i }));
    await waitFor(() => expect(adminReleaseNotesApi.deleteScreenshot).toHaveBeenCalledWith(30, 99, 0));
  });

  it('ignores late save, create, and screenshot responses for a different or closed editor session', async () => {
    const user = userEvent.setup();
    const noteA = makeNote({ id: 101, title: 'Note A original', lock_version: 1 });
    const noteB = makeNote({ id: 102, title: 'Note B original', lock_version: 2 });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [noteA, noteB],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    let resolveSaveA!: (value: { release_note: AdminReleaseNoteItem }) => void;
    vi.mocked(adminReleaseNotesApi.update).mockImplementationOnce(
      () => new Promise((resolve) => { resolveSaveA = resolve; }),
    );

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    // 1) Save note A, switch to note B before A resolves -> B's form must stay on B
    await user.click(within(await screen.findByTestId('admin-release-note-101')).getByRole('button', { name: 'Edit' }));
    const titleInput = screen.getByLabelText('Title') as HTMLInputElement;
    await user.clear(titleInput);
    await user.type(titleInput, 'Note A saved');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    await user.click(within(screen.getByTestId('admin-release-note-102')).getByRole('button', { name: 'Edit' }));
    expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('Note B original');

    resolveSaveA({ release_note: { ...noteA, title: 'Note A saved', lock_version: 2 } });

    await waitFor(() => {
      expect(within(screen.getByTestId('admin-release-note-101')).getByText('Note A saved')).toBeTruthy();
    });
    expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('Note B original');

    // 2) Start screenshot upload on note B, switch to note A and select a file/caption before B resolves
    let resolveUploadB!: (value: { release_note: AdminReleaseNoteItem; screenshot_id: number }) => void;
    vi.mocked(adminReleaseNotesApi.uploadScreenshot).mockImplementationOnce(
      () => new Promise((resolve) => { resolveUploadB = resolve; }),
    );

    const fileB = new File(['b'], 'b.png', { type: 'image/png' });
    fireEvent.change(screen.getByLabelText(/Screenshot image/i), { target: { files: [fileB] } });
    await user.type(screen.getByLabelText(/Image description/i), 'Caption B');
    await user.click(screen.getByRole('button', { name: /Upload screenshot/i }));

    await user.click(within(screen.getByTestId('admin-release-note-101')).getByRole('button', { name: 'Edit' }));
    const fileA = new File(['a'], 'a.png', { type: 'image/png' });
    fireEvent.change(screen.getByLabelText(/Screenshot image/i), { target: { files: [fileA] } });
    await user.type(screen.getByLabelText(/Image description/i), 'Caption A pending');

    resolveUploadB({
      release_note: {
        ...noteB,
        lock_version: 3,
        screenshots: [{ id: 500, caption: 'Caption B', url: '/api/v1/admin/release_notes/102/screenshots/500' }],
      },
      screenshot_id: 500,
    });

    await waitFor(() => {
      expect(within(screen.getByTestId('admin-release-note-102')).getByText(/1 screenshot/i)).toBeTruthy();
    });
    // Note A's editor and screenshot selection must remain untouched
    expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('Note A saved');
    expect((screen.getByLabelText(/Image description/i) as HTMLInputElement).value).toBe('Caption A pending');

    // 3) Create draft, close editor before create resolves -> editor must stay closed
    let resolveCreate!: (value: { release_note: AdminReleaseNoteItem }) => void;
    vi.mocked(adminReleaseNotesApi.create).mockImplementationOnce(
      () => new Promise((resolve) => { resolveCreate = resolve; }),
    );

    await user.click(screen.getByRole('button', { name: /New release note/i }));
    await user.type(screen.getByLabelText('Title'), 'Late created draft');
    await user.type(screen.getByLabelText('What changed'), 'Changed');
    await user.type(screen.getByLabelText('Why'), 'Why');
    await user.click(screen.getByRole('button', { name: 'Create draft' }));
    await user.click(screen.getByRole('button', { name: 'Close editor' }));

    resolveCreate({ release_note: makeNote({ id: 103, title: 'Late created draft' }) });
    await waitFor(() => expect(screen.getByTestId('admin-release-note-103')).toBeTruthy());
    expect(screen.queryByRole('region', { name: 'Release note editor and preview' })).toBeNull();
  });

  it('refreshes both editingNote and form text after screenshot responses and stale 409 save conflicts', async () => {
    const user = userEvent.setup();
    const clientDraft = makeNote({
      id: 201,
      title: 'Original client text',
      audience: 'client_portal',
      status: 'draft',
      lock_version: 1,
    });
    const serverAfterShot = makeNote({
      ...clientDraft,
      title: 'Server updated client text',
      lock_version: 4,
      screenshots: [{ id: 88, caption: 'Updated shot', url: '/api/v1/admin/release_notes/201/screenshots/88' }],
    });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [clientDraft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.uploadScreenshot).mockResolvedValueOnce({
      release_note: serverAfterShot,
      screenshot_id: 88,
    });
    vi.mocked(adminReleaseNotesApi.approve).mockResolvedValueOnce({
      release_note: { ...serverAfterShot, status: 'approved', approved_at: '2026-12-08T06:00:00Z', lock_version: 5 },
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    await user.click(within(await screen.findByTestId('admin-release-note-201')).getByRole('button', { name: 'Edit' }));
    fireEvent.change(screen.getByLabelText(/Screenshot image/i), {
      target: { files: [new File(['png'], 'shot.png', { type: 'image/png' })] },
    });
    await user.type(screen.getByLabelText(/Image description/i), 'Updated shot');
    await user.click(screen.getByRole('button', { name: /Upload screenshot/i }));

    // Both form text and editingNote lock_version must reflect serverAfterShot
    await waitFor(() => {
      expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('Server updated client text');
    });

    await user.click(screen.getByRole('button', { name: /Approve for clients/i }));
    await waitFor(() => expect(adminReleaseNotesApi.approve).toHaveBeenCalledWith(201, 4));

    // Stale save 409 keeps the admin's typed text in the form and refreshes editorBaseNote / lock_version
    const newerServerNote = makeNote({
      ...serverAfterShot,
      title: 'Edited by someone else',
      lock_version: 7,
    });
    vi.mocked(adminReleaseNotesApi.update).mockRejectedValueOnce(
      new ApiError('This note changed since you opened it, review it again', 409, undefined, {
        code: 'stale_release_note',
        release_note: newerServerNote,
      }),
    );
    vi.mocked(adminReleaseNotesApi.update).mockResolvedValueOnce({
      release_note: { ...newerServerNote, title: 'My stale edit', lock_version: 8 },
    });

    await user.clear(screen.getByLabelText('Title'));
    await user.type(screen.getByLabelText('Title'), 'My stale edit');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(
      await screen.findByText(
        'This note changed since you opened it. Your edits are kept below. Review the latest version before saving again.',
      ),
    ).toBeTruthy();
    // Admin's typed text stays in the form while the list row shows the latest server version
    expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('My stale edit');
    expect(within(screen.getByTestId('admin-release-note-201')).getByText('Edited by someone else')).toBeTruthy();

    // Saving again uses the refreshed lock_version (7) from editorBaseNote
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    await waitFor(() => {
      expect(adminReleaseNotesApi.update).toHaveBeenLastCalledWith(
        201,
        expect.objectContaining({ title: 'My stale edit' }),
        7,
      );
    });
  });

  it('disables screenshot upload/remove and that note’s list-row actions (Unpublish, Delete, Edit) while dirty or saving', async () => {
    const user = userEvent.setup();
    const publishedWithShot = makeNote({
      id: 351,
      title: 'Published note with shot',
      status: 'published',
      published_at: '2026-12-08T05:00:00Z',
      lock_version: 3,
      screenshots: [
        {
          id: 77,
          caption: 'Existing demo shot',
          url: '/api/v1/admin/release_notes/351/screenshots/77',
          original_filename: 'demo.png',
          byte_size: 2048,
        },
      ],
    });
    const draftNote = makeNote({
      id: 352,
      title: 'Draft note',
      status: 'draft',
      lock_version: 1,
    });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [publishedWithShot, draftNote],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    let resolveSave!: (value: { release_note: AdminReleaseNoteItem }) => void;
    vi.mocked(adminReleaseNotesApi.update).mockImplementationOnce(
      () => new Promise((resolve) => { resolveSave = resolve; }),
    );

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const publishedRow = await screen.findByTestId('admin-release-note-351');
    const draftRow = screen.getByTestId('admin-release-note-352');

    await user.click(within(publishedRow).getByRole('button', { name: 'Edit' }));

    // Prepare a file + caption so Upload screenshot would otherwise be enabled
    const pngFile = new File(['png'], 'new-shot.png', { type: 'image/png' });
    fireEvent.change(screen.getByLabelText(/Screenshot image/i), { target: { files: [pngFile] } });
    await user.type(screen.getByLabelText(/Image description/i), 'New screenshot caption');

    const removeShotBtn = screen.getByRole('button', { name: /Remove/i }) as HTMLButtonElement;
    const uploadShotBtn = screen.getByRole('button', { name: /Upload screenshot/i }) as HTMLButtonElement;
    const listUnpublishBtn = within(publishedRow).getByRole('button', { name: 'Unpublish' }) as HTMLButtonElement;
    const listEditBtn = within(publishedRow).getByRole('button', { name: 'Edit' }) as HTMLButtonElement;
    const editorRegion = screen.getByRole('region', { name: 'Release note editor and preview' });
    const editorUnpublishBtn = within(editorRegion).getByRole('button', { name: 'Unpublish' }) as HTMLButtonElement;

    expect(removeShotBtn.disabled).toBe(false);
    expect(uploadShotBtn.disabled).toBe(false);
    expect(listUnpublishBtn.disabled).toBe(false);
    expect(editorUnpublishBtn.disabled).toBe(false);

    // Dirty the note -> screenshot actions + editor/list Unpublish + that note's list Edit disable
    await user.type(screen.getByLabelText('Title'), ' edited');
    expect(removeShotBtn.disabled).toBe(true);
    expect(removeShotBtn.title).toBe('Save or discard your changes first');
    expect(uploadShotBtn.disabled).toBe(true);
    expect(uploadShotBtn.title).toBe('Save or discard your changes first');
    expect(listUnpublishBtn.disabled).toBe(true);
    expect(listUnpublishBtn.title).toBe('Save or discard your changes first');
    expect(editorUnpublishBtn.disabled).toBe(true);
    expect(editorUnpublishBtn.title).toBe('Save or discard your changes first');
    expect(listEditBtn.disabled).toBe(true);
    expect(listEditBtn.title).toBe('Save or discard your changes first');

    // Other rows remain actionable
    expect((within(draftRow).getByRole('button', { name: 'Delete' }) as HTMLButtonElement).disabled).toBe(false);

    // Saving (in-flight) keeps them disabled until save resolves
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(removeShotBtn.disabled).toBe(true);
    expect(uploadShotBtn.disabled).toBe(true);
    expect(listUnpublishBtn.disabled).toBe(true);

    resolveSave({
      release_note: { ...publishedWithShot, title: 'Published note with shot edited', lock_version: 4 },
    });
    await waitFor(() => expect(removeShotBtn.disabled).toBe(false));
    expect(uploadShotBtn.disabled).toBe(false);
    expect(listUnpublishBtn.disabled).toBe(false);

    // Editing a draft note disables its Delete button while dirty
    await user.click(within(draftRow).getByRole('button', { name: 'Edit' }));
    const draftDeleteBtn = within(draftRow).getByRole('button', { name: 'Delete' }) as HTMLButtonElement;
    expect(draftDeleteBtn.disabled).toBe(false);
    await user.type(screen.getByLabelText('Title'), ' unsaved');
    expect(draftDeleteBtn.disabled).toBe(true);
    expect(draftDeleteBtn.title).toBe('Save or discard your changes first');
  });

  it('ignores late save, create, and list-action responses after switching organizations', async () => {
    const user = userEvent.setup();
    const org1Note = makeNote({ id: 601, title: 'Org 1 original note', lock_version: 1 });
    const org2Note = makeNote({ id: 701, title: 'Org 2 note', lock_version: 1 });

    vi.mocked(adminReleaseNotesApi.list)
      .mockResolvedValueOnce({
        release_notes: [org1Note],
        gate_options: GATE_OPTIONS,
        permissions: { can_approve: true },
      })
      .mockResolvedValueOnce({
        release_notes: [org2Note],
        gate_options: GATE_OPTIONS,
        permissions: { can_approve: true },
      });

    let resolveOrg1Save!: (value: { release_note: AdminReleaseNoteItem }) => void;
    let resolveOrg1Publish!: (value: { release_note: AdminReleaseNoteItem }) => void;
    let resolveOrg1Create!: (value: { release_note: AdminReleaseNoteItem }) => void;
    vi.mocked(adminReleaseNotesApi.update).mockImplementationOnce(
      () => new Promise((resolve) => { resolveOrg1Save = resolve; }),
    );
    vi.mocked(adminReleaseNotesApi.publish).mockImplementationOnce(
      () => new Promise((resolve) => { resolveOrg1Publish = resolve; }),
    );
    vi.mocked(adminReleaseNotesApi.create).mockImplementationOnce(
      () => new Promise((resolve) => { resolveOrg1Create = resolve; }),
    );

    const { rerender } = render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const org1Row = await screen.findByTestId('admin-release-note-601');
    await user.click(within(org1Row).getByRole('button', { name: 'Publish' }));
    await user.click(within(org1Row).getByRole('button', { name: 'Edit' }));
    await user.clear(screen.getByLabelText('Title'));
    await user.type(screen.getByLabelText('Title'), 'Org 1 edited title');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    await user.click(screen.getByRole('button', { name: /New release note/i }));
    await user.type(screen.getByLabelText('Title'), 'Org 1 late created note');
    await user.type(screen.getByLabelText('What changed'), 'Created in Org 1.');
    await user.type(screen.getByLabelText('Why'), 'Must not leak to Org 2.');
    await user.click(screen.getByRole('button', { name: 'Create draft' }));

    // Switch to organization 2 before Org 1 requests resolve
    companyState.activeOrganizationId = 2;
    rerender(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    expect(await screen.findByTestId('admin-release-note-701')).toBeTruthy();
    expect(screen.queryByTestId('admin-release-note-601')).toBeNull();

    // Late Org 1 responses resolve after switching to Org 2 -> must NOT land in Org 2's list
    resolveOrg1Save({ release_note: { ...org1Note, title: 'Org 1 edited title', lock_version: 2 } });
    resolveOrg1Publish({ release_note: { ...org1Note, status: 'published', lock_version: 3 } });
    resolveOrg1Create({ release_note: makeNote({ id: 602, title: 'Org 1 late created note' }) });

    await waitFor(() => {
      expect(screen.getByTestId('admin-release-note-701')).toBeTruthy();
    });
    expect(screen.queryByTestId('admin-release-note-601')).toBeNull();
    expect(screen.queryByTestId('admin-release-note-602')).toBeNull();
    expect(screen.queryByText('Org 1 edited title')).toBeNull();
    expect(screen.queryByText('Org 1 late created note')).toBeNull();
    expect(screen.queryByText('Release note saved.')).toBeNull();
  });

  it('disables Approve and Publish in editor and list while dirty or saving and shows Save or discard your changes first', async () => {
    const user = userEvent.setup();
    const clientDraft = makeNote({
      id: 301,
      title: 'Clean client draft',
      audience: 'client_portal',
      status: 'draft',
      lock_version: 2,
    });
    const staffDraft = makeNote({
      id: 302,
      title: 'Clean staff draft',
      audience: 'firm_staff',
      status: 'draft',
      lock_version: 1,
    });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [clientDraft, staffDraft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    let resolveSave!: (value: { release_note: AdminReleaseNoteItem }) => void;
    vi.mocked(adminReleaseNotesApi.update).mockImplementationOnce(
      () => new Promise((resolve) => { resolveSave = resolve; }),
    );

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    // Open client draft, dirty the title
    const clientRow = await screen.findByTestId('admin-release-note-301');
    await user.click(within(clientRow).getByRole('button', { name: 'Edit' }));

    const editorApprove = screen.getByRole('button', { name: /Approve for clients/i }) as HTMLButtonElement;
    const listApprove = within(clientRow).getByRole('button', { name: 'Approve' }) as HTMLButtonElement;
    expect(editorApprove.disabled).toBe(false);
    expect(listApprove.disabled).toBe(false);

    await user.type(screen.getByLabelText('Title'), ' edited');
    expect(editorApprove.disabled).toBe(true);
    expect(listApprove.disabled).toBe(true);
    expect(screen.getAllByText('Save or discard your changes first').length).toBeGreaterThanOrEqual(1);

    // Discard restores clean state and re-enables
    await user.click(screen.getByRole('button', { name: 'Discard changes' }));
    expect(editorApprove.disabled).toBe(false);
    expect(listApprove.disabled).toBe(false);

    // Dirty and save (in-flight): Approve stays disabled until save resolves
    await user.type(screen.getByLabelText('Title'), ' v2');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(editorApprove.disabled).toBe(true);
    expect(listApprove.disabled).toBe(true);

    resolveSave({ release_note: { ...clientDraft, title: 'Clean client draft v2', lock_version: 3 } });
    await waitFor(() => expect(editorApprove.disabled).toBe(false));
    expect(listApprove.disabled).toBe(false);

    // Same guard applies to Publish on a firm_staff draft (both editor and list)
    const staffRow = screen.getByTestId('admin-release-note-302');
    await user.click(within(staffRow).getByRole('button', { name: 'Edit' }));
    const editorPublish = screen.getAllByRole('button', { name: 'Publish' })[0] as HTMLButtonElement;
    const listPublish = within(staffRow).getByRole('button', { name: 'Publish' }) as HTMLButtonElement;
    expect(editorPublish.disabled).toBe(false);
    expect(listPublish.disabled).toBe(false);

    await user.type(screen.getByLabelText('Title'), ' unsaved');
    expect(editorPublish.disabled).toBe(true);
    expect(listPublish.disabled).toBe(true);
    expect(screen.getAllByText('Save or discard your changes first').length).toBeGreaterThanOrEqual(1);
  });

  it('tracks pending lifecycle actions per note and refreshes row on unpublish conflict', async () => {
    const user = userEvent.setup();
    const noteA = makeNote({ id: 401, title: 'Published A', status: 'published', lock_version: 1 });
    const noteB = makeNote({ id: 402, title: 'Published B', status: 'published', lock_version: 1 });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [noteA, noteB],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    let resolveA!: (value: { release_note: AdminReleaseNoteItem }) => void;
    let rejectB!: (error: Error) => void;
    vi.mocked(adminReleaseNotesApi.unpublish)
      .mockImplementationOnce(() => new Promise((resolve) => { resolveA = resolve; }))
      .mockImplementationOnce(() => new Promise((_resolve, reject) => { rejectB = reject; }));

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const rowA = await screen.findByTestId('admin-release-note-401');
    const rowB = screen.getByTestId('admin-release-note-402');

    await user.click(within(rowA).getByRole('button', { name: 'Unpublish' }));
    await user.click(within(rowB).getByRole('button', { name: 'Unpublish' }));

    // Both rows must stay busy independently
    expect((within(rowA).getByRole('button', { name: 'Unpublish' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(rowB).getByRole('button', { name: 'Unpublish' }) as HTMLButtonElement).disabled).toBe(true);

    // Settling A must NOT clear B's busy state
    resolveA({ release_note: { ...noteA, status: 'draft', published_at: null, lock_version: 2 } });
    await waitFor(() => expect(within(rowA).getByRole('button', { name: 'Publish' })).toBeTruthy());
    expect((within(rowB).getByRole('button', { name: 'Unpublish' }) as HTMLButtonElement).disabled).toBe(true);

    // Already-unpublished conflict on B refreshes B to draft
    rejectB(
      new ApiError('Release note is not published', 409, undefined, {
        code: 'not_published',
        release_note: { ...noteB, status: 'draft', published_at: null, lock_version: 2 },
      }),
    );
    await waitFor(() => expect(within(rowB).getByRole('button', { name: 'Publish' })).toBeTruthy());
  });

  it('hides unresolved :companyId preview destination when no company is selected, resets file input on note switch, and hides empty state on load error', async () => {
    const user = userEvent.setup();
    companyState.activeCompanyId = null;

    // 1) Initial load failure must NOT render empty state
    vi.mocked(adminReleaseNotesApi.list).mockRejectedValueOnce(new Error('Network down'));

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Network down')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(screen.queryByText('No release notes match the current filter.')).toBeNull();

    // 2) Retry succeeds; test preview destination availability & file input reset
    const noteA = makeNote({
      id: 501,
      title: 'Company scoped destination',
      where_label: 'Open Policies',
      where_path: '/companies/:companyId/policies',
    });
    const noteB = makeNote({
      id: 502,
      title: 'Firm wide destination',
      where_label: 'Open Pay Periods',
      where_path: '/pay-periods',
    });
    vi.mocked(adminReleaseNotesApi.list).mockResolvedValueOnce({
      release_notes: [noteA, noteB],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    await user.click(screen.getByRole('button', { name: 'Try again' }));
    await user.click(within(await screen.findByTestId('admin-release-note-501')).getByRole('button', { name: 'Edit' }));

    // /companies/:companyId/policies cannot resolve when activeCompanyId is null -> hidden in preview
    const preview = screen.getByTestId('release-note-preview-card');
    expect(within(preview).queryByText('Take me there')).toBeNull();

    // Select a file on note A, then switch directly to note B -> native file input resets
    const fileInputA = screen.getByLabelText(/Screenshot image/i) as HTMLInputElement;
    fireEvent.change(fileInputA, { target: { files: [new File(['a'], 'a.png', { type: 'image/png' })] } });

    await user.click(within(screen.getByTestId('admin-release-note-502')).getByRole('button', { name: 'Edit' }));
    const fileInputB = screen.getByLabelText(/Screenshot image/i) as HTMLInputElement;
    expect(fileInputB).not.toBe(fileInputA);
    expect(fileInputB.value).toBe('');

    // Firm-wide destination /pay-periods IS shown in preview (non-clickable)
    const previewB = screen.getByTestId('release-note-preview-card');
    expect(within(previewB).getByText('Take me there')).toBeTruthy();
    expect(within(previewB).queryByRole('link', { name: /Take me there/i })).toBeNull();
  });

  it('hides the empty state when a later reload fails after a successful load', async () => {
    const user = userEvent.setup();
    const draftNote = makeNote({ id: 801, title: 'Only draft note', status: 'draft', lock_version: 1 });

    // 1) Initial load succeeds with 1 draft note
    vi.mocked(adminReleaseNotesApi.list)
      .mockResolvedValueOnce({
        release_notes: [draftNote],
        gate_options: GATE_OPTIONS,
        permissions: { can_approve: true },
      })
      .mockRejectedValueOnce(new Error('Reload failed'))
      .mockResolvedValueOnce({
        release_notes: [draftNote],
        gate_options: GATE_OPTIONS,
        permissions: { can_approve: true },
      });

    // 409 without a release_note triggers a reload via loadNotes()
    vi.mocked(adminReleaseNotesApi.update).mockRejectedValueOnce(new ApiError('Conflict', 409));

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const row = await screen.findByTestId('admin-release-note-801');
    await user.click(within(row).getByRole('button', { name: 'Edit' }));

    // Switch filter to Published (0) so filteredNotes is empty after a successful load
    const filterGroup = screen.getByRole('group', { name: 'Filter by status' });
    await user.click(within(filterGroup).getByRole('button', { name: /Published \(0\)/i }));
    expect(screen.getByText('No release notes match the current filter.')).toBeTruthy();

    // Trigger reload via save 409 without fresh note; reload fails -> must show error without empty state
    await user.type(screen.getByLabelText('Title'), ' edited');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    const reloadErrorText = await screen.findByText('Reload failed');
    const loadErrorAlert = reloadErrorText.closest('[role="alert"]') as HTMLElement;
    expect(loadErrorAlert).toBeTruthy();
    expect(within(loadErrorAlert).getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(screen.queryByText('No release notes match the current filter.')).toBeNull();

    // Retrying succeeds and restores empty state cleanly
    await user.click(within(loadErrorAlert).getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('No release notes match the current filter.')).toBeTruthy();
    expect(screen.queryByText('Reload failed')).toBeNull();
  });

  it('disables Save changes when clean, separates workflow actions, and guards Approve/Publish with inline guidance', async () => {
    const user = userEvent.setup();
    const clientDraft = makeNote({
      id: 901,
      title: 'Client note needing approval',
      audience: 'client_portal',
      status: 'draft',
    });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [clientDraft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const card = await screen.findByTestId('admin-release-note-901');
    expect(within(card).getByText('Approve this client note before publishing.')).toBeTruthy();

    await user.click(within(card).getByRole('button', { name: 'Edit' }));

    const saveBtn = screen.getByRole('button', { name: 'Save changes' }) as HTMLButtonElement;
    expect(saveBtn.disabled).toBe(true);
    expect(screen.getByText('All edits saved.')).toBeTruthy();

    const workflowSection = screen.getByTestId('editor-workflow-actions');
    expect(within(workflowSection).getByText('Approve this client note before publishing.')).toBeTruthy();
    expect((within(workflowSection).getByRole('button', { name: /Approve for clients/i }) as HTMLButtonElement).disabled).toBe(false);
    expect((within(workflowSection).getByRole('button', { name: 'Publish' }) as HTMLButtonElement).disabled).toBe(true);

    // Editing enables Save changes and disables workflow actions without removing the workflow section
    await user.type(screen.getByLabelText('Title'), ' updated');
    expect(saveBtn.disabled).toBe(false);
    expect((within(workflowSection).getByRole('button', { name: /Approve for clients/i }) as HTMLButtonElement).disabled).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Discard changes' }));
    expect(saveBtn.disabled).toBe(true);
    expect((within(workflowSection).getByRole('button', { name: /Approve for clients/i }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('confirms before closing or switching with unsaved changes and uses two-step inline confirmation before deleting', async () => {
    const user = userEvent.setup();
    const draftA = makeNote({ id: 911, title: 'Draft Alpha', status: 'draft', lock_version: 2 });
    const draftB = makeNote({ id: 912, title: 'Draft Beta', status: 'draft', lock_version: 1 });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [draftA, draftB],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.destroy).mockResolvedValue(undefined);

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    const cardA = await screen.findByTestId('admin-release-note-911');
    const cardB = screen.getByTestId('admin-release-note-912');

    // Clean close needs no confirmation
    await user.click(within(cardA).getByRole('button', { name: 'Edit' }));
    await user.click(screen.getByRole('button', { name: 'Close editor' }));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(screen.queryByRole('region', { name: 'Release note editor and preview' })).toBeNull();

    // Dirty close opens confirmation dialog; Keep editing preserves changes
    await user.click(within(cardA).getByRole('button', { name: 'Edit' }));
    await user.type(screen.getByLabelText('Title'), ' unsaved');
    await user.click(screen.getByRole('button', { name: 'Close editor' }));

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Discard unsaved changes?')).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Keep editing' }));
    expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('Draft Alpha unsaved');

    // Dirty switch to another note opens dialog; Discard and continue switches cleanly
    await user.click(within(cardB).getByRole('button', { name: 'Edit' }));
    const switchDialog = await screen.findByRole('dialog');
    await user.click(within(switchDialog).getByRole('button', { name: 'Discard and continue' }));
    expect((screen.getByLabelText('Title') as HTMLInputElement).value).toBe('Draft Beta');
    await user.click(screen.getByRole('button', { name: 'Close editor' }));

    // Two-step inline delete confirmation on draft card (focus, Escape, and group announcement)
    await user.click(within(cardA).getByRole('button', { name: 'Delete' }));
    expect(adminReleaseNotesApi.destroy).not.toHaveBeenCalled();

    const confirmGroup = within(cardA).getByRole('group', { name: 'Confirm deleting Draft Alpha' });
    const confirmStatus = within(confirmGroup).getByRole('status');
    expect(confirmStatus.textContent).toBe('Delete this draft permanently?');
    expect(confirmStatus.getAttribute('aria-live')).toBe('polite');
    const cancelBtn = within(confirmGroup).getByRole('button', { name: 'Cancel' });
    expect(document.activeElement).toBe(cancelBtn);

    await user.click(cancelBtn);
    expect(within(cardA).queryByText('Delete this draft permanently?')).toBeNull();
    expect(adminReleaseNotesApi.destroy).not.toHaveBeenCalled();
    expect(document.activeElement).toBe(within(cardA).getByRole('button', { name: 'Delete' }));

    // Escape cancels and returns focus to Delete
    await user.click(within(cardA).getByRole('button', { name: 'Delete' }));
    expect(document.activeElement).toBe(within(cardA).getByRole('button', { name: 'Cancel' }));
    await user.keyboard('{Escape}');
    expect(within(cardA).queryByText('Delete this draft permanently?')).toBeNull();
    expect(document.activeElement).toBe(within(cardA).getByRole('button', { name: 'Delete' }));

    await user.click(within(cardA).getByRole('button', { name: 'Delete' }));
    await user.click(within(cardA).getByRole('button', { name: 'Confirm delete' }));
    await waitFor(() => expect(adminReleaseNotesApi.destroy).toHaveBeenCalledWith(911, 2));
    expect(screen.queryByTestId('admin-release-note-911')).toBeNull();
  });

  it('previews monthly summaries with EarlierChangeSummaryItem, skips scrolling on Create draft, and toggles filter scroll fade', async () => {
    const user = userEvent.setup();
    const scrollIntoViewMock = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoViewMock;

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });
    vi.mocked(adminReleaseNotesApi.create).mockResolvedValue({
      release_note: makeNote({
        id: 950,
        title: 'December 2026',
        what_changed: '• Faster pay runs\n• Clearer reports',
        why: 'Monthly roundup.',
        where_label: 'Open Reports',
        where_path: '/reports',
        category: 'summary',
      }),
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    await screen.findByText('No release notes match the current filter.');

    // Right-edge scroll fade appears when status filter overflows and hides once scrolled to end
    const filterRow = screen.getByRole('group', { name: 'Filter by status' });
    Object.defineProperty(filterRow, 'scrollWidth', { configurable: true, value: 420 });
    Object.defineProperty(filterRow, 'clientWidth', { configurable: true, value: 340 });
    Object.defineProperty(filterRow, 'scrollLeft', { configurable: true, writable: true, value: 0 });
    fireEvent.scroll(filterRow);
    expect(screen.getByTestId('status-filter-scroll-fade')).toBeTruthy();

    Object.defineProperty(filterRow, 'scrollLeft', { configurable: true, writable: true, value: 80 });
    fireEvent.scroll(filterRow);
    expect(screen.queryByTestId('status-filter-scroll-fade')).toBeNull();

    // Opening editor scrolls once
    await user.click(screen.getByRole('button', { name: /New release note/i }));
    expect(scrollIntoViewMock).toHaveBeenCalledTimes(1);

    await user.selectOptions(screen.getByLabelText('Category'), 'summary');
    await user.type(screen.getByLabelText('Title'), 'December 2026');
    await user.type(screen.getByLabelText('What changed'), '• Faster pay runs\n• Clearer reports');
    await user.type(screen.getByLabelText('Why'), 'Monthly roundup.');
    await user.type(screen.getByLabelText('Where label (optional)'), 'Open Reports');
    await user.type(screen.getByLabelText('Where path (optional)'), '/reports');

    expect(
      screen.getByText("Renders with the exact same Earlier changes summary shown on the What's new page."),
    ).toBeTruthy();
    const summaryPreview = screen.getByTestId('earlier-change-preview') as HTMLDetailsElement;
    expect(summaryPreview.tagName).toBe('DETAILS');
    expect(summaryPreview.open).toBe(true);
    expect(summaryPreview.getAttribute('id')).toBeNull();
    expect(summaryPreview.querySelectorAll('ul > li')).toHaveLength(2);
    expect(within(summaryPreview).getByText('Take me there')).toBeTruthy();
    expect(within(summaryPreview).queryByRole('link', { name: /Take me there/i })).toBeNull();

    // Saving "Create draft" transitions 'new' -> numeric id without scrolling again
    await user.click(screen.getByRole('button', { name: 'Create draft' }));
    await screen.findByText(/Draft saved\./i);
    expect(scrollIntoViewMock).toHaveBeenCalledTimes(1);
  });

  it('shows screenshot picker states, new-draft placeholder, major banner preview, and Where path hint', async () => {
    const user = userEvent.setup();
    const draft = makeNote({ id: 921, title: 'Screenshot states note', where_label: null, where_path: null });

    vi.mocked(adminReleaseNotesApi.list).mockResolvedValue({
      release_notes: [draft],
      gate_options: GATE_OPTIONS,
      permissions: { can_approve: true },
    });

    render(
      <MemoryRouter>
        <ReleaseNotesAdmin />
      </MemoryRouter>,
    );

    await screen.findByTestId('admin-release-note-921');

    // New draft placeholder + Major banner preview + Where preview hint + clean gate labels
    await user.click(screen.getByRole('button', { name: /New release note/i }));
    expect(screen.getByText('Save this draft first to attach screenshots.')).toBeTruthy();
    expect(screen.queryByLabelText(/Screenshot image/i)).toBeNull();

    // Gate labels omit raw snake_case keys
    const switchSelect = screen.getByLabelText('Feature switch');
    expect(within(switchSelect).getByText('Client Portal')).toBeTruthy();
    expect(switchSelect.textContent).not.toContain('client_portal_enabled');

    // Where label without path shows hint
    await user.type(screen.getByLabelText('Where label (optional)'), 'Pay Periods');
    expect(screen.getByText(/Add a Where path \(starting with \/\)/i)).toBeTruthy();

    // Major update checkbox shows live top banner preview
    expect(screen.queryByTestId('major-release-banner-preview')).toBeNull();
    await user.click(screen.getByRole('checkbox'));
    expect(screen.getByTestId('major-release-banner-preview')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Discard changes' }));
    await user.click(screen.getByRole('button', { name: 'Close editor' }));

    // Existing draft screenshot picker: Choose image -> thumbnail preview & Clear selection -> inline dirty note
    await user.click(within(screen.getByTestId('admin-release-note-921')).getByRole('button', { name: 'Edit' }));
    expect(screen.getByText('Choose image')).toBeTruthy();

    const fileInput = screen.getByLabelText(/Screenshot image/i) as HTMLInputElement;
    const pngFile = new File(['png-data'], 'demo-preview.png', { type: 'image/png' });
    fireEvent.change(fileInput, { target: { files: [pngFile] } });

    expect(screen.getByText('Change image')).toBeTruthy();
    expect(screen.getByAltText('Selected screenshot preview').getAttribute('src')).toBe('blob:mock-preview');
    expect(screen.getByText('demo-preview.png')).toBeTruthy();

    await user.type(screen.getByLabelText('Title'), ' dirty');
    expect(screen.getByText(/Save or discard your text edits first/i)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Clear selection' }));
    expect(screen.queryByAltText('Selected screenshot preview')).toBeNull();
    expect(screen.getByText('Choose image')).toBeTruthy();
  });
});

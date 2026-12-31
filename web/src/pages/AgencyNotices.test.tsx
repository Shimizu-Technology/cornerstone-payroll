// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  AGENCY_NOTICE_SCOPE_CUE,
  EASTERN_TIME_CUTOFF_MESSAGE,
  hasPayrollTaxRoutingWarning,
} from '@/lib/agency-notice-routing';
import type { AgencyNoticeDetail, AgencyNoticeQueueResponse } from '@/services/agency-notices';
import { AgencyNotices } from './AgencyNotices';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

const apiMocks = vi.hoisted(() => ({
  list: vi.fn(),
  show: vi.fn(),
  create: vi.fn(),
  update: vi.fn(),
  addNote: vi.fn(),
  uploadDocument: vi.fn(),
  linkDocument: vi.fn(),
  unlinkDocument: vi.fn(),
  downloadDocument: vi.fn(),
  assignees: vi.fn(),
  linkableDocuments: vi.fn(),
  filingRecords: vi.fn(),
  linkableAmendments: vi.fn(),
}));

vi.mock('@/services/agency-notices', () => ({
  agencyNoticesApi: apiMocks,
}));

const accessState = vi.hoisted(() => ({
  canManageOrganization: false,
  taxWorkspaceActive: false,
  organizationId: 1,
  supportToken: undefined as string | undefined,
  activeCompany: undefined as { id: number; name: string; test_workspace?: boolean } | undefined,
  moduleStatus: vi.fn(),
}));

vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: { get: accessState.moduleStatus } }));
vi.mock('@/support/grant', () => ({ get supportToken() { return accessState.supportToken; } }));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeOrganizationId: accessState.organizationId, activeCompany: accessState.activeCompany }),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    isAdmin: accessState.canManageOrganization,
    user: { role: 'org_admin', organization_id: 1, tax_staff: true, tax_workspace_active: accessState.taxWorkspaceActive },
    hasCapability: (capability: string) => capability === 'manage_organization' && accessState.canManageOrganization,
  }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description, actions }: { title: string; description?: string; actions?: React.ReactNode }) => (
    <header>
      <h1>{title}</h1>
      {description && <p>{description}</p>}
      {actions}
    </header>
  ),
}));

function LocationSearchProbe() {
  const location = useLocation();
  return <output data-testid="location-search">{location.search}</output>;
}

const sampleQueue: AgencyNoticeQueueResponse = {
  data: [
    {
      id: 101,
      company_id: 10,
      company_name: 'Coral Reef Demo Co',
      is_demo: true,
      module_enabled: true,
      agency: 'irs',
      agency_label: 'IRS',
      notice_code: 'CP161',
      title: 'Demo Form 941 overdue penalty notice',
      tax_year: 2026,
      quarter: 2,
      notice_date: '2026-11-20',
      received_on: '2026-11-25',
      response_due_on: '2026-12-01',
      overdue: true,
      due_soon: false,
      eastern_time_cutoff_warning: true,
      eastern_time_cutoff_message: EASTERN_TIME_CUTOFF_MESSAGE,
      routing_warning: false,
      routing_warning_message: null,
      status: 'open',
      disposition: null,
      resolution_summary: null,
      receipt_reference: null,
      assigned_to_id: null,
      assigned_to_name: null,
      created_by_id: 1,
      created_by_name: 'Admin Operator',
      resolved_by_id: null,
      resolved_by_name: null,
      resolved_at: null,
      linked_filing_record_id: null,
      linked_w2c_batch_id: null,
      linked_form_941x_id: null,
      active_document_count: 1,
      proof_document_count: 1,
      lock_version: 0,
      created_at: '2026-11-25T02:00:00Z',
      updated_at: '2026-11-25T02:00:00Z',
    },
    {
      id: 102,
      company_id: 20,
      company_name: 'Pacific Crest Builders',
      is_demo: false,
      module_enabled: false,
      agency: 'guam_drt',
      agency_label: 'Guam DRT',
      notice_code: 'DRT-W1',
      title: 'Guam W-1 income tax withheld inquiry',
      tax_year: 2026,
      quarter: 3,
      notice_date: '2026-12-01',
      received_on: '2026-12-04',
      response_due_on: '2026-12-15',
      overdue: false,
      due_soon: true,
      eastern_time_cutoff_warning: false,
      eastern_time_cutoff_message: null,
      routing_warning: false,
      routing_warning_message: null,
      status: 'in_progress',
      disposition: null,
      resolution_summary: null,
      receipt_reference: null,
      assigned_to_id: 2,
      assigned_to_name: 'Assigned Accountant',
      created_by_id: 1,
      created_by_name: 'Admin Operator',
      resolved_by_id: null,
      resolved_by_name: null,
      resolved_at: null,
      linked_filing_record_id: null,
      linked_w2c_batch_id: null,
      linked_form_941x_id: null,
      active_document_count: 1,
      proof_document_count: 2,
      lock_version: 1,
      created_at: '2026-12-04T02:00:00Z',
      updated_at: '2026-12-04T02:00:00Z',
    },
  ],
  summary: {
    overdue_count: 0,
    due_soon_count: 1,
    open_count: 1,
    demo_open_count: 1,
  },
  meta: {
    total_count: 2,
    page: 1,
    per_page: 50,
    total_pages: 1,
    as_of_chst: '2026-12-10',
    timezone: 'Pacific/Guam',
    scope_cue: AGENCY_NOTICE_SCOPE_CUE,
    eastern_time_cutoff_message: EASTERN_TIME_CUTOFF_MESSAGE,
    eligible_companies: [
      { id: 20, name: 'Pacific Crest Builders', is_demo: false },
      { id: 10, name: 'Coral Reef Demo Co', is_demo: true },
    ],
    filter_companies: [
      { id: 20, name: 'Pacific Crest Builders', is_demo: false, module_enabled: false },
      { id: 10, name: 'Coral Reef Demo Co', is_demo: true, module_enabled: true },
    ],
    filter_assignees: [
      { id: 2, name: 'Assigned Accountant', role: 'accountant' },
    ],
  },
};

const switchOffDetail: AgencyNoticeDetail = {
  ...sampleQueue.data[1],
  linked_filing_record: null,
  documents: [
    {
      id: 501,
      client_document_id: 901,
      role: 'response_packet',
      title: 'DRT W-1 Response Packet',
      file_name: 'w1-response.pdf',
      content_type: 'application/pdf',
      file_size: 4096,
      category: 'tax_notice',
      visible_to_client: false,
      evidence_retained: true,
      scan_status: 'clean',
      attached_by_id: 1,
      attached_by_name: 'Admin Operator',
      attached_at: '2026-12-05T01:00:00Z',
    },
  ],
  proof_history_documents: [
    {
      client_document_id: 900,
      title: 'Initial Notice Scan',
      file_name: 'initial-scan.pdf',
      content_type: 'application/pdf',
      file_size: 2048,
      category: 'tax_notice',
      visible_to_client: false,
      evidence_retained: true,
      scan_status: 'clean',
      role: 'notice_copy',
      active: false,
      first_attached_at: '2026-12-04T02:00:00Z',
      last_unlinked_at: '2026-12-05T00:30:00Z',
    },
    {
      client_document_id: 901,
      title: 'DRT W-1 Response Packet',
      file_name: 'w1-response.pdf',
      content_type: 'application/pdf',
      file_size: 4096,
      category: 'tax_notice',
      visible_to_client: false,
      evidence_retained: true,
      scan_status: 'clean',
      role: 'response_packet',
      active: true,
      first_attached_at: '2026-12-05T01:00:00Z',
      last_unlinked_at: null,
    },
  ],
  events: [
    {
      id: 1,
      event_type: 'created',
      actor_id: 1,
      actor_name: 'Admin Operator',
      client_document_id: null,
      document_file_name: null,
      document_title: null,
      from_status: null,
      to_status: 'open',
      note: null,
      metadata: {},
      occurred_at: '2026-12-04T02:00:00Z',
      created_at: '2026-12-04T02:00:00Z',
    },
    {
      id: 2,
      event_type: 'document_unlinked',
      actor_id: 1,
      actor_name: 'Admin Operator',
      client_document_id: 900,
      document_file_name: 'initial-scan.pdf',
      document_title: 'Initial Notice Scan',
      from_status: null,
      to_status: null,
      note: 'Replaced with clean scan',
      metadata: { role: 'notice_copy' },
      occurred_at: '2026-12-05T00:30:00Z',
      created_at: '2026-12-05T00:30:00Z',
    },
  ],
};

describe('hasPayrollTaxRoutingWarning', () => {
  it('warns on income-tax and GRT notices when payroll withholding terms are absent', () => {
    expect(hasPayrollTaxRoutingWarning('CP2000', 'Form 1040 notice')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('CP2000', '1120-S CP2000')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('CP2000', '1120-S notice')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('LTR', '1120S adjustment')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('CP162', '1065 penalty')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('DRT', 'Guam GRT deficiency')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('LTR', '²1040')).toBe(true);
  });

  it('does not false-positive on payroll withholding notices or Unicode whitespace / letter boundaries', () => {
    expect(hasPayrollTaxRoutingWarning('DRT-W1', 'Guam W-1 income tax withheld')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP210', 'Form 941-X withholding adjustment')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('SSA', 'W-2GU mismatch')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('DRT-500', 'Form 500 withholding deposit')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('DRT', 'SWICA notice')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP161', 'FICA penalty')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP2000', '1040 Form\u00A0500')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP2000', '1040 Form\u0085500')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP2000', '1040 Form\uFEFF500')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('LTR', 'é1040')).toBe(false);
  });
});

describe('AgencyNotices page', () => {
  beforeEach(() => {
    accessState.taxWorkspaceActive = false;
    accessState.organizationId = 1;
    accessState.supportToken = undefined;
    Object.values(apiMocks).forEach(mock => mock.mockReset());
    apiMocks.list.mockResolvedValue(sampleQueue);
    apiMocks.assignees.mockResolvedValue({ data: [{ id: 2, name: 'Assigned Accountant', role: 'accountant' }] });
    apiMocks.filingRecords.mockResolvedValue({ data: [] });
    apiMocks.linkableDocuments.mockResolvedValue({ data: [] });
    apiMocks.linkableAmendments.mockResolvedValue({ data: { w2c_batches: [], form_941x_corrections: [] } });
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it('renders scope cue, live counters excluding demo rows, Demo badge, ChST urgency, and IRS/SSA ET cutoff only', async () => {
    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    expect(await screen.findByText(/Log employer payroll notices here: IRS 941\/940\/FTD/)).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Tax Practice' })).toBeNull();
    expect(screen.getByTestId('summary-overdue-count').textContent).toBe('0');
    expect(screen.getByTestId('summary-open-count').textContent).toBe('1');
    expect(screen.getByText(/\+1 demo active \(excluded from live overdue counts\)/)).toBeTruthy();

    // Demo badge appears once (only on demo row)
    expect(screen.getAllByText('Demo')).toHaveLength(1);
    // ET cutoff warning appears once (only on IRS row, NOT Guam DRT row)
    expect(screen.getAllByText(EASTERN_TIME_CUTOFF_MESSAGE)).toHaveLength(1);
    expect(screen.getByText('Overdue (ChST)')).toBeTruthy();
  });

  it('links to income-tax and Guam GRT notices when the Tax workspace is available', async () => {
    accessState.taxWorkspaceActive = true;
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);
    expect((await screen.findByRole('link', { name: 'Tax Practice' })).getAttribute('href')).toBe('/tax/returns?type=notice');
  });

  it.each([
    { label: 'a support session', organizationId: 1, supportToken: 'example-support' },
    { label: 'another organization', organizationId: 2, supportToken: undefined },
  ])('hides the Tax notices link in $label even when the home Tax workspace is active', async ({ organizationId, supportToken }) => {
    accessState.taxWorkspaceActive = true;
    accessState.organizationId = organizationId;
    accessState.supportToken = supportToken;
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);
    await screen.findByRole('heading', { name: 'Tax agency letters' });
    expect(screen.queryByRole('link', { name: 'Tax Practice' })).toBeNull();
  });

  it('shows non-blocking routing warning for 1120-S and allows saving, while not warning for Guam W-1', async () => {
    apiMocks.create.mockResolvedValue({ data: switchOffDetail });
    apiMocks.show.mockResolvedValue({ data: switchOffDetail });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const openBtn = await screen.findByRole('button', { name: /Log Agency Notice/i });
    fireEvent.click(openBtn);

    const codeInput = await screen.findByLabelText(/Notice code/i);
    const titleInput = screen.getByLabelText(/Title \/ subject/i);

    // Guam W-1 should NOT trigger warning
    fireEvent.change(codeInput, { target: { value: 'DRT-W1' } });
    fireEvent.change(titleInput, { target: { value: 'Guam W-1 income tax withheld' } });
    expect(screen.queryByTestId('routing-warning-banner')).toBeNull();

    // 1120-S SHOULD trigger non-blocking warning and STILL allow form submission
    fireEvent.change(codeInput, { target: { value: 'CP2000' } });
    fireEvent.change(titleInput, { target: { value: '1120-S CP2000 combined notice' } });
    expect(screen.getByTestId('routing-warning-banner')).toBeTruthy();

    const saveBtn = screen.getByRole('button', { name: /Save Agency Notice/i });
    expect((saveBtn as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(saveBtn);

    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledTimes(1));
    expect(await screen.findByText('Agency notice logged.')).toBeTruthy();
  });

  it('displays retained proof history including unlinked documents and downloads proof when switch is off', async () => {
    apiMocks.show.mockResolvedValue({ data: switchOffDetail });
    apiMocks.downloadDocument.mockResolvedValue({
      blob: new Blob(['proof bytes'], { type: 'application/pdf' }),
      filename: 'initial-scan.pdf',
    });
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:proof');
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const noticeTitleBtn = await screen.findByRole('button', { name: 'Guam W-1 income tax withheld inquiry' });
    fireEvent.click(noticeTitleBtn);

    expect(await screen.findByTestId('read-only-history-banner')).toBeTruthy();
    expect(screen.getByText('Unlinked · Retained proof')).toBeTruthy();
    expect(screen.getByText('Initial Notice Scan')).toBeTruthy();
    expect(screen.getAllByText('DRT W-1 Response Packet')).toHaveLength(2);
    // Write controls hidden/disabled in read-only mode
    expect(screen.queryByRole('button', { name: /Save changes/i })).toBeNull();

    // Unlinked proof download still works when module switch is off!
    const downloadUnlinkedBtn = screen.getByRole('button', { name: 'Download proof initial-scan.pdf' });
    fireEvent.click(downloadUnlinkedBtn);

    await waitFor(() => expect(apiMocks.downloadDocument).toHaveBeenCalledWith(102, 900));
  });

  it('withdraws a failed proof download when the retry succeeds', async () => {
    apiMocks.show.mockResolvedValue({ data: switchOffDetail });
    apiMocks.downloadDocument
      .mockRejectedValueOnce(new Error('Proof download failed.'))
      .mockResolvedValueOnce({ blob: new Blob(['proof bytes'], { type: 'application/pdf' }), filename: 'initial-scan.pdf' });
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:proof');
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Guam W-1 income tax withheld inquiry' }));
    const download = await screen.findByRole('button', { name: 'Download proof initial-scan.pdf' });
    fireEvent.click(download);
    expect(await screen.findByText('Proof download failed.')).toBeTruthy();

    fireEvent.click(download);
    await waitFor(() => expect(apiMocks.downloadDocument).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByText('Proof download failed.')).toBeNull());
  });

  it('paginates the queue, resets to page 1 on filter changes, and gives each row a unique accessible button name', async () => {
    const pagedQueue: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      meta: {
        ...sampleQueue.meta,
        total_count: 75,
        page: 1,
        per_page: 50,
        total_pages: 2,
      },
    };
    apiMocks.list.mockResolvedValue(pagedQueue);

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Page 1 of 2 (75 notices)')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Open notice #102 (DRT-W1 for Pacific Crest Builders)' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Open notice #101 (CP161 for Coral Reef Demo Co)' })).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenCalledWith(expect.objectContaining({ page: 2 }), expect.any(AbortSignal)),
    );

    // Changing a filter resets page back to 1
    fireEvent.change(screen.getByLabelText('Agency'), { target: { value: 'irs' } });
    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenCalledWith(
        expect.objectContaining({ agency: 'irs', page: 1 }),
        expect.any(AbortSignal),
      ),
    );
  });

  it('preserves unsaved workflow edits and original lock_version during proof upload, and surfaces picker search & errors', async () => {
    const editableDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 101,
      company_id: 20,
      module_enabled: true,
      status: 'open',
      receipt_reference: null,
      lock_version: 3,
    };
    const afterUploadDetail: AgencyNoticeDetail = {
      ...editableDetail,
      documents: [
        ...editableDetail.documents,
        {
          id: 502,
          client_document_id: 902,
          role: 'response_packet',
          title: 'Fax Confirmation',
          file_name: 'fax-receipt.pdf',
          content_type: 'application/pdf',
          file_size: 1024,
          category: 'tax_notice',
          visible_to_client: false,
          evidence_retained: true,
          scan_status: 'clean',
          attached_by_id: 1,
          attached_by_name: 'Admin Operator',
          attached_at: '2026-12-06T01:00:00Z',
        },
      ],
    };

    apiMocks.show.mockResolvedValue({ data: editableDetail });
    apiMocks.linkableDocuments.mockRejectedValueOnce(new Error('Could not load client documents'));
    apiMocks.uploadDocument.mockResolvedValue({ data: afterUploadDetail });
    apiMocks.update.mockResolvedValue({
      data: { ...afterUploadDetail, status: 'response_sent', receipt_reference: 'IRS-EFX-555', lock_version: 4 },
    });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const openBtn = await screen.findByRole('button', { name: 'Open notice #101 (CP161 for Coral Reef Demo Co)' });
    fireEvent.click(openBtn);

    // Picker error is shown visibly & upload title has a persistent label
    expect(await screen.findByText('Could not load client documents')).toBeTruthy();
    expect(screen.getByLabelText('Document title (optional)')).toBeTruthy();

    // Searching client documents triggers server-backed search
    apiMocks.linkableDocuments.mockResolvedValue({
      data: [
        {
          id: 999,
          title: 'Q3 941 Receipt',
          file_name: 'q3-941.pdf',
          category: 'filing_evidence',
          visible_to_client: true,
          evidence_retained: false,
          created_at: '2026-12-01T00:00:00Z',
        },
      ],
      meta: { total_count: 1, page: 1, per_page: 25, total_pages: 1 },
    });
    fireEvent.change(screen.getByLabelText('Search client documents'), { target: { value: 'Q3 941' } });
    await waitFor(() =>
      expect(apiMocks.linkableDocuments).toHaveBeenCalledWith(
        20,
        { search: 'Q3 941', page: 1 },
        expect.any(AbortSignal),
      ),
    );

    // Edit workflow draft fields BEFORE uploading proof
    const dialog = screen.getByRole('dialog');
    const detailStatus = within(dialog).getByLabelText('Status') as HTMLSelectElement;
    const detailReceipt = within(dialog).getByLabelText('Receipt / confirmation reference') as HTMLInputElement;
    fireEvent.change(detailStatus, { target: { value: 'response_sent' } });
    fireEvent.change(detailReceipt, { target: { value: 'IRS-EFX-555' } });

    // Upload proof document while draft edits are unsaved
    const fileInput = within(dialog).getByLabelText('Upload notice file');
    const proofFile = new File(['proof'], 'fax-receipt.pdf', { type: 'application/pdf' });
    fireEvent.change(fileInput, { target: { files: [proofFile] } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Upload & retain' }));

    await waitFor(() => expect(apiMocks.uploadDocument).toHaveBeenCalledTimes(1));

    // Unsaved draft edits MUST stay intact after proof upload!
    expect(detailStatus.value).toBe('response_sent');
    expect(detailReceipt.value).toBe('IRS-EFX-555');

    // Saving changes submits preserved edits AND original lock_version (3)
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() =>
      expect(apiMocks.update).toHaveBeenCalledWith(
        101,
        expect.objectContaining({
          status: 'response_sent',
          receipt_reference: 'IRS-EFX-555',
          lock_version: 3,
        }),
      ),
    );
  });

  it('clamps out-of-range page back to page 1 when the last notice on page 2 is closed', async () => {
    const page1Queue: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      meta: { ...sampleQueue.meta, total_count: 51, page: 1, per_page: 50, total_pages: 2 },
    };
    const page2Queue: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      data: [sampleQueue.data[0]],
      meta: { ...sampleQueue.meta, total_count: 51, page: 2, per_page: 50, total_pages: 2 },
    };
    const page2EmptyAfterClose: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      data: [],
      meta: { ...sampleQueue.meta, total_count: 50, page: 2, per_page: 50, total_pages: 1 },
    };
    const page1AfterClose: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      meta: { ...sampleQueue.meta, total_count: 50, page: 1, per_page: 50, total_pages: 1 },
    };

    apiMocks.list
      .mockResolvedValueOnce(page1Queue)
      .mockResolvedValueOnce(page2Queue)
      .mockResolvedValueOnce(page2EmptyAfterClose)
      .mockResolvedValueOnce(page1AfterClose);

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Page 1 of 2 (51 notices)')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Page 2 of 2 (51 notices)')).toBeTruthy();

    // Refreshing on page 2 after the last item was closed returns empty data with total_pages=1 -> auto-clamps to page 1
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 1 }),
        expect.any(AbortSignal),
      ),
    );
    expect(await screen.findByText('Guam W-1 income tax withheld inquiry')).toBeTruthy();
  });

  it('preserves visible selected options across picker searches/pages in both filing and existing-document pickers', async () => {
    const filingA = {
      id: 701,
      filing_type: 'w1',
      display_name: 'Guam DRT W-1',
      agency: 'guam_drt',
      agency_label: 'Guam DRT',
      tax_year: 2026,
      quarter: 1,
      filing_kind: 'original',
      sequence_number: 1,
      status: 'submitted',
      confirmation_number: 'CONF-701',
      submitted_at: '2026-04-15T00:00:00Z',
    };
    const filingB = {
      ...filingA,
      id: 702,
      quarter: 2,
      confirmation_number: 'CONF-702',
    };
    apiMocks.filingRecords
      .mockResolvedValueOnce({ data: [filingA], meta: { total_count: 2, page: 1, per_page: 25, total_pages: 2 } })
      .mockResolvedValueOnce({ data: [filingB], meta: { total_count: 2, page: 2, per_page: 25, total_pages: 2 } });
    apiMocks.create.mockResolvedValue({ data: switchOffDetail });
    apiMocks.show.mockResolvedValue({ data: { ...switchOffDetail, module_enabled: true } });

    const docA = {
      id: 801,
      title: 'Q1 Proof Packet',
      file_name: 'q1-proof.pdf',
      category: 'tax_notice',
      visible_to_client: false,
      evidence_retained: false,
      created_at: '2026-12-01T00:00:00Z',
    };
    const docB = {
      id: 802,
      title: 'Q2 Proof Packet',
      file_name: 'q2-proof.pdf',
      category: 'tax_notice',
      visible_to_client: false,
      evidence_retained: false,
      created_at: '2026-12-02T00:00:00Z',
    };
    apiMocks.linkableDocuments
      .mockResolvedValueOnce({ data: [docA], meta: { total_count: 2, page: 1, per_page: 25, total_pages: 2 } })
      .mockResolvedValueOnce({ data: [docB], meta: { total_count: 2, page: 1, per_page: 25, total_pages: 1 } });
    apiMocks.linkDocument.mockResolvedValue({ data: { ...switchOffDetail, module_enabled: true } });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    // 1. Filing picker in Log Agency Notice dialog
    fireEvent.click(await screen.findByRole('button', { name: /Log Agency Notice/i }));
    const filingSelect = (await screen.findByLabelText(/Linked payroll filing/i)) as HTMLSelectElement;
    await waitFor(() => expect(filingSelect.querySelector('option[value="701"]')).toBeTruthy());
    fireEvent.change(filingSelect, { target: { value: '701' } });
    expect(filingSelect.value).toBe('701');

    // Page to page 2 (which only returns filingB): filingA MUST stay visibly selected in the <select>
    const createDialog = screen.getByRole('dialog');
    fireEvent.click(within(createDialog).getByRole('button', { name: 'Next' }));
    await waitFor(() => expect(filingSelect.querySelector('option[value="702"]')).toBeTruthy());
    expect(filingSelect.value).toBe('701');
    expect(filingSelect.selectedOptions[0]?.textContent).toContain('CONF-701');

    // Submitting sends the visibly selected ID (701)
    fireEvent.change(within(createDialog).getByLabelText(/Notice code/i), { target: { value: 'DRT-W1' } });
    fireEvent.change(within(createDialog).getByLabelText(/Title \/ subject/i), { target: { value: 'W-1 inquiry' } });
    fireEvent.click(within(createDialog).getByRole('button', { name: /Save Agency Notice/i }));
    await waitFor(() =>
      expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({ linked_filing_record_id: 701 })),
    );

    // 2. Existing document picker in Detail dialog (auto-opened after create)
    const docSelect = (await screen.findByLabelText('Existing client document')) as HTMLSelectElement;
    await waitFor(() => expect(docSelect.querySelector('option[value="801"]')).toBeTruthy());
    fireEvent.change(docSelect, { target: { value: '801' } });
    expect(docSelect.value).toBe('801');

    // Search for Q2 (returns only docB): docA MUST stay visibly selected in the <select>
    fireEvent.change(screen.getByLabelText('Search client documents'), { target: { value: 'Q2' } });
    await waitFor(() => expect(docSelect.querySelector('option[value="802"]')).toBeTruthy());
    expect(docSelect.value).toBe('801');
    expect(docSelect.selectedOptions[0]?.textContent).toContain('Q1 Proof Packet');

    fireEvent.click(screen.getByRole('button', { name: 'Link' }));
    await waitFor(() => expect(apiMocks.linkDocument).toHaveBeenCalledWith(102, 801, 'supporting_evidence'));
  });

  it('keeps Previous visible on an empty page 2 even after a refresh error so users can step back to page 1', async () => {
    const page1Queue: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      meta: { ...sampleQueue.meta, total_count: 51, page: 1, per_page: 50, total_pages: 2 },
    };
    const page2EmptyQueue: AgencyNoticeQueueResponse = {
      ...sampleQueue,
      data: [],
      meta: { ...sampleQueue.meta, total_count: 51, page: 2, per_page: 50, total_pages: 2 },
    };

    apiMocks.list
      .mockResolvedValueOnce(page1Queue)
      .mockResolvedValueOnce(page2EmptyQueue)
      .mockRejectedValueOnce(new Error('Temporary queue outage'))
      .mockResolvedValueOnce(page1Queue);

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Page 1 of 2 (51 notices)')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('No agency notices match these filters')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Previous' })).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(await screen.findByText('Temporary queue outage')).toBeTruthy();

    // Previous MUST stay visible despite the refresh error on an empty page 2
    const previousButton = screen.getByRole('button', { name: 'Previous' });
    expect(previousButton).toBeTruthy();
    fireEvent.click(previousButton);

    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 1 }),
        expect.any(AbortSignal),
      ),
    );
    expect(await screen.findByText('Guam W-1 income tax withheld inquiry')).toBeTruthy();
  });

  it('clears filing options immediately on company switch and ignores stale in-flight responses for the previous company', async () => {
    const filingA = {
      id: 711,
      filing_type: 'w1',
      display_name: 'Guam DRT W-1',
      agency: 'guam_drt',
      agency_label: 'Guam DRT',
      tax_year: 2026,
      quarter: 1,
      filing_kind: 'original',
      sequence_number: 1,
      status: 'submitted',
      confirmation_number: 'CO-A-711',
      submitted_at: '2026-04-15T00:00:00Z',
    };
    const filingAStale = {
      ...filingA,
      id: 712,
      confirmation_number: 'CO-A-STALE-712',
    };
    const filingB = {
      ...filingA,
      id: 721,
      confirmation_number: 'CO-B-721',
    };

    let resolveSlowCompanyA: ((value: { data: (typeof filingA)[]; meta: { total_count: number; page: number; per_page: number; total_pages: number } }) => void) | null = null;
    let resolveCompanyB: ((value: { data: (typeof filingA)[]; meta: { total_count: number; page: number; per_page: number; total_pages: number } }) => void) | null = null;

    apiMocks.filingRecords
      .mockResolvedValueOnce({ data: [filingA], meta: { total_count: 1, page: 1, per_page: 25, total_pages: 1 } })
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveSlowCompanyA = resolve;
          }),
      )
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveCompanyB = resolve;
          }),
      );

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    fireEvent.click(await screen.findByRole('button', { name: /Log Agency Notice/i }));
    const dialog = screen.getByRole('dialog');
    const filingSelect = (await within(dialog).findByLabelText(/Linked payroll filing/i)) as HTMLSelectElement;
    await waitFor(() => expect(filingSelect.querySelector('option[value="711"]')).toBeTruthy());

    // Start a slow search for Company A (id=10) so a Company A request is in-flight
    fireEvent.change(within(dialog).getByLabelText(/Search payroll filings/i), { target: { value: 'STALE' } });
    await waitFor(() => expect(resolveSlowCompanyA).toBeTruthy());

    // Switch company to Company B (id=20) while Company A's slow request is still pending
    const companySelect = within(dialog).getByLabelText(/Client company/i) as HTMLSelectElement;
    fireEvent.change(companySelect, { target: { value: '20' } });

    // Company A's filing option MUST disappear synchronously (before Company B resolves)
    expect(filingSelect.querySelector('option[value="711"]')).toBeNull();

    // Even if the slow Company A promise resolves late (ignoring AbortSignal), it MUST NOT repopulate
    resolveSlowCompanyA!({
      data: [filingAStale],
      meta: { total_count: 1, page: 1, per_page: 25, total_pages: 1 },
    });
    await Promise.resolve();
    expect(filingSelect.querySelector('option[value="712"]')).toBeNull();

    // When Company B resolves, ONLY Company B's filing option appears
    await waitFor(() => expect(resolveCompanyB).toBeTruthy());
    resolveCompanyB!({
      data: [filingB],
      meta: { total_count: 1, page: 1, per_page: 25, total_pages: 1 },
    });
    await waitFor(() => expect(filingSelect.querySelector('option[value="721"]')).toBeTruthy());
    expect(filingSelect.querySelector('option[value="711"]')).toBeNull();
    expect(filingSelect.querySelector('option[value="712"]')).toBeNull();
  });

  it('displays an unavailable current notice owner explicitly in detail select, omits unchanged assigned_to_id on save, and sends assigned_to_id when changed or cleared', async () => {
    const unavailableOwnerDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 101,
      company_id: 10,
      company_name: 'Coral Reef Demo Co',
      module_enabled: true,
      status: 'open',
      response_due_on: '2026-12-15',
      assigned_to_id: 77,
      assigned_to_name: 'Former Specialist',
      lock_version: 2,
    };
    const afterDeadlineEdit: AgencyNoticeDetail = {
      ...unavailableOwnerDetail,
      response_due_on: '2026-12-22',
      lock_version: 3,
    };
    const afterReassign: AgencyNoticeDetail = {
      ...afterDeadlineEdit,
      assigned_to_id: 2,
      assigned_to_name: 'Assigned Accountant',
      lock_version: 4,
    };
    const afterClear: AgencyNoticeDetail = {
      ...afterReassign,
      assigned_to_id: null,
      assigned_to_name: null,
      lock_version: 5,
    };

    apiMocks.show.mockResolvedValue({ data: unavailableOwnerDetail });
    apiMocks.assignees.mockResolvedValue({
      data: [{ id: 2, name: 'Assigned Accountant', role: 'accountant' }],
    });
    apiMocks.update
      .mockResolvedValueOnce({ data: afterDeadlineEdit })
      .mockResolvedValueOnce({ data: afterReassign })
      .mockResolvedValueOnce({ data: afterClear });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const openButtons = await screen.findAllByRole('button', { name: /Open/i });
    fireEvent.click(openButtons[0]);

    const dialog = await screen.findByRole('dialog');
    const assigneeSelect = (await within(dialog).findByLabelText(/Assigned staff owner/i)) as HTMLSelectElement;

    await waitFor(() => {
      expect(assigneeSelect.value).toBe('77');
      const selectedOption = assigneeSelect.selectedOptions[0];
      expect(selectedOption?.textContent).toBe('Former Specialist (unavailable — select a new owner)');
    });

    // 1. Editing response deadline without touching the unavailable owner omits assigned_to_id from PATCH body
    const dueInput = within(dialog).getByLabelText(/Response due \(ChST\)/i) as HTMLInputElement;
    fireEvent.change(dueInput, { target: { value: '2026-12-22' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));

    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledTimes(1));
    const [firstId, firstPayload] = apiMocks.update.mock.calls[0];
    expect(firstId).toBe(101);
    expect(firstPayload).toEqual(
      expect.objectContaining({
        response_due_on: '2026-12-22',
        lock_version: 2,
      }),
    );
    expect('assigned_to_id' in firstPayload).toBe(false);

    // 2. Selecting a different eligible owner includes assigned_to_id in PATCH body
    fireEvent.change(assigneeSelect, { target: { value: '2' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));

    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledTimes(2));
    expect(apiMocks.update).toHaveBeenNthCalledWith(
      2,
      101,
      expect.objectContaining({
        assigned_to_id: 2,
        lock_version: 3,
      }),
    );

    // 3. Explicitly clearing to Unassigned includes assigned_to_id: null in PATCH body
    fireEvent.change(assigneeSelect, { target: { value: '' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));

    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledTimes(3));
    expect(apiMocks.update).toHaveBeenNthCalledWith(
      3,
      101,
      expect.objectContaining({
        assigned_to_id: null,
        lock_version: 4,
      }),
    );
  });

  it('keeps Previous visible and clickable on the filing picker when page 2 fails and clamps when page 2 shrinks to 1 page', async () => {
    const filingPage1 = {
      id: 801,
      filing_type: 'w1',
      display_name: 'Guam DRT W-1',
      agency: 'guam_drt',
      agency_label: 'Guam DRT',
      tax_year: 2026,
      quarter: 1,
      filing_kind: 'original',
      sequence_number: 1,
      status: 'submitted',
      confirmation_number: 'FILING-P1',
      submitted_at: '2026-04-15T00:00:00Z',
    };

    apiMocks.filingRecords
      // Initial page 1 load (2 total pages)
      .mockResolvedValueOnce({ data: [filingPage1], meta: { total_count: 26, page: 1, per_page: 25, total_pages: 2 } })
      // Page 2 fails
      .mockRejectedValueOnce(new Error('Filing page 2 failed'))
      // Clicking Previous recovers page 1 (2 total pages)
      .mockResolvedValueOnce({ data: [filingPage1], meta: { total_count: 26, page: 1, per_page: 25, total_pages: 2 } })
      // Next page 2 shrinks to 1 page with empty data -> auto-clamps back to page 1
      .mockResolvedValueOnce({ data: [], meta: { total_count: 1, page: 2, per_page: 25, total_pages: 1 } })
      // Auto-clamped page 1 load
      .mockResolvedValueOnce({ data: [filingPage1], meta: { total_count: 1, page: 1, per_page: 25, total_pages: 1 } });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    fireEvent.click(await screen.findByRole('button', { name: /Log Agency Notice/i }));
    const dialog = screen.getByRole('dialog');

    const nextBtn = await within(dialog).findByRole('button', { name: /^Next$/i });
    fireEvent.click(nextBtn);

    // Page 2 failed, but Previous MUST remain visible and clickable
    expect(await within(dialog).findByText('Filing page 2 failed')).toBeTruthy();
    const prevBtn = within(dialog).getByRole('button', { name: /^Previous$/i }) as HTMLButtonElement;
    expect(prevBtn.disabled).toBe(false);

    // Clicking Previous recovers page 1
    fireEvent.click(prevBtn);
    await waitFor(() => expect(within(dialog).getByText('Page 1 of 2')).toBeTruthy());

    // Advance to page 2 again where total_pages shrinks to 1 with empty data -> auto-clamps to page 1
    fireEvent.click(within(dialog).getByRole('button', { name: /^Next$/i }));
    await waitFor(() => expect(apiMocks.filingRecords).toHaveBeenCalledTimes(5));
    expect(apiMocks.filingRecords).toHaveBeenLastCalledWith(
      20,
      { search: undefined, page: 1 },
      expect.any(AbortSignal),
    );
  });

  it('keeps Previous visible and clickable on the existing-document picker when page 2 fails and clamps when page 2 shrinks to 1 page', async () => {
    const activeNoticeDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 101,
      company_id: 10,
      company_name: 'Coral Reef Demo Co',
      module_enabled: true,
    };
    const docPage1 = {
      id: 951,
      title: 'Q1 Notice Scan',
      file_name: 'q1-scan.pdf',
      category: 'tax_notice',
      visible_to_client: false,
      evidence_retained: false,
      created_at: '2026-12-01T00:00:00Z',
    };

    apiMocks.show.mockResolvedValue({ data: activeNoticeDetail });
    apiMocks.linkableDocuments
      // Initial page 1 load (2 total pages)
      .mockResolvedValueOnce({ data: [docPage1], meta: { total_count: 26, page: 1, per_page: 25, total_pages: 2 } })
      // Page 2 fails
      .mockRejectedValueOnce(new Error('Document page 2 failed'))
      // Clicking Previous recovers page 1 (2 total pages)
      .mockResolvedValueOnce({ data: [docPage1], meta: { total_count: 26, page: 1, per_page: 25, total_pages: 2 } })
      // Next page 2 shrinks to 1 page with empty data -> auto-clamps back to page 1
      .mockResolvedValueOnce({ data: [], meta: { total_count: 1, page: 2, per_page: 25, total_pages: 1 } })
      // Auto-clamped page 1 load
      .mockResolvedValueOnce({ data: [docPage1], meta: { total_count: 1, page: 1, per_page: 25, total_pages: 1 } });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const openButtons = await screen.findAllByRole('button', { name: /Open/i });
    fireEvent.click(openButtons[0]);
    const dialog = await screen.findByRole('dialog');

    const nextBtn = await within(dialog).findByRole('button', { name: /^Next$/i });
    fireEvent.click(nextBtn);

    // Page 2 failed, but Previous MUST remain visible and clickable
    expect(await within(dialog).findByText('Document page 2 failed')).toBeTruthy();
    const prevBtn = within(dialog).getByRole('button', { name: /^Previous$/i }) as HTMLButtonElement;
    expect(prevBtn.disabled).toBe(false);

    // Clicking Previous recovers page 1
    fireEvent.click(prevBtn);
    await waitFor(() => expect(within(dialog).getByText('Page 1 of 2')).toBeTruthy());

    // Advance to page 2 again where total_pages shrinks to 1 with empty data -> auto-clamps to page 1
    fireEvent.click(within(dialog).getByRole('button', { name: /^Next$/i }));
    await waitFor(() => expect(apiMocks.linkableDocuments).toHaveBeenCalledTimes(5));
    expect(apiMocks.linkableDocuments).toHaveBeenLastCalledWith(
      10,
      { search: undefined, page: 1 },
      expect.any(AbortSignal),
    );
  });

  it('selects and saves linked W-2c and Form 941-X amendments on create and clears them when company changes', async () => {
    apiMocks.linkableAmendments.mockImplementation(async (companyId: number) => {
      if (companyId === 20) {
        return {
          data: {
            w2c_batches: [
              { id: 301, tax_year: 2025, sequence_number: 1, target_agencies: ['ssa', 'drt'], status: 'draft', label: 'W-2c batch 2025-1' },
            ],
            form_941x_corrections: [
              { id: 401, tax_year: 2026, quarter: 2, sequence_number: 1, process_type: 'underreported', amendment_track: 'adjustment', status: 'draft', irs_disposition: 'pending', label: 'Form 941-X Q2 2026 #1' },
            ],
          },
        };
      }
      return {
        data: {
          w2c_batches: [
            { id: 302, tax_year: 2025, sequence_number: 1, target_agencies: ['ssa'], status: 'reviewed', label: 'W-2c batch 2025-1' },
          ],
          form_941x_corrections: [],
        },
      };
    });

    const createdDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 250,
      company_id: 20,
      module_enabled: true,
      linked_w2c_batch_id: 301,
      linked_w2c_batch: { id: 301, tax_year: 2025, sequence_number: 1, target_agencies: ['ssa', 'drt'], status: 'draft', label: 'W-2c batch 2025-1' },
      linked_form_941x_id: 401,
      linked_form_941x: { id: 401, tax_year: 2026, quarter: 2, sequence_number: 1, process_type: 'underreported', amendment_track: 'adjustment', status: 'draft', irs_disposition: 'pending', label: 'Form 941-X Q2 2026 #1' },
    };
    apiMocks.create.mockResolvedValue({ data: createdDetail });
    apiMocks.show.mockResolvedValue({ data: createdDetail });

    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    fireEvent.click(await screen.findByRole('button', { name: /Log Agency Notice/i }));
    const dialog = await screen.findByRole('dialog');

    await waitFor(() => expect(within(dialog).getByRole('option', { name: /W-2c batch 2025-1 \(draft\)/ })).toBeTruthy());
    const w2cSelect = within(dialog).getByLabelText('Linked W-2c batch (optional)') as HTMLSelectElement;
    const f941xSelect = within(dialog).getByLabelText('Linked Form 941-X correction (optional)') as HTMLSelectElement;

    fireEvent.change(w2cSelect, { target: { value: '301' } });
    fireEvent.change(f941xSelect, { target: { value: '401' } });
    expect(w2cSelect.value).toBe('301');
    expect(f941xSelect.value).toBe('401');

    // Switching client company clears amendment selections so cross-company IDs cannot submit
    fireEvent.change(within(dialog).getByLabelText('Client company *'), { target: { value: '10' } });
    expect(w2cSelect.value).toBe('');
    expect(f941xSelect.value).toBe('');

    // Switch back to company 20 and submit with both linked amendments
    fireEvent.change(within(dialog).getByLabelText('Client company *'), { target: { value: '20' } });
    await waitFor(() => expect(within(dialog).getByRole('option', { name: /Form 941-X Q2 2026 #1/ })).toBeTruthy());
    fireEvent.change(w2cSelect, { target: { value: '301' } });
    fireEvent.change(f941xSelect, { target: { value: '401' } });
    fireEvent.change(within(dialog).getByLabelText('Notice code *'), { target: { value: 'CP161' } });
    fireEvent.change(within(dialog).getByLabelText('Title / subject *'), { target: { value: 'Form 941 Q2 discrepancy' } });

    fireEvent.click(within(dialog).getByRole('button', { name: /Save Agency Notice/i }));

    await waitFor(() =>
      expect(apiMocks.create).toHaveBeenCalledWith(
        expect.objectContaining({
          company_id: 20,
          linked_w2c_batch_id: 301,
          linked_form_941x_id: 401,
        }),
      ),
    );
  });

  it('opens a notice directly from ?notice_id, updates linked amendments, and keeps linked amendment links clickable in switch-off read-only mode', async () => {
    const linkedW2c = { id: 301, tax_year: 2025, sequence_number: 1, target_agencies: ['ssa', 'drt'], status: 'draft', label: 'W-2c batch 2025-1' };
    const linked941x = { id: 401, tax_year: 2026, quarter: 2, sequence_number: 1, process_type: 'underreported', amendment_track: 'adjustment', status: 'filed', irs_disposition: 'pending', label: 'Form 941-X Q2 2026 #1' };

    const readOnlyLinkedDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 102,
      company_id: 20,
      module_enabled: false,
      linked_w2c_batch_id: 301,
      linked_w2c_batch: linkedW2c,
      linked_form_941x_id: 401,
      linked_form_941x: linked941x,
    };

    apiMocks.show.mockResolvedValue({ data: readOnlyLinkedDetail });
    apiMocks.linkableAmendments.mockResolvedValue({
      data: { w2c_batches: [linkedW2c], form_941x_corrections: [linked941x] },
    });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?notice_id=102']}>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(102, expect.any(AbortSignal)));

    expect(within(dialog).getByTestId('read-only-history-banner')).toBeTruthy();

    const w2cLink = within(dialog).getByTestId('detail-linked-w2c-link') as HTMLAnchorElement;
    expect(w2cLink.getAttribute('href')).toBe('/app/w2c-corrections?batch_id=301&company_id=20');
    expect(w2cLink.textContent).toContain('W-2c batch 2025-1');

    const f941xLink = within(dialog).getByTestId('detail-linked-form-941x-link') as HTMLAnchorElement;
    expect(f941xLink.getAttribute('href')).toBe('/app/form-941x?correction_id=401&company_id=20');
    expect(f941xLink.textContent).toContain('Form 941-X Q2 2026 #1');

    // Selectors are disabled when switch is OFF
    expect((within(dialog).getByLabelText('Linked W-2c batch') as HTMLSelectElement).disabled).toBe(true);
    expect((within(dialog).getByLabelText('Linked Form 941-X correction') as HTMLSelectElement).disabled).toBe(true);
  });

  it('saves edited linked amendments on an active notice detail dialog', async () => {
    const linkedW2c = { id: 301, tax_year: 2025, sequence_number: 1, target_agencies: ['ssa', 'drt'], status: 'draft', label: 'W-2c batch 2025-1' };
    const linked941x = { id: 401, tax_year: 2026, quarter: 2, sequence_number: 1, process_type: 'underreported', amendment_track: 'adjustment', status: 'draft', irs_disposition: 'pending', label: 'Form 941-X Q2 2026 #1' };

    const activeDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 101,
      company_id: 20,
      module_enabled: true,
      linked_w2c_batch_id: null,
      linked_w2c_batch: null,
      linked_form_941x_id: null,
      linked_form_941x: null,
    };
    const updatedDetail: AgencyNoticeDetail = {
      ...activeDetail,
      lock_version: activeDetail.lock_version + 1,
      linked_w2c_batch_id: 301,
      linked_w2c_batch: linkedW2c,
      linked_form_941x_id: 401,
      linked_form_941x: linked941x,
    };

    apiMocks.show.mockResolvedValue({ data: activeDetail });
    apiMocks.update.mockResolvedValue({ data: updatedDetail });
    apiMocks.linkableAmendments.mockResolvedValue({
      data: { w2c_batches: [linkedW2c], form_941x_corrections: [linked941x] },
    });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?notice_id=101']}>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(within(dialog).getByRole('option', { name: /W-2c batch 2025-1/ })).toBeTruthy());

    fireEvent.change(within(dialog).getByLabelText('Linked W-2c batch'), { target: { value: '301' } });
    fireEvent.change(within(dialog).getByLabelText('Linked Form 941-X correction'), { target: { value: '401' } });
    fireEvent.click(within(dialog).getByRole('button', { name: /Save changes/i }));

    await waitFor(() =>
      expect(apiMocks.update).toHaveBeenCalledWith(
        101,
        expect.objectContaining({
          linked_w2c_batch_id: 301,
          linked_form_941x_id: 401,
          lock_version: activeDetail.lock_version,
        }),
      ),
    );
    expect(await within(dialog).findByTestId('detail-linked-w2c-link')).toBeTruthy();
    expect(within(dialog).getByTestId('detail-linked-form-941x-link')).toBeTruthy();
  });

  it('renders stored linked-amendment metadata on created and status-transition timeline events without rewriting history or duplicating note_added summaries', async () => {
    const timelineDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 102,
      company_id: 20,
      module_enabled: true,
      // Current notice links differ from historical events to verify events use event.metadata only
      linked_w2c_batch_id: 309,
      linked_w2c_batch: {
        id: 309,
        tax_year: 2026,
        sequence_number: 9,
        target_agencies: ['ssa'],
        status: 'draft',
        label: 'W-2c batch 2026-9',
      },
      linked_form_941x_id: null,
      linked_form_941x: null,
      events: [
        {
          id: 11,
          event_type: 'created',
          actor_id: 1,
          actor_name: 'Admin Operator',
          client_document_id: null,
          document_file_name: null,
          document_title: null,
          from_status: null,
          to_status: 'open',
          note: 'Initial intake',
          metadata: {
            linked_w2c_batch_id: 301,
            linked_w2c_batch_label: 'W-2c batch 2025-1',
            linked_form_941x_id: 401,
            linked_form_941x_label: 'Form 941-X Q2 2026 #1',
          },
          occurred_at: '2026-12-04T02:00:00Z',
          created_at: '2026-12-04T02:00:00Z',
        },
        {
          id: 12,
          event_type: 'status_changed',
          actor_id: 1,
          actor_name: 'Admin Operator',
          client_document_id: null,
          document_file_name: null,
          document_title: null,
          from_status: 'open',
          to_status: 'in_progress',
          note: 'Moved to payroll review',
          metadata: {
            from_linked_w2c_batch_id: 301,
            to_linked_w2c_batch_id: 302,
            to_linked_w2c_batch_label: 'W-2c batch 2025-2',
            from_linked_form_941x_id: 401,
            to_linked_form_941x_id: null,
            to_linked_form_941x_label: null,
          },
          occurred_at: '2026-12-04T03:00:00Z',
          created_at: '2026-12-04T03:00:00Z',
        },
        {
          id: 13,
          event_type: 'response_recorded',
          actor_id: 1,
          actor_name: 'Admin Operator',
          client_document_id: null,
          document_file_name: null,
          document_title: null,
          from_status: 'in_progress',
          to_status: 'response_sent',
          note: null,
          metadata: {
            receipt_reference: 'IRS-EFX-900',
            from_linked_w2c_batch_id: 302,
            to_linked_w2c_batch_id: 305,
          },
          occurred_at: '2026-12-04T04:00:00Z',
          created_at: '2026-12-04T04:00:00Z',
        },
        {
          id: 14,
          event_type: 'note_added',
          actor_id: 1,
          actor_name: 'Admin Operator',
          client_document_id: null,
          document_file_name: null,
          document_title: null,
          from_status: null,
          to_status: null,
          note: 'Linked Form 941-X Q3 2026 #2 — Verified filing',
          metadata: {
            from_linked_form_941x_id: null,
            to_linked_form_941x_id: 402,
            to_linked_form_941x_label: 'Form 941-X Q3 2026 #2',
          },
          occurred_at: '2026-12-04T05:00:00Z',
          created_at: '2026-12-04T05:00:00Z',
        },
      ],
    };

    apiMocks.show.mockResolvedValue({ data: timelineDetail });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?notice_id=102']}>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const dialog = await screen.findByRole('dialog');
    const timeline = await within(dialog).findByRole('region', { name: 'Notice activity timeline' });
    const items = within(timeline).getAllByRole('listitem');
    expect(items).toHaveLength(4);

    // 1. created event renders stored labels (not the notice's current W-2c batch 2026-9)
    expect(items[0].textContent).toContain('Linked W-2c batch 2025-1; Linked Form 941-X Q2 2026 #1');
    expect(items[0].textContent).toContain('Initial intake');
    expect(items[0].textContent).not.toContain('W-2c batch 2026-9');

    // 2. status_changed event renders link/unlink summary alongside staff note
    expect(items[1].textContent).toContain('Linked W-2c batch 2025-2; Unlinked Form 941-X correction');
    expect(items[1].textContent).toContain('Moved to payroll review');

    // 3. response_recorded falls back to ID when label is omitted
    expect(items[2].textContent).toContain('Linked W-2c batch #305');

    // 4. note_added already includes link summary in event.note — do not duplicate it
    expect(items[3].textContent).toContain('Linked Form 941-X Q3 2026 #2 — Verified filing');
    expect(within(items[3]).queryByText('Linked Form 941-X Q3 2026 #2')).toBeNull();
  });

  it('hides the Overdue badge when status is response_sent and clears the file input after upload', async () => {
    const responseSentNotice: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 109,
      module_enabled: true,
      status: 'response_sent',
      overdue: true,
      due_soon: true,
      response_due_on: '2026-11-01',
    };
    apiMocks.list.mockResolvedValue({
      ...sampleQueue,
      data: [responseSentNotice],
    });
    apiMocks.show.mockResolvedValue({ data: responseSentNotice });
    apiMocks.uploadDocument.mockResolvedValue({
      data: {
        ...responseSentNotice,
        documents: [
          {
            id: 501,
            client_document_id: 901,
            role: 'response_packet',
            title: 'Response letter',
            file_name: 'response.pdf',
            content_type: 'application/pdf',
            file_size: 1024,
            category: 'tax_notice',
            visible_to_client: false,
            evidence_retained: true,
            scan_status: 'clean',
            attached_by_id: 1,
            attached_by_name: 'Admin',
            attached_at: '2026-12-07T00:05:00+10:00',
          },
        ],
      },
    });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?notice_id=109']}>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const dialog = await screen.findByRole('dialog');
    expect(screen.queryByText('Overdue (ChST)')).toBeNull();
    expect(within(dialog).queryByText('Overdue (ChST)')).toBeNull();

    const user = userEvent.setup();
    const fileInput = within(dialog).getByLabelText('Upload notice file') as HTMLInputElement;
    const pdf = new File(['%PDF-1.4'], 'response.pdf', { type: 'application/pdf' });
    await user.upload(fileInput, pdf);
    expect(fileInput.value).toBe('C:\\fakepath\\response.pdf');
    const uploadBtn = within(dialog).getByRole('button', { name: 'Upload & retain' });
    expect(uploadBtn.className).toContain('min-h-11');
    fireEvent.click(uploadBtn);

    await waitFor(() => expect(apiMocks.uploadDocument).toHaveBeenCalled());
    expect(fileInput.value).toBe('');
  });

  it('renders Log Agency Notice and Refresh in the page header before the routing guidance and KPI cards', async () => {
    render(
      <MemoryRouter>
        <AgencyNotices />
      </MemoryRouter>,
    );

    await screen.findByTestId('summary-overdue-count');
    const header = screen.getByRole('banner');
    const logButton = within(header).getByRole('button', { name: /Log Agency Notice/i });
    const refreshButton = within(header).getByRole('button', { name: /Refresh/i });
    const summaryKpi = screen.getByTestId('summary-overdue-count');

    expect(logButton).toBeTruthy();
    expect(refreshButton).toBeTruthy();
    expect(refreshButton.className).toContain('min-h-11');
    expect(
      Boolean(logButton.compareDocumentPosition(summaryKpi) & Node.DOCUMENT_POSITION_FOLLOWING),
    ).toBe(true);
  });

  it('uses plain-English staff-only tax notice copy in the detail dialog without rendering raw tax_notice enum text', async () => {
    const editableDetail: AgencyNoticeDetail = {
      ...switchOffDetail,
      id: 101,
      company_id: 10,
      module_enabled: true,
    };
    apiMocks.show.mockResolvedValue({ data: editableDetail });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?notice=101']}>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(within(dialog).getByText(/staff-only tax notice documents/i)).toBeTruthy());
    expect(within(dialog).getByText('Upload staff-only tax notice file')).toBeTruthy();
    expect(within(dialog).getByText(/Staff-only tax notice/)).toBeTruthy();
    expect(dialog.textContent).not.toContain('tax_notice');
  });

  it('syncs status filter and selected notice ID with URL query params across reload and dialog close', async () => {
    apiMocks.show.mockResolvedValue({ data: { ...switchOffDetail, id: 101 } });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?status=all&notice=101']}>
        <AgencyNotices />
        <LocationSearchProbe />
      </MemoryRouter>,
    );

    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenCalledWith(
        expect.objectContaining({ status: 'all', page: 1 }),
        expect.any(AbortSignal),
      ),
    );
    expect((screen.getByLabelText('Status', { selector: '#notice-filter-status' }) as HTMLSelectElement).value).toBe('all');

    // Initial URL ?notice=101 opens detail dialog immediately
    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(101, expect.any(AbortSignal)));

    // Closing the dialog removes notice from URL while preserving status=all
    fireEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.getByTestId('location-search').textContent).toBe('?status=all');

    // Changing status filter updates URL cleanly
    fireEvent.change(screen.getByLabelText('Status'), { target: { value: 'overdue' } });
    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenCalledWith(
        expect.objectContaining({ status: 'overdue', page: 1 }),
        expect.any(AbortSignal),
      ),
    );
    expect(screen.getByTestId('location-search').textContent).toBe('?status=overdue');

    // Opening a notice from the queue writes notice=<id> alongside the current status filter
    apiMocks.show.mockResolvedValue({ data: { ...switchOffDetail, id: 102 } });
    fireEvent.click(screen.getByRole('button', { name: 'Open notice #102 (DRT-W1 for Pacific Crest Builders)' }));
    await screen.findByRole('dialog');
    expect(screen.getByTestId('location-search').textContent).toBe('?status=overdue&notice=102');

    // Closing again removes notice, and resetting status to active clears status param
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    fireEvent.change(screen.getByLabelText('Status'), { target: { value: 'active' } });
    expect(screen.getByTestId('location-search').textContent).toBe('');
  });

  it('displays status_label for partially filed combined W-2c batches in amendment dropdowns and link chips', async () => {
    const partialW2c = {
      id: 77,
      tax_year: 2025,
      sequence_number: 1,
      target_agencies: ['ssa', 'drt'],
      status: 'filed',
      status_label: 'SSA pending · Guam DRT filed',
      label: 'W-2c batch 2025-1',
    };
    apiMocks.list.mockResolvedValue({
      ...sampleQueue,
      data: [{ ...sampleQueue.data[0], id: 101, linked_w2c_batch_id: 77, linked_w2c_batch: partialW2c }],
    });
    apiMocks.linkableAmendments.mockResolvedValue({
      data: {
        w2c_batches: [partialW2c],
        form_941x_corrections: [],
      },
    });
    apiMocks.show.mockResolvedValue({
      data: { ...switchOffDetail, id: 101, module_enabled: true, linked_w2c_batch_id: 77, linked_w2c_batch: partialW2c },
    });

    render(
      <MemoryRouter initialEntries={['/app/agency-notices?notice=101']}>
        <AgencyNotices />
      </MemoryRouter>,
    );

    const dialog = await screen.findByRole('dialog');
    const select = await within(dialog).findByLabelText('Linked W-2c batch');
    await waitFor(() => expect(select.textContent).toContain('W-2c batch 2025-1 (SSA pending · Guam DRT filed)'));
    expect(within(dialog).getByTestId('detail-linked-w2c-link').textContent).toContain('W-2c batch 2025-1 (SSA pending · Guam DRT filed)');
    expect(screen.getByTestId('notice-linked-w2c-link-101').textContent).toContain('W-2c batch 2025-1 (SSA pending · Guam DRT filed)');
  });

  it('honors company_id, status=overdue, and inbox return link from the Payroll Run Board', async () => {
    render(
      <MemoryRouter initialEntries={['/app/agency-notices?status=overdue&company_id=10&inbox=%2Fapp%2Fclient-inbox%3Fview%3Druns']}>
        <AgencyNotices />
        <LocationSearchProbe />
      </MemoryRouter>,
    );

    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenCalledWith(
        expect.objectContaining({ company_id: '10', status: 'overdue', page: 1 }),
        expect.any(AbortSignal),
      ),
    );
    expect((screen.getByLabelText('Client', { selector: '#notice-filter-client' }) as HTMLSelectElement).value).toBe('10');
    expect((screen.getByLabelText('Status', { selector: '#notice-filter-status' }) as HTMLSelectElement).value).toBe('overdue');

    const backLink = screen.getByRole('link', { name: 'Back to Inbox' });
    expect(backLink.getAttribute('href')).toBe('/app/client-inbox?view=runs');

    fireEvent.change(screen.getByLabelText('Client', { selector: '#notice-filter-client' }), { target: { value: '' } });
    await waitFor(() =>
      expect(apiMocks.list).toHaveBeenLastCalledWith(
        expect.objectContaining({ company_id: undefined, status: 'overdue', page: 1 }),
        expect.any(AbortSignal),
      ),
    );
    expect(screen.getByTestId('location-search').textContent).toBe('?status=overdue&inbox=%2Fapp%2Fclient-inbox%3Fview%3Druns');
  });
});

describe('AgencyNotices when logging is turned off', () => {
  const offQueue = (): AgencyNoticeQueueResponse => ({ ...sampleQueue, meta: { ...sampleQueue.meta, eligible_companies: [] } });

  beforeEach(() => {
    Object.values(apiMocks).forEach(mock => mock.mockReset());
    apiMocks.list.mockResolvedValue(offQueue());
    apiMocks.assignees.mockResolvedValue({ data: [] });
    accessState.activeCompany = { id: 10, name: 'Coral Reef Demo Co' };
    accessState.moduleStatus.mockReset();
    accessState.moduleStatus.mockResolvedValue(moduleStatus('entitled_off'));
  });

  const moduleStatus = (combined: string, practiceCopy = false) => ({
    practice_copy: practiceCopy, modules: [{ key: 'payroll.filing_corrections_and_notices', label: 'Corrected filings, notices & commit receipts', on: false, combined_status: combined, enforcement_scope: 'organization', history: [] }],
  });

  afterEach(() => {
    cleanup();
    accessState.canManageOrganization = false;
    accessState.activeCompany = undefined;
  });

  it('says who turns it on and where, and offers no Log button that cannot work', async () => {
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);

    expect(await screen.findByText('Logging letters is turned off for your clients')).toBeTruthy();
    expect(screen.getByText(/Ask the person who manages access for your payroll firm/)).toBeTruthy();
    expect(accessState.moduleStatus).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: /Log Agency Notice/i })).toBeNull();
    expect(screen.getByRole('link', { name: 'See Modules for Coral Reef Demo Co' }).getAttribute('href'))
      .toBe('/companies/10/operating-profile#company-modules');
  });

  it('tells an organization admin they can turn it on, with a link to the switch', async () => {
    accessState.canManageOrganization = true;
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);

    expect(await screen.findByText(/You can turn it on for each client/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Turn it on for Coral Reef Demo Co' }).getAttribute('href'))
      .toBe('/companies/10/operating-profile#company-modules');
  });

  it('tells an admin it couldn’t check, not to ask an admin, when the switch can’t be read', async () => {
    accessState.canManageOrganization = true;
    accessState.moduleStatus.mockRejectedValue(new Error('offline'));
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);

    expect(await screen.findByText(/We couldn’t check whether it can be turned on for Coral Reef Demo Co/)).toBeTruthy();
    expect(screen.queryByText(/Ask an admin/)).toBeNull();
    expect(screen.getByRole('link', { name: 'See Modules for Coral Reef Demo Co' })).toBeTruthy();
  });

  it('does not tell an admin they can turn it on when the plan does not include it', async () => {
    accessState.canManageOrganization = true;
    accessState.moduleStatus.mockResolvedValue(moduleStatus('not_in_plan'));
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);

    expect(await screen.findByText(/isn’t in your organization’s plan, so it can’t be turned on for Coral Reef Demo Co/)).toBeTruthy();
    expect(screen.queryByText(/You can turn it on/)).toBeNull();
    expect(screen.queryByRole('link', { name: /Turn it on/ })).toBeNull();
    expect(screen.getByRole('link', { name: 'See Modules for Coral Reef Demo Co' })).toBeTruthy();
  });

  it('offers no Modules link from a practice copy', async () => {
    accessState.canManageOrganization = true;
    accessState.activeCompany = { id: 11, name: 'Coral Reef Demo Co (practice)', test_workspace: true };
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);

    expect(await screen.findByText(/Practice copies can’t log letters/)).toBeTruthy();
    expect(screen.queryByRole('link', { name: /Modules|Turn it on/ })).toBeNull();
    expect(accessState.moduleStatus).not.toHaveBeenCalled();
  });

  it('shows no Log button while the letters load, and shows it once a client can log one', async () => {
    let finish!: (queue: AgencyNoticeQueueResponse) => void;
    apiMocks.list.mockReturnValue(new Promise(resolve => { finish = resolve; }));
    render(<MemoryRouter><AgencyNotices /></MemoryRouter>);

    expect(screen.queryByRole('button', { name: /Log Agency Notice/i })).toBeNull();
    finish(sampleQueue);
    expect(await screen.findByRole('button', { name: /Log Agency Notice/i })).toBeTruthy();
    expect(screen.queryByText('Logging letters is turned off for your clients')).toBeNull();
  });
});

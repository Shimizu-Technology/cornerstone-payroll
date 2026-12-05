// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  AGENCY_NOTICE_SCOPE_CUE,
  EASTERN_TIME_CUTOFF_MESSAGE,
  hasPayrollTaxRoutingWarning,
} from '@/lib/agency-notice-routing';
import type { AgencyNoticeDetail, AgencyNoticeQueueResponse } from '@/services/agency-notices';
import { AgencyNotices } from './AgencyNotices';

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
}));

vi.mock('@/services/agency-notices', () => ({
  agencyNoticesApi: apiMocks,
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeOrganizationId: 1 }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description }: { title: string; description?: string }) => (
    <header>
      <h1>{title}</h1>
      {description && <p>{description}</p>}
    </header>
  ),
}));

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
      company_name: 'Harbor Freight Guam',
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
    as_of_chst: '2026-12-10',
    timezone: 'Pacific/Guam',
    scope_cue: AGENCY_NOTICE_SCOPE_CUE,
    eastern_time_cutoff_message: EASTERN_TIME_CUTOFF_MESSAGE,
    eligible_companies: [
      { id: 20, name: 'Harbor Freight Guam', is_demo: false },
      { id: 10, name: 'Coral Reef Demo Co', is_demo: true },
    ],
    filter_companies: [
      { id: 20, name: 'Harbor Freight Guam', is_demo: false, module_enabled: false },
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
    expect(hasPayrollTaxRoutingWarning('LTR', '1120S adjustment')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('CP162', '1065 penalty')).toBe(true);
    expect(hasPayrollTaxRoutingWarning('DRT', 'Guam GRT deficiency')).toBe(true);
  });

  it('does not false-positive on payroll withholding notices', () => {
    expect(hasPayrollTaxRoutingWarning('DRT-W1', 'Guam W-1 income tax withheld')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP210', 'Form 941-X withholding adjustment')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('SSA', 'W-2GU mismatch')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('DRT-500', 'Form 500 withholding deposit')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('DRT', 'SWICA notice')).toBe(false);
    expect(hasPayrollTaxRoutingWarning('CP161', 'FICA penalty')).toBe(false);
  });
});

describe('AgencyNotices page', () => {
  beforeEach(() => {
    Object.values(apiMocks).forEach(mock => mock.mockReset());
    apiMocks.list.mockResolvedValue(sampleQueue);
    apiMocks.assignees.mockResolvedValue({ data: [{ id: 2, name: 'Assigned Accountant', role: 'accountant' }] });
    apiMocks.filingRecords.mockResolvedValue({ data: [] });
    apiMocks.linkableDocuments.mockResolvedValue({ data: [] });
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
    expect(screen.getByTestId('summary-overdue-count').textContent).toBe('0');
    expect(screen.getByTestId('summary-open-count').textContent).toBe('1');
    expect(screen.getByText(/\+1 demo active \(excluded from live overdue counts\)/)).toBeTruthy();

    // Demo badge appears once (only on demo row)
    expect(screen.getAllByText('Demo')).toHaveLength(1);
    // ET cutoff warning appears once (only on IRS row, NOT Guam DRT row)
    expect(screen.getAllByText(EASTERN_TIME_CUTOFF_MESSAGE)).toHaveLength(1);
    expect(screen.getByText('Overdue (ChST)')).toBeTruthy();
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
});

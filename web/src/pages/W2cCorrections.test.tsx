// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { emptyValues, type W2cValues } from '@/lib/w2c-corrections';
import type { W2cAccessMeta, W2cBatchDetail, W2cBatchSummary, W2cItem } from '@/services/w2c-corrections';
import { W2cCorrections } from './W2cCorrections';

const apiMocks = vi.hoisted(() => ({
  list: vi.fn(),
  show: vi.fn(),
  create: vi.fn(),
  update: vi.fn(),
  originalFilingRecords: vi.fn(),
  employeeOptions: vi.fn(),
  linkableDocuments: vi.fn(),
  suggestions: vi.fn(),
  employeeBaseline: vi.fn(),
  attestSharedBaseline: vi.fn(),
  upsertItem: vi.fn(),
  removeItem: vi.fn(),
  updateFurnishing: vi.fn(),
  step: vi.fn(),
  void: vi.fn(),
  confirmSsaComplete: vi.fn(),
  recordForm8508Waiver: vi.fn(),
  attestManualSsaReview: vi.fn(),
  efw2cDownload: vi.fn(),
  recordAmendmentFiling: vi.fn(),
  updateDrtSibling: vi.fn(),
  uploadEvidence: vi.fn(),
  linkEvidence: vi.fn(),
  downloadEvidence: vi.fn(),
  summaryPdf: vi.fn(),
}));

vi.mock('@/services/w2c-corrections', () => ({ w2cCorrectionsApi: apiMocks }));

const companyMock = vi.hoisted(() => ({
  activeCompanyId: 7 as number | null,
  activeCompany: { id: 7, name: 'Harbor Supply Co' },
  companies: [
    { id: 7, name: 'Harbor Supply Co' },
    { id: 20, name: 'Pacific Crest Builders' },
  ],
  switchCompany: vi.fn(),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => companyMock,
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, actions }: { title: string; actions?: React.ReactNode }) => (
    <header>
      <h1>{title}</h1>
      {actions}
    </header>
  ),
}));

const values = (overrides: Partial<W2cValues> = {}): W2cValues => ({
  ...emptyValues(),
  first_name: 'Ana',
  last_name: 'Reyes',
  wages_tips_other_comp: '50000.00',
  social_security_wages: '50000.00',
  box12: { D: '1500.00' },
  ...overrides,
});

const meta = (overrides: Partial<W2cAccessMeta> = {}): W2cAccessMeta => ({
  switch_on: true,
  practice_copy: false,
  writable: true,
  batch_count: 1,
  guam_today: '2026-12-10',
  ...overrides,
});

const summary: W2cBatchSummary = {
  id: 41,
  tax_year: 2025,
  sequence_number: 1,
  display_name: 'W-2c batch 2025-1',
  status: 'draft',
  target_agencies: ['ssa', 'drt'],
  reason_summary: 'Box 3 understated',
  item_count: 1,
  furnished_count: 0,
  ssa_original_complete_verified: false,
  baseline_verified: false,
  prepared_by_name: 'Admin Operator',
  lock_version: 3,
  created_at: '2026-12-09T00:00:00Z',
  updated_at: '2026-12-09T00:00:00Z',
};

const item: W2cItem = {
  id: 501,
  employee_id: 9,
  employee_name: 'Ana Reyes',
  before_ssn_masked: 'XXX-XX-6789',
  after_ssn_masked: 'XXX-XX-6789',
  ssn_changed: false,
  before_values: values(),
  after_values: values({ social_security_wages: '51000.00' }),
  delta_values: { social_security_wages: '1000.00' },
  changed_fields: ['social_security_wages'],
  correction_reason: 'Missed bonus',
  touches_federal_fica: true,
  touches_guam_withholding: false,
  furnishing_method: 'pending',
  furnished_at: null,
  furnished_by_name: null,
  cumulative_baselines: { ssa: null, drt: null },
  divergent_shared_fields: [],
};

const detail = (overrides: Partial<W2cBatchDetail> = {}): W2cBatchDetail => ({
  ...summary,
  company_id: 7,
  company_name: 'Harbor Supply Co',
  demo: false,
  originals: {
    ssa: { source: null, filing_record: null, external_reference: null, external_document: null, evidence_history: [] },
    drt: { source: null, filing_record: null, external_reference: null, external_document: null, evidence_history: [] },
  },
  ssa_complete: { verified: false, verified_on: null, reference_or_note: null, verified_by_name: null, original_source: null },
  drt_sibling_tracking: { channel: null, status: 'not_started', reference: null, submitted_on: null, notes: null, updated_at: null, updated_by_name: null },
  baseline: { verified_at: null, verified_by_name: null },
  shared_baseline: { required: false, attested: false, verified_on: null, reference_or_note: null, verified_by_name: null },
  reviewed_at: null,
  reviewed_by_name: null,
  inputs_fingerprint: null,
  evidence_history: [],
  items: [item],
  w3c_totals: {
    employee_count: 1,
    federal_fica_count: 1,
    guam_withholding_count: 0,
    boxes: { social_security_wages: { before: '50000.00', after: '51000.00', difference: '1000.00' } },
    box12: {},
  },
  readiness: { review_blockers: ['Verify the Previously Reported values.'], ready_blockers: [] },
  permissions: { writable: true, switch_on: true, editable: true, can_mark_ready: true },
  ...overrides,
});

function CurrentAddress() {
  const { search } = useLocation();
  return <output data-testid="current-address">{search}</output>;
}

function renderPage(initialEntries?: string[]) {
  return render(
    <MemoryRouter initialEntries={initialEntries}>
      <W2cCorrections />
      <CurrentAddress />
    </MemoryRouter>,
  );
}

beforeEach(() => {
  Object.values(apiMocks).forEach((mock) => mock.mockReset());
  companyMock.activeCompanyId = 7;
  companyMock.activeCompany = { id: 7, name: 'Harbor Supply Co' };
  companyMock.switchCompany.mockReset();
  apiMocks.list.mockResolvedValue({ data: [summary], meta: meta() });
  apiMocks.show.mockResolvedValue({ data: detail(), meta: meta() });
  apiMocks.employeeOptions.mockResolvedValue({ data: [{ id: 9, name: 'Ana Reyes', ssn_masked: 'XXX-XX-3456', active: true }] });
  apiMocks.originalFilingRecords.mockResolvedValue({ data: [] });
  apiMocks.linkableDocuments.mockResolvedValue({ data: [] });
  apiMocks.employeeBaseline.mockResolvedValue({ data: { employee_id: 9, baselines: { ssa: null, drt: null } } });
});

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => { resolve = done; });
  return { promise, resolve };
}

async function openEditor() {
  renderPage();
  fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
  fireEvent.click(await screen.findByRole('button', { name: /Add employee/ }));
  const dialog = await screen.findByRole('dialog');
  await waitFor(() => expect(within(dialog).getAllByRole('option').length).toBeGreaterThan(1));
  return dialog;
}

afterEach(() => cleanup());

describe('W2cCorrections', () => {
  it('starts a correction for the year and agency on the filing link and sends the original record ID', async () => {
    apiMocks.create.mockResolvedValue({ data: detail({ tax_year: 2026 }), meta: meta() });
    renderPage(['/app/w2c-corrections?company_id=7&tax_year=2026&filing_id=52&agency=drt']);
    const dialog = await screen.findByRole('dialog', { name: 'New W-2c batch' });
    expect((within(dialog).getByLabelText('Tax year') as HTMLInputElement).value).toBe('2026');
    expect((within(dialog).getByLabelText('Agencies') as HTMLSelectElement).value).toBe('drt');
    fireEvent.change(within(dialog).getByLabelText('Reason for the corrections'), { target: { value: 'Client reported an incorrect name' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Start batch' }));
    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(7, {
      tax_year: 2026, target_agencies: ['drt'], reason_summary: 'Client reported an incorrect name', drt_original_filing_record_id: 52,
    }));
    await waitFor(() => expect(screen.getByTestId('current-address').textContent).toBe(''));
  });

  it('opens an existing batch on a filing link after reload and keeps other years and manual creation available', async () => {
    const matching = { ...summary, id: 65, tax_year: 2026, display_name: 'W-2c batch 2026-1', drt_original_filing_record_id: 52 };
    apiMocks.list.mockResolvedValue({ data: [matching, summary], meta: meta() });
    apiMocks.show.mockResolvedValue({ data: detail(matching), meta: meta() });
    renderPage(['/app/w2c-corrections?company_id=7&tax_year=2026&filing_id=52&agency=drt']);
    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(7, 65, expect.any(AbortSignal)));
    expect(screen.getByTestId('current-address').textContent).toBe('');
    expect(screen.queryByRole('dialog', { name: 'New W-2c batch' })).toBeNull();
    expect(screen.getByRole('button', { name: /W-2c batch 2025-1/ })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'New W-2c batch' }));
    const dialog = screen.getByRole('dialog', { name: 'New W-2c batch' });
    expect((within(dialog).getByLabelText('Tax year') as HTMLInputElement).readOnly).toBe(false);
    expect((within(dialog).getByLabelText('Agencies') as HTMLSelectElement).value).toBe('ssa,drt');
  });

  it('clears the filing link on close without treating another agency or year as a match', async () => {
    apiMocks.list.mockResolvedValue({ data: [
      { ...summary, drt_original_filing_record_id: 52 },
      { ...summary, id: 65, tax_year: 2026, ssa_original_filing_record_id: 52 },
    ], meta: meta() });
    renderPage(['/app/w2c-corrections?company_id=7&tax_year=2026&filing_id=52&agency=drt']);
    const dialog = await screen.findByRole('dialog', { name: 'New W-2c batch' });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.getByTestId('current-address').textContent).toBe(''));
    expect(screen.queryByRole('dialog', { name: 'New W-2c batch' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'New W-2c batch' }));
    expect((screen.getByLabelText('Tax year') as HTMLInputElement).readOnly).toBe(false);
  });

  it('previews a name change and the on-file SSN without showing the full previously reported number', async () => {
    apiMocks.upsertItem.mockResolvedValue({ data: detail(), meta: meta() });
    const dialog = await openEditor();
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    fireEvent.change(within(dialog).getByLabelText('Previously Reported SSN'), { target: { value: '000-00-6789' } });
    fireEvent.change(within(dialog).getByLabelText('Correct SSN'), { target: { value: 'on_file' } });
    expect(within(dialog).getByText(/SSN: XXX-XX-6789 → XXX-XX-3456 on file/)).toBeTruthy();
    expect(within(dialog).getByTestId('w2c-change-count').textContent).toBe('1 item will print as corrections.');
    expect(dialog.textContent).not.toContain('000-00-6789');
    fireEvent.change(within(dialog).getByLabelText('Last name previously reported'), { target: { value: 'Previous' } });
    expect(within(dialog).getByText(/Last name: Previous/)).toBeTruthy();
    expect(within(dialog).getByTestId('w2c-change-count').textContent).toBe('2 items will print as corrections.');
    await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Save correction' }) as HTMLButtonElement).disabled).toBe(false));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save correction' }));
    await waitFor(() => expect(apiMocks.upsertItem).toHaveBeenCalledWith(7, 41, expect.objectContaining({ use_employee_ssn_for_after: true })));
  });

  it('does not promise an SSN correction when the last four digits match', async () => {
    const dialog = await openEditor();
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    fireEvent.change(within(dialog).getByLabelText('Previously Reported SSN'), { target: { value: '000-00-3456' } });
    fireEvent.change(within(dialog).getByLabelText('Correct SSN'), { target: { value: 'on_file' } });
    expect(within(dialog).getByTestId('w2c-change-count').textContent).toBe('The SSN prints only if the full numbers differ.');
    fireEvent.change(within(dialog).getByLabelText('Last name previously reported'), { target: { value: 'Previous' } });
    expect(within(dialog).getByTestId('w2c-change-count').textContent)
      .toBe('1 item will print as corrections. The SSN prints only if the full numbers differ.');
  });

  it('opens the working batch on a filing link, not a newer voided one', async () => {
    const working = { ...summary, id: 65, tax_year: 2026, display_name: 'W-2c batch 2026-1', drt_original_filing_record_id: 52 };
    apiMocks.list.mockResolvedValue({ data: [{ ...working, id: 66, status: 'voided', display_name: 'W-2c batch 2026-2' }, working], meta: meta() });
    apiMocks.show.mockResolvedValue({ data: detail(working), meta: meta() });
    renderPage(['/app/w2c-corrections?company_id=7&tax_year=2026&filing_id=52&agency=drt']);
    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(7, 65, expect.any(AbortSignal)));
    expect(apiMocks.show).not.toHaveBeenCalledWith(7, 66, expect.anything());
  });

  it('lists batches and shows masked SSNs, blockers, deltas, and W-3c totals in the detail', async () => {
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    expect((await screen.findByTestId('item-ssn-501')).textContent).toContain('XXX-XX-6789');
    expect(screen.getByText('Verify the Previously Reported values.')).toBeTruthy();
    const card = screen.getByRole('article', { name: 'Correction for Ana Reyes' });
    expect(within(card).getByText('Box 3 Social security wages')).toBeTruthy();
    expect(within(card).getByText('+$1,000.00')).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Company W-3c totals' })).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Mark reviewed' }) as HTMLButtonElement).disabled).toBe(true);
    expect(document.body.textContent).not.toMatch(/\d{3}-?\d{2}-?\d{4}/);
  });

  it('shows a read-only banner and hides writes when the switch is off', async () => {
    apiMocks.list.mockResolvedValue({ data: [summary], meta: meta({ switch_on: false, writable: false }) });
    apiMocks.show.mockResolvedValue({ data: detail({ permissions: { writable: false, switch_on: false, editable: false, can_mark_ready: false } }), meta: meta({ switch_on: false, writable: false }) });
    renderPage();

    expect(await screen.findByTestId('w2c-read-only-banner')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /New W-2c batch/ })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /W-2c batch 2025-1/ }));
    expect(((await screen.findByRole('button', { name: /Summary PDF/ })) as HTMLButtonElement).disabled).toBe(false);
    expect(screen.queryByRole('button', { name: /Add employee/ })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Verify Previously Reported' })).toBeNull();
  });

  it('displays SSA channel eligibility, wage-reduction manual review, admin-gated EFW2C download, and records SSA/DRT filings', async () => {
    const channelDetail = detail({
      status: 'ready_to_file',
      ssa_submission_channel: 'efw2c_upload',
      manual_ssa_review_required: true,
      ssa_complete: { verified: true, verified_on: '2026-02-05', reference_or_note: 'BSO Complete', verified_by_name: 'Admin', original_source: 'in_app' },
      channel_eligibility: {
        targets_ssa: true,
        required_filing_year: 2026,
        threshold_applied: 10,
        threshold_rule: '2024_plus_10_aggregate',
        original_medium: 'electronic',
        efile_required_for_original: true,
        original_return_count: 18,
        ssa_reportable_count: 1,
        guam_only_excluded_count: 1,
        recommended_channel: 'efw2c_upload',
        selected_channel: 'efw2c_upload',
        effective_channel: 'efw2c_upload',
        allowed_channels: ['efw2c_upload', 'bso_direct_entry'],
        blocked_channels: { paper_ssa: 'Original return was required to be e-filed.' },
        form_8508_waiver_documented: false,
        form_8508_waiver: null,
        wage_reduction_cutoff_date: '2026-04-15',
        wage_reduction_item_ids: [501],
        wage_reduction_outside_window: true,
        manual_ssa_review_required: true,
        manual_ssa_review_reasons: ['SSA wage reduction is outside the 3-year, 3-month, 15-day statutory correction window.'],
        manual_ssa_review_attested: true,
        manual_ssa_review: { attested: true, reviewed_on: '2026-03-01', exception_proof_reference: 'CPA-MEMO-1', reviewed_by_name: 'Admin' },
        eligible: true,
        blockers: [],
      },
      efw2c_download: { recorded: false, latest_digest: null, downloaded_at: null, downloaded_by_name: null, rcw_count: null, rco_count: null },
      filing_records: { ssa: null, drt: null },
      amendment_chains: {
        ssa: { chain_head_id: 10, effective_baseline_id: 10, in_flight_amendment_id: null, linked_filing_record_id: null, linked_status: null, can_record_submission: true, event_type: 'submitted' },
        drt: { chain_head_id: 11, effective_baseline_id: 11, in_flight_amendment_id: null, linked_filing_record_id: null, linked_status: null, can_record_submission: true, event_type: 'submitted' },
      },
      permissions: {
        writable: true,
        switch_on: true,
        editable: false,
        can_mark_ready: true,
        can_download_efw2c: true,
        demo_efw2c_blocked: false,
        can_attest_manual_ssa_review: true,
      },
    });
    apiMocks.show.mockResolvedValue({ data: channelDetail, meta: meta() });
    apiMocks.efw2cDownload.mockResolvedValue({ blob: new Blob(['RCA']), filename: 'harbor-2025-W2C-1-EFW2C.txt' });
    apiMocks.recordAmendmentFiling.mockResolvedValue({});
    const createObjectUrl = vi.fn(() => 'blob:efw2c');
    const revokeObjectUrl = vi.fn();
    vi.stubGlobal('URL', { createObjectURL: createObjectUrl, revokeObjectURL: revokeObjectUrl });

    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    expect(await screen.findByTestId('ssa-channel-panel')).toBeTruthy();
    expect(screen.getByText(/Required filing year 2026/)).toBeTruthy();
    expect(screen.getByText(/1 Guam-only Box 1-2 employee excluded/)).toBeTruthy();
    expect(screen.getByTestId('ssa-wage-reduction-warning')).toBeTruthy();
    expect(screen.getByTestId('ssa-blocked-channels').textContent).toContain('Original return was required to be e-filed.');

    fireEvent.click(screen.getByRole('button', { name: /Download SSA EFW2C \(1,024-byte\)/ }));
    await waitFor(() => expect(apiMocks.efw2cDownload).toHaveBeenCalledWith(7, 41));

    const ssaPanel = screen.getByTestId('w2c-filing-ssa');
    fireEvent.change(within(ssaPanel).getByLabelText('Confirmation / receipt number'), { target: { value: 'BSO-9988' } });
    fireEvent.change(within(ssaPanel).getByLabelText('Filing date'), { target: { value: '2026-03-10' } });
    fireEvent.change(within(ssaPanel).getByLabelText('Preparer name'), { target: { value: 'Payroll Admin' } });
    const receiptFile = new File(['%PDF-1.4'], 'bso-receipt.pdf', { type: 'application/pdf' });
    fireEvent.change(within(ssaPanel).getByLabelText('Receipt / filing PDF'), { target: { files: [receiptFile] } });
    fireEvent.click(within(ssaPanel).getByRole('button', { name: /Record SSA W-2c filing/ }));

    await waitFor(() => expect(apiMocks.recordAmendmentFiling).toHaveBeenCalledWith(7, expect.objectContaining({
      agency: 'ssa',
      correction_record_id: 41,
      reference_number: 'BSO-9988',
      expected_head_id: 10,
      expected_effective_baseline_id: 10,
    })));
    vi.unstubAllGlobals();
  });

  it('shows deployed demo block note when demo_efw2c_blocked is true', async () => {
    apiMocks.show.mockResolvedValue({
      data: detail({
        demo: true,
        status: 'ready_to_file',
        channel_eligibility: {
          targets_ssa: true,
          required_filing_year: 2026,
          threshold_applied: 10,
          threshold_rule: '2024_plus_10_aggregate',
          original_medium: 'electronic',
          efile_required_for_original: true,
          original_return_count: 10,
          ssa_reportable_count: 1,
          guam_only_excluded_count: 0,
          recommended_channel: 'efw2c_upload',
          selected_channel: 'efw2c_upload',
          effective_channel: 'efw2c_upload',
          allowed_channels: ['efw2c_upload', 'bso_direct_entry'],
          blocked_channels: {},
          form_8508_waiver_documented: false,
          form_8508_waiver: null,
          wage_reduction_cutoff_date: '2029-04-15',
          wage_reduction_item_ids: [],
          wage_reduction_outside_window: false,
          manual_ssa_review_required: false,
          manual_ssa_review_reasons: [],
          manual_ssa_review_attested: false,
          manual_ssa_review: null,
          eligible: true,
          blockers: [],
        },
        permissions: {
          writable: true,
          switch_on: true,
          editable: false,
          can_mark_ready: true,
          can_download_efw2c: false,
          demo_efw2c_blocked: true,
          can_attest_manual_ssa_review: true,
        },
      }),
      meta: meta(),
    });

    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    expect(await screen.findByTestId('efw2c-demo-blocked')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Download SSA EFW2C/ })).toBeNull();
  });

  it('suggests Correct Information only and saves the item with a live difference', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    apiMocks.suggestions.mockResolvedValue({
      data: { after_values: values({ social_security_wages: '52000.00' }), employee_ssn_on_file: true, employee_ssn_masked: 'XXX-XX-3456', note: '' },
    });
    apiMocks.upsertItem.mockResolvedValue({ data: detail(), meta: meta() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    fireEvent.click(await screen.findByRole('button', { name: /Add employee/ }));

    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(within(dialog).getByRole('option', { name: /Ana Reyes/ })).toBeTruthy());
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    fireEvent.change(within(dialog).getByLabelText('Box 3 Social security wages previously reported'), { target: { value: '50000.00' } });
    fireEvent.change(within(dialog).getByLabelText('First name previously reported'), { target: { value: 'Ana' } });
    fireEvent.change(within(dialog).getByLabelText('Last name previously reported'), { target: { value: 'Reyes' } });
    fireEvent.click(within(dialog).getByRole('button', { name: /Suggest Correct values from payroll/ }));

    await waitFor(() => expect((within(dialog).getByLabelText('Box 3 Social security wages correct information') as HTMLInputElement).value).toBe('52000.00'));
    expect((within(dialog).getByLabelText('Box 3 Social security wages previously reported') as HTMLInputElement).value).toBe('50000.00');
    expect(within(dialog).getByTestId('difference-social_security_wages').textContent).toBe('+$2,000.00');
    expect(within(dialog).getByText(/Previously Reported was not changed/)).toBeTruthy();

    fireEvent.change(within(dialog).getByLabelText('Previously Reported SSN'), { target: { value: '123-45-6789' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save correction' }));

    await waitFor(() => expect(apiMocks.upsertItem).toHaveBeenCalled());
    const [, batchId, input] = apiMocks.upsertItem.mock.calls[0];
    expect(batchId).toBe(41);
    expect(input).toMatchObject({ lock_version: 3, employee_id: 9, before_ssn: '123-45-6789', clear_after_ssn: true });
    expect(input.before_values.social_security_wages).toBe('50000.00');
    expect(input.after_values.social_security_wages).toBe('52000.00');
  });

  it('records how the employee copy was furnished', async () => {
    apiMocks.updateFurnishing.mockResolvedValue({ data: detail({ items: [{ ...item, furnishing_method: 'paper_mailed', furnished_at: '2026-12-09T02:00:00Z', furnished_by_name: 'Admin Operator' }] }), meta: meta() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    fireEvent.change(await screen.findByLabelText('Employee copy'), { target: { value: 'paper_mailed' } });
    fireEvent.change(screen.getByLabelText('Furnished on'), { target: { value: '2026-12-09' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save copy status' }));

    await waitFor(() => expect(apiMocks.updateFurnishing).toHaveBeenCalledWith(7, 41, 501, 'paper_mailed', '2026-12-09'));
    expect(await screen.findByText(/by Admin Operator/)).toBeTruthy();
  });

  it('downloads the summary PDF', async () => {
    const createObjectURL = vi.fn(() => 'blob:summary');
    const revokeObjectURL = vi.fn();
    Object.assign(URL, { createObjectURL, revokeObjectURL });
    apiMocks.summaryPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'w2c_summary.pdf' });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    fireEvent.click(await screen.findByRole('button', { name: /Summary PDF/ }));
    await waitFor(() => expect(apiMocks.summaryPdf).toHaveBeenCalledWith(7, 41));
    expect(createObjectURL).toHaveBeenCalled();
  });

  it('hides Mark ready to file from staff without client administration', async () => {
    const reviewed = { status: 'reviewed' as const, readiness: { review_blockers: [], ready_blockers: [] } };
    apiMocks.show.mockResolvedValue({ data: detail({ ...reviewed, permissions: { writable: true, switch_on: true, editable: false, can_mark_ready: false } }), meta: meta() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    expect(await screen.findByTestId('w2c-ready-permission-note')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Mark ready to file' })).toBeNull();
    cleanup();

    apiMocks.show.mockResolvedValue({ data: detail({ ...reviewed, permissions: { writable: true, switch_on: true, editable: false, can_mark_ready: true } }), meta: meta() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    expect(await screen.findByRole('button', { name: 'Mark ready to file' })).toBeTruthy();
    expect(screen.queryByTestId('w2c-ready-permission-note')).toBeNull();
  });

  it('loads the masked accepted baseline before save and previews exactly what save stores', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    const pending = deferred<{ data: unknown }>();
    apiMocks.employeeBaseline.mockReturnValue(pending.promise);
    apiMocks.upsertItem.mockResolvedValue({ data: detail(), meta: meta() });
    const dialog = await openEditor();

    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    const save = within(dialog).getByRole('button', { name: 'Save correction' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    expect(within(dialog).getByText(/Loading accepted W-2c history/)).toBeTruthy();

    pending.resolve({
      data: { employee_id: 9, baselines: { ssa: { ssn_masked: 'XXX-XX-6780', baseline_fingerprint: 'a'.repeat(64), values: values({ social_security_wages: '50500.00' }), source_batch_ids: [3], adjustment_count: 0 }, drt: null } },
    });
    await waitFor(() => expect(save.disabled).toBe(false));
    expect((within(dialog).getByLabelText('Box 3 Social security wages previously reported') as HTMLInputElement).value).toBe('50500.00');
    expect(within(dialog).getByTestId('w2c-baseline-source').textContent).toContain('XXX-XX-6780');
    expect((within(dialog).getByLabelText(/Use accepted Guam DRT W-2c history/) as HTMLInputElement).disabled).toBe(true);

    fireEvent.change(within(dialog).getByLabelText('Box 3 Social security wages correct information'), { target: { value: '51000.00' } });
    expect(within(dialog).getByTestId('difference-social_security_wages').textContent).toBe('+$500.00');
    fireEvent.click(save);
    await waitFor(() => expect(apiMocks.upsertItem).toHaveBeenCalled());
    const [, , input] = apiMocks.upsertItem.mock.calls[0];
    expect(input).toMatchObject({ use_cumulative_baseline: 'ssa', employee_id: 9, expected_baseline_fingerprint: 'a'.repeat(64) });
    expect(input.before_values).toBeUndefined();
    expect(input.after_values.social_security_wages).toBe('51000.00');
  });

  it('sends the previewed baseline fingerprint and keeps the editor open with reload guidance on a 409', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    apiMocks.employeeBaseline.mockResolvedValue({
      data: { employee_id: 9, baselines: { ssa: { ssn_masked: 'XXX-XX-6780', baseline_fingerprint: 'f'.repeat(64), values: values({ social_security_wages: '52000.00' }), source_batch_ids: [3], adjustment_count: 0 }, drt: null } },
    });
    apiMocks.upsertItem.mockRejectedValue(new Error(
      'Accepted Social Security Administration history for this employee changed after this correction was opened. Reload it to see the updated Previously Reported values, check Correct Information, and save again.',
    ));
    const dialog = await openEditor();
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    await waitFor(() => expect((within(dialog).getByLabelText('Box 3 Social security wages previously reported') as HTMLInputElement).value).toBe('52000.00'));

    fireEvent.change(within(dialog).getByLabelText('First name correct information'), { target: { value: 'Anna' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save correction' }));

    await waitFor(() => expect(within(dialog).getByText(/history for this employee changed after this correction was opened/)).toBeTruthy());
    const [, , input] = apiMocks.upsertItem.mock.calls[0];
    expect(input).toMatchObject({ use_cumulative_baseline: 'ssa', expected_baseline_fingerprint: 'f'.repeat(64) });
    expect(input.after_values.first_name).toBe('Anna');
    expect(screen.getByRole('dialog')).toBeTruthy();
  });

  it('keeps an accepted-baseline Box 12 code on the Before side and previews clearing it as Correct $0.00', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    apiMocks.employeeBaseline.mockResolvedValue({
      data: { employee_id: 9, baselines: { ssa: { ssn_masked: 'XXX-XX-6780', baseline_fingerprint: 'c'.repeat(64), values: values({ box12: { D: '500.00' } }), source_batch_ids: [3], adjustment_count: 0 }, drt: null } },
    });
    apiMocks.upsertItem.mockResolvedValue({ data: detail(), meta: meta() });
    const dialog = await openEditor();
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    await waitFor(() => expect(within(dialog).getAllByLabelText('Box 12 code')).toHaveLength(1));

    const code = within(dialog).getByLabelText('Box 12 code') as HTMLInputElement;
    expect(code.readOnly).toBe(true);
    fireEvent.change(code, { target: { value: 'E' } });
    expect((within(dialog).getByLabelText('Box 12 code') as HTMLInputElement).value).toBe('D');
    expect(within(dialog).queryByRole('button', { name: 'Remove Box 12 code D' })).toBeNull();
    expect((within(dialog).getByLabelText('Box 12 D previously reported') as HTMLInputElement).disabled).toBe(true);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Set Correct to $0.00' }));
    expect((within(dialog).getByLabelText('Box 12 D previously reported') as HTMLInputElement).value).toBe('500.00');
    expect((within(dialog).getByLabelText('Box 12 D correct information') as HTMLInputElement).value).toBe('0.00');
    expect(within(dialog).getByTestId('difference-box12-D').textContent).toBe('-$500.00');

    // A code added here is not on the agency's baseline, so it can still be removed.
    fireEvent.click(within(dialog).getByRole('button', { name: /Add Box 12 code/ }));
    const codes = within(dialog).getAllByLabelText('Box 12 code') as HTMLInputElement[];
    expect(codes[1].readOnly).toBe(false);
    fireEvent.change(codes[1], { target: { value: 'w' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Remove Box 12 code W' }));
    expect(within(dialog).getAllByLabelText('Box 12 code')).toHaveLength(1);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Save correction' }));
    await waitFor(() => expect(apiMocks.upsertItem).toHaveBeenCalled());
    const [, , input] = apiMocks.upsertItem.mock.calls[0];
    expect(input.before_values).toBeUndefined();
    expect(input.after_values.box12).toEqual({ D: '0.00' });
  });

  it('keeps an accepted-baseline Box 12 code locked after suggesting Correct values from payroll', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    apiMocks.employeeBaseline.mockResolvedValue({
      data: { employee_id: 9, baselines: { ssa: { ssn_masked: 'XXX-XX-6780', baseline_fingerprint: 'c'.repeat(64), values: values({ box12: { D: '100.00' } }), source_batch_ids: [3], adjustment_count: 0 }, drt: null } },
    });
    apiMocks.suggestions.mockResolvedValue({
      data: { after_values: values({ box12: { W: '300.00' } }), employee_ssn_on_file: true, employee_ssn_masked: 'XXX-XX-3456', note: '' },
    });
    const dialog = await openEditor();
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    await waitFor(() => expect(within(dialog).getAllByLabelText('Box 12 code')).toHaveLength(1));

    fireEvent.click(within(dialog).getByRole('button', { name: /Suggest Correct values from payroll/ }));
    await waitFor(() => expect(within(dialog).getAllByLabelText('Box 12 code')).toHaveLength(2));

    const [code, suggested] = within(dialog).getAllByLabelText('Box 12 code') as HTMLInputElement[];
    expect(code.value).toBe('D');
    expect(code.readOnly).toBe(true);
    expect(within(dialog).queryByRole('button', { name: 'Remove Box 12 code D' })).toBeNull();
    expect((within(dialog).getByLabelText('Box 12 D previously reported') as HTMLInputElement).value).toBe('100.00');
    expect((within(dialog).getByLabelText('Box 12 D previously reported') as HTMLInputElement).disabled).toBe(true);
    expect((within(dialog).getByLabelText('Box 12 D correct information') as HTMLInputElement).value).toBe('0.00');
    expect(within(dialog).getByRole('button', { name: 'Set Correct to $0.00' })).toBeTruthy();
    // A code only payroll suggested is not on the agency's baseline.
    expect(suggested.value).toBe('W');
    expect(suggested.readOnly).toBe(false);
    expect(within(dialog).getByRole('button', { name: 'Remove Box 12 code W' })).toBeTruthy();
  });

  it('blocks save when a Box 12 code is listed twice, even with a zero row', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    const dialog = await openEditor();
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Save correction' }) as HTMLButtonElement).disabled).toBe(false));

    fireEvent.click(within(dialog).getByRole('button', { name: /Add Box 12 code/ }));
    fireEvent.click(within(dialog).getByRole('button', { name: /Add Box 12 code/ }));
    const codes = within(dialog).getAllByLabelText('Box 12 code');
    fireEvent.change(codes[0], { target: { value: 'd' } });
    fireEvent.change(codes[1], { target: { value: 'D ' } });

    expect(within(dialog).getByTestId('w2c-box12-duplicates').textContent).toContain('Box 12 code D is listed more than once');
    expect((within(dialog).getByRole('button', { name: 'Save correction' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.submit(within(dialog).getByRole('button', { name: 'Save correction' }).closest('form')!);
    expect(apiMocks.upsertItem).not.toHaveBeenCalled();
  });

  it('resets the form on employee change and ignores a late suggestion for the previous employee', async () => {
    apiMocks.show.mockResolvedValue({ data: detail({ items: [] }), meta: meta() });
    apiMocks.employeeOptions.mockResolvedValue({
      data: [{ id: 9, name: 'Ana Reyes', ssn_masked: 'XXX-XX-3456', active: true }, { id: 10, name: 'Ben Cruz', ssn_masked: 'XXX-XX-1111', active: true }],
    });
    const late = deferred<{ data: unknown }>();
    apiMocks.suggestions.mockReturnValue(late.promise);
    const dialog = await openEditor();

    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '9' } });
    fireEvent.change(within(dialog).getByLabelText('First name previously reported'), { target: { value: 'Ana' } });
    fireEvent.click(within(dialog).getByRole('button', { name: /Suggest Correct values from payroll/ }));
    fireEvent.change(within(dialog).getByLabelText('Employee'), { target: { value: '10' } });

    expect((within(dialog).getByLabelText('First name previously reported') as HTMLInputElement).value).toBe('');
    late.resolve({ data: { after_values: values({ social_security_wages: '99999.00' }), employee_ssn_on_file: true, employee_ssn_masked: 'XXX-XX-3456', note: '' } });
    await waitFor(() => expect(within(dialog).getByRole('button', { name: /Suggest Correct values/ })).toBeTruthy());
    await new Promise((done) => setTimeout(done, 0));
    expect((within(dialog).getByLabelText('Box 3 Social security wages correct information') as HTMLInputElement).value).toBe('0.00');
    expect(within(dialog).queryByText(/Previously Reported was not changed/)).toBeNull();
  });

  it('pairs the Guam DRT W-2cGU draft with its lock_version and reloads it when the status changes elsewhere', async () => {
    const tracking = (status: 'prepared' | 'accepted', updatedAt: string) => ({
      channel: 'guamtax_upload' as const, status, reference: null, submitted_on: status === 'accepted' ? '2026-12-01' : null, notes: null, updated_at: updatedAt, updated_by_name: 'Admin Operator',
    });
    apiMocks.show.mockResolvedValue({ data: detail({ drt_sibling_tracking: tracking('prepared', '2026-12-09T00:00:00Z') }), meta: meta() });
    apiMocks.updateFurnishing.mockResolvedValue({ data: detail({ lock_version: 5, drt_sibling_tracking: tracking('accepted', '2026-12-10T00:00:00Z') }), meta: meta() });
    apiMocks.updateDrtSibling.mockResolvedValue({ data: detail({ lock_version: 6, drt_sibling_tracking: tracking('accepted', '2026-12-10T00:00:00Z') }), meta: meta() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    fireEvent.change(await screen.findByLabelText('Status'), { target: { value: 'submitted' } });
    fireEvent.change(screen.getByLabelText('Employee copy'), { target: { value: 'portal' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save copy status' }));

    expect(await screen.findByTestId('drt-sibling-reloaded')).toBeTruthy();
    expect((screen.getByLabelText('Status') as HTMLSelectElement).value).toBe('accepted');
    fireEvent.click(screen.getByRole('button', { name: 'Save W-2cGU status' }));
    await waitFor(() => expect(apiMocks.updateDrtSibling).toHaveBeenCalled());
    expect(apiMocks.updateDrtSibling.mock.calls[0][2]).toMatchObject({ lock_version: 5, status: 'accepted' });
  });

  it('keeps earlier proof listed and downloadable after switching to the in-app original', async () => {
    // 20:30 UTC on Dec 7 is 6:30 a.m. on Dec 8 in Guam.
    const entry = { agency: 'ssa' as const, document_id: 77, title: 'Proof', file_name: 'proof.pdf', previous_document_id: null, linked_at: '2026-12-07T20:30:00Z', linked_by_name: 'Admin Operator', source: 'upload' as const, active: false };
    apiMocks.show.mockResolvedValue({
      data: detail({
        originals: {
          ssa: {
            source: 'in_app', external_reference: null, external_document: null, evidence_history: [entry],
            filing_record: { id: 3, filing_type: 'w2_gu_w3_ss', tax_year: 2025, agency: 'ssa', status: 'accepted', confirmation_number: 'ORIG-1', submitted_at: null, sequence_number: 1 },
          },
          drt: { source: null, filing_record: null, external_reference: null, external_document: null, evidence_history: [] },
        },
      }),
      meta: meta(),
    });
    apiMocks.downloadEvidence.mockResolvedValue({ blob: new Blob(['x']), filename: 'proof.pdf' });
    Object.assign(URL, { createObjectURL: vi.fn(() => 'blob:proof'), revokeObjectURL: vi.fn() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    const history = await screen.findByRole('list', { name: 'SSA proof history' });
    expect(within(history).getByText(/proof.pdf · replaced/)).toBeTruthy();
    expect(within(history).getByText(/linked Dec 8, 2026 by Admin Operator/)).toBeTruthy();
    fireEvent.click(within(history).getByRole('button', { name: /Download/ }));
    await waitFor(() => expect(apiMocks.downloadEvidence).toHaveBeenCalledWith(7, 41, 77));
  });

  it('never shows SSN-shaped digits from a proof file name or in-app confirmation number', async () => {
    const entry = { agency: 'ssa' as const, document_id: 78, title: 'Proof', file_name: '123-45-6789.pdf', previous_document_id: null, linked_at: '2026-12-08T00:00:00Z', linked_by_name: 'Admin Operator', source: 'linked' as const, active: false };
    apiMocks.show.mockResolvedValue({
      data: detail({
        originals: {
          ssa: {
            source: 'in_app', external_reference: null, external_document: null, evidence_history: [entry],
            filing_record: { id: 3, filing_type: 'w2_gu_w3_ss', tax_year: 2025, agency: 'ssa', status: 'accepted', confirmation_number: '123 45 6789', submitted_at: null, sequence_number: 1 },
          },
          drt: { source: null, filing_record: null, external_reference: null, external_document: null, evidence_history: [] },
        },
      }),
      meta: meta(),
    });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    const history = await screen.findByRole('list', { name: 'SSA proof history' });
    expect(within(history).getByText(/\[REDACTED\]\.pdf · replaced/)).toBeTruthy();
    expect(screen.getByText(/In-app filing · confirmation \[REDACTED\]/)).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/45.6789/);
  });

  it('asks staff to confirm both originals on a first combined correction', async () => {
    apiMocks.show.mockResolvedValue({
      data: detail({ shared_baseline: { required: true, attested: false, verified_on: null, reference_or_note: null, verified_by_name: null } }),
      meta: meta(),
    });
    apiMocks.attestSharedBaseline.mockResolvedValue({
      data: detail({ shared_baseline: { required: true, attested: true, verified_on: '2026-12-09', reference_or_note: 'Checked both', verified_by_name: 'Admin Operator' } }),
      meta: meta(),
    });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    const confirm = await screen.findByRole('button', { name: 'Confirm both originals' }) as HTMLButtonElement;
    fireEvent.click(screen.getByLabelText(/checked the SSA original/));
    fireEvent.change(screen.getByLabelText('Checked on'), { target: { value: '2026-12-09' } });
    fireEvent.change(screen.getByLabelText('How each original was checked'), { target: { value: 'Checked both' } });
    expect(confirm.disabled).toBe(true);
    fireEvent.click(screen.getByLabelText(/checked the Guam DRT original/));
    fireEvent.click(confirm);
    await waitFor(() => expect(apiMocks.attestSharedBaseline).toHaveBeenCalledWith(7, 41, {
      lock_version: 3, ssa_baseline_verified: true, drt_baseline_verified: true, verified_on: '2026-12-09', reference_or_note: 'Checked both',
    }));
    expect(await screen.findByText(/Both originals confirmed/)).toBeTruthy();
  });

  it('auto-selects a batch from ?batch_id, switches company when ?company_id differs, and renders clickable linked agency notices even when switch is off', async () => {
    apiMocks.list.mockResolvedValue({ data: [summary], meta: meta({ switch_on: false, writable: false }) });
    apiMocks.show.mockResolvedValue({
      data: detail({
        permissions: { writable: false, switch_on: false, editable: false, can_mark_ready: false },
        linked_agency_notices: [
          { id: 105, agency: 'ssa', agency_label: 'SSA', notice_code: 'CAWR-2025', title: 'W-2 wage mismatch', status: 'open', response_due_on: '2026-12-20' },
        ],
      }),
      meta: meta({ switch_on: false, writable: false }),
    });

    renderPage(['/app/w2c-corrections?batch_id=41&company_id=7']);

    expect(await screen.findByTestId('w2c-read-only-banner')).toBeTruthy();
    const linksBox = await screen.findByTestId('w2c-linked-agency-notices');
    const noticeLink = within(linksBox).getByRole('link', { name: /SSA CAWR-2025 — W-2 wage mismatch/ }) as HTMLAnchorElement;
    expect(noticeLink.getAttribute('href')).toBe('/app/agency-notices?notice_id=105');

    cleanup();
    renderPage(['/app/w2c-corrections?batch_id=41&company_id=20']);
    await waitFor(() => expect(companyMock.switchCompany).toHaveBeenCalledWith(20));
  });

  it('clears ?company_id and ?batch_id after applying deep link so switching to another company does not bounce back', async () => {
    const view = render(
      <MemoryRouter initialEntries={['/app/w2c-corrections?batch_id=41&company_id=20']}>
        <W2cCorrections />
      </MemoryRouter>,
    );

    await waitFor(() => expect(companyMock.switchCompany).toHaveBeenCalledTimes(1));
    expect(companyMock.switchCompany).toHaveBeenCalledWith(20);

    // Complete the switch to company 20 (the deep-linked company)
    companyMock.activeCompanyId = 20;
    companyMock.activeCompany = { id: 20, name: 'Pacific Crest Builders' };
    view.rerender(
      <MemoryRouter initialEntries={['/app/w2c-corrections?batch_id=41&company_id=20']}>
        <W2cCorrections />
      </MemoryRouter>,
    );

    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(20, 41, expect.anything()));
    expect(companyMock.switchCompany).toHaveBeenCalledTimes(1);

    // User manually switches to company 7 via the company switcher — must stay on 7 and not bounce back to 20
    companyMock.activeCompanyId = 7;
    companyMock.activeCompany = { id: 7, name: 'Harbor Supply Co' };
    view.rerender(
      <MemoryRouter initialEntries={['/app/w2c-corrections?batch_id=41&company_id=20']}>
        <W2cCorrections />
      </MemoryRouter>,
    );

    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(7, expect.anything()));
    expect(companyMock.switchCompany).toHaveBeenCalledTimes(1);
    expect(companyMock.activeCompanyId).toBe(7);
  });

  it('shows Confirm both originals immediately for dual-agency batches, excludes 1099 contractors, and renders plain receipt label + proof download', async () => {
    apiMocks.employeeOptions.mockResolvedValue({
      data: [
        { id: 9, name: 'Ana Reyes', ssn_masked: 'XXX-XX-6789', active: true, employment_type: 'hourly' },
        { id: 11, name: 'Casey Contractor', ssn_masked: 'XXX-XX-1111', active: true, employment_type: 'contractor' },
      ],
    });
    apiMocks.show.mockResolvedValue({
      data: detail({
        status: 'draft',
        target_agencies: ['ssa', 'drt'],
        items: [],
        shared_baseline: { required: false, attested: false, verified_on: null, reference_or_note: null, verified_by_name: null },
      }),
      meta: meta(),
    });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    // Preparatory SSA and Guam DRT originals notice is visible on empty editable dual-agency drafts,
    // without letting staff prematurely confirm before adding an employee (which clears baseline checks)
    expect(await screen.findByText('SSA and Guam DRT originals')).toBeTruthy();
    expect(screen.getByText(/Add at least one employee correction below first/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Confirm both originals' })).toBeNull();

    // Opening Add employee excludes contractor options
    fireEvent.click(screen.getByRole('button', { name: 'Add employee' }));
    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(within(dialog).getByRole('option', { name: /Ana Reyes/ })).toBeTruthy());
    expect(within(dialog).queryByRole('option', { name: /Casey Contractor/ })).toBeNull();
    cleanup();

    // Editing an existing correction whose employee is excluded from employee_options (e.g. reclassified contractor) still saves cleanly
    const contractorBatch = detail({
      status: 'draft',
      target_agencies: ['ssa', 'drt'],
      items: [{
        ...detail().items[0],
        id: 88,
        employee_id: 11,
        employee_name: 'Casey Contractor',
      }],
    });
    apiMocks.show.mockResolvedValueOnce({ data: contractorBatch, meta: meta() });
    apiMocks.employeeOptions.mockResolvedValueOnce({
      data: [{ id: 9, name: 'Ana Reyes', ssn_masked: 'XXX-XX-6789', active: true, employment_type: 'hourly' }],
    });
    apiMocks.employeeBaseline.mockResolvedValueOnce({ data: { employee_id: 11, tax_year: 2025, baselines: {} } });
    apiMocks.upsertItem.mockResolvedValueOnce({ data: contractorBatch, meta: meta() });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Edit' }));
    const editDialog = await screen.findByRole('dialog');
    await waitFor(() => expect(apiMocks.employeeBaseline).toHaveBeenCalledWith(7, 41, 11));
    expect((within(editDialog).getByRole('option', { name: 'Use SSN on file' }) as HTMLOptionElement).disabled).toBe(true);
    fireEvent.click(within(editDialog).getByRole('button', { name: 'Save correction' }));
    await waitFor(() => expect(apiMocks.upsertItem).toHaveBeenCalledWith(7, 41, expect.objectContaining({ employee_id: 11 })));
    expect(within(editDialog).queryByText('Choose the employee this correction is for.')).toBeNull();
    cleanup();

    // When a dual-agency batch already has items and accepted W-2c history satisfies shared_baseline (required=false, attested=false), the panel is hidden
    apiMocks.show.mockResolvedValueOnce({
      data: detail({
        status: 'draft',
        target_agencies: ['ssa', 'drt'],
        shared_baseline: { required: false, attested: false, verified_on: null, reference_or_note: null, verified_by_name: null },
      }),
      meta: meta(),
    });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));
    await screen.findByText('W-2c batch 2025-1', { selector: 'h2' });
    expect(screen.queryByText('SSA and Guam DRT originals')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm both originals' })).toBeNull();
    cleanup();

    // Filed batch shows plain English receipt label (not "Record #") and Download proof button
    const filedBatch = detail({
      status: 'filed',
      target_agencies: ['ssa', 'drt'],
      drt_sibling_tracking: { channel: 'guamtax_upload', status: 'not_started', reference: null, submitted_on: null, notes: null, updated_at: null, updated_by_name: null },
      filing_records: {
        ssa: {
          id: 501,
          filing_type: 'w2_gu_w3_ss',
          tax_year: 2025,
          agency: 'ssa',
          status: 'submitted',
          confirmation_number: 'BSO-2025-1',
          submitted_at: '2026-12-07T00:05:00+10:00',
          sequence_number: 1,
          proof_document_id: 808,
          proof_filename: 'ssa-w2c-receipt.pdf',
        },
        drt: null,
      },
    });
    apiMocks.show.mockResolvedValueOnce({ data: filedBatch, meta: meta() });
    apiMocks.updateFurnishing.mockResolvedValueOnce({
      data: {
        ...filedBatch,
        lock_version: 5,
        drt_sibling_tracking: { channel: 'guamtax_upload', status: 'submitted', reference: 'DRT-1', submitted_on: '2026-12-07', notes: null, updated_at: '2026-12-07T00:10:00+10:00', updated_by_name: 'Admin Operator' },
      },
      meta: meta(),
    });
    apiMocks.downloadEvidence.mockResolvedValue({ blob: new Blob(['pdf']), filename: 'ssa-w2c-receipt.pdf' });

    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    const ssaCard = await screen.findByTestId('w2c-filing-ssa');
    expect(ssaCard.textContent).toContain('SSA receipt');
    expect(ssaCard.textContent).not.toContain('Record #501');

    const proofBtn = within(ssaCard).getByRole('button', { name: /Download proof/i });
    expect(proofBtn.className).toContain('min-h-11');
    fireEvent.click(proofBtn);
    await waitFor(() => expect(apiMocks.downloadEvidence).toHaveBeenCalledWith(7, 41, 808));

    // Refreshing drt_sibling_tracking while untouched does NOT trigger false conflict alert
    fireEvent.change(screen.getByLabelText('Employee copy'), { target: { value: 'portal' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save copy status' }));
    await waitFor(() => expect((screen.getByLabelText('Status') as HTMLSelectElement).value).toBe('submitted'));
    expect(screen.queryByTestId('drt-sibling-reloaded')).toBeNull();

    // Saving own W-2cGU status edit does NOT trigger false conflict alert
    apiMocks.updateDrtSibling.mockResolvedValueOnce({
      data: {
        ...filedBatch,
        lock_version: 6,
        drt_sibling_tracking: { channel: 'guamtax_upload', status: 'accepted', reference: 'DRT-1', submitted_on: '2026-12-07', notes: null, updated_at: '2026-12-07T00:15:00+10:00', updated_by_name: 'Admin Operator' },
      },
      meta: meta(),
    });
    fireEvent.change(screen.getByLabelText('Status'), { target: { value: 'accepted' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save W-2cGU status' }));
    await waitFor(() => expect(apiMocks.updateDrtSibling).toHaveBeenCalled());
    await waitFor(() => expect((screen.getByLabelText('Status') as HTMLSelectElement).value).toBe('accepted'));
    expect(screen.queryByTestId('drt-sibling-reloaded')).toBeNull();
  });

  it('uses singular and plural copy wording for furnished counts and keeps mobile touch targets >= 44px', async () => {
    apiMocks.list.mockResolvedValue({
      data: [
        { ...summary, id: 41, display_name: 'W-2c batch 2025-1', item_count: 1, furnished_count: 1 },
        { ...summary, id: 42, display_name: 'W-2c batch 2025-2', item_count: 2, furnished_count: 2 },
        { ...summary, id: 43, display_name: 'W-2c batch 2025-3', item_count: 2, furnished_count: 0 },
      ],
      meta: meta(),
    });

    renderPage();

    const batchOne = await screen.findByRole('button', { name: /W-2c batch 2025-1/ });
    expect(batchOne.textContent).toContain('1 copy furnished');
    expect(batchOne.textContent).not.toContain('1 copies furnished');

    const batchTwo = screen.getByRole('button', { name: /W-2c batch 2025-2/ });
    expect(batchTwo.textContent).toContain('2 copies furnished');

    const batchThree = screen.getByRole('button', { name: /W-2c batch 2025-3/ });
    expect(batchThree.textContent).toContain('0 copies furnished');

    const refreshBtn = screen.getByRole('button', { name: /Refresh/i });
    expect(refreshBtn.className).toContain('min-h-11');
  });

  it('prefills employee first and last name in W2cItemEditor, surfaces efw2c_problems inline, and displays saved external original medium/e-file metadata', async () => {
    apiMocks.list.mockResolvedValue({ data: [summary], meta: meta() });
    apiMocks.employeeOptions.mockResolvedValue({
      data: [
        { id: 11, name: 'Ana Reyes', first_name: 'Ana', middle_name: 'M', last_name: 'Reyes', ssn_masked: 'XXX-XX-1234', active: true, employment_type: 'hourly' },
      ],
    });
    apiMocks.employeeBaseline.mockResolvedValue({ data: { employee_id: 11, baselines: { ssa: null, drt: null } } });
    apiMocks.show.mockResolvedValue({
      data: detail({
        originals: {
          ssa: {
            source: 'external',
            filing_record: null,
            external_reference: {
              provider_label: 'Prior Payroll',
              confirmation_number: 'SSA-EXT-9',
              original_filed_on: '2026-01-25',
              original_medium: 'electronic',
              efile_required_for_original: true,
            },
            external_document: null,
            evidence_history: [],
          },
          drt: { source: null, filing_record: null, external_reference: null, external_document: null, evidence_history: [] },
        },
        channel_eligibility: {
          targets_ssa: true,
          required_filing_year: 2026,
          threshold_applied: 10,
          threshold_rule: '2024_plus_10_aggregate',
          original_medium: 'electronic',
          efile_required_for_original: true,
          original_return_count: null,
          ssa_reportable_count: 1,
          guam_only_excluded_count: 0,
          recommended_channel: 'efw2c_upload',
          selected_channel: 'efw2c_upload',
          effective_channel: 'efw2c_upload',
          allowed_channels: ['efw2c_upload', 'bso_direct_entry'],
          blocked_channels: {},
          form_8508_waiver_documented: false,
          form_8508_waiver: null,
          wage_reduction_cutoff_date: '2029-04-15',
          wage_reduction_item_ids: [],
          wage_reduction_outside_window: false,
          manual_ssa_review_required: false,
          manual_ssa_review_reasons: [],
          manual_ssa_review_attested: false,
          manual_ssa_review: null,
          eligible: true,
          blockers: [],
        },
        readiness: {
          review_blockers: [],
          ready_blockers: [],
          efw2c_problems: ['Add the practice submitter profile before exporting an SSA EFW2C file'],
        },
        permissions: {
          writable: true,
          switch_on: true,
          editable: true,
          can_mark_ready: true,
          can_download_efw2c: true,
          demo_efw2c_blocked: false,
        },
      }),
      meta: meta(),
    });

    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /W-2c batch 2025-1/ }));

    expect(await screen.findByText(/Prior Payroll.*Electronic.*e-filing required/)).toBeTruthy();
    expect(screen.getByTestId('efw2c-preflight-problems').textContent).toContain('Add the practice submitter profile');
    const efw2cBtn = screen.getByRole('button', { name: /Download SSA EFW2C/i });
    expect((efw2cBtn as HTMLButtonElement).disabled).toBe(true);
    expect(efw2cBtn.className).toContain('min-h-11');

    fireEvent.click(screen.getByRole('button', { name: /Add employee/i }));
    const employeeSelect = await screen.findByLabelText('Employee');
    fireEvent.change(employeeSelect, { target: { value: '11' } });
    expect((screen.getByLabelText('First name previously reported') as HTMLInputElement).value).toBe('Ana');
    expect((screen.getByLabelText('Last name previously reported') as HTMLInputElement).value).toBe('Reyes');
    expect((screen.getByLabelText('First name correct information') as HTMLInputElement).value).toBe('Ana');
    expect((screen.getByLabelText('Last name correct information') as HTMLInputElement).value).toBe('Reyes');
  });
});

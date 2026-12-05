// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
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
  upsertItem: vi.fn(),
  removeItem: vi.fn(),
  updateFurnishing: vi.fn(),
  step: vi.fn(),
  void: vi.fn(),
  confirmSsaComplete: vi.fn(),
  updateDrtSibling: vi.fn(),
  uploadEvidence: vi.fn(),
  linkEvidence: vi.fn(),
  downloadEvidence: vi.fn(),
  summaryPdf: vi.fn(),
}));

vi.mock('@/services/w2c-corrections', () => ({ w2cCorrectionsApi: apiMocks }));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeCompany: { id: 7, name: 'Harbor Supply Co' } }),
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
  permissions: { writable: true, switch_on: true, editable: true },
  ...overrides,
});

function renderPage() {
  return render(
    <MemoryRouter>
      <W2cCorrections />
    </MemoryRouter>,
  );
}

beforeEach(() => {
  Object.values(apiMocks).forEach((mock) => mock.mockReset());
  apiMocks.list.mockResolvedValue({ data: [summary], meta: meta() });
  apiMocks.show.mockResolvedValue({ data: detail(), meta: meta() });
  apiMocks.employeeOptions.mockResolvedValue({ data: [{ id: 9, name: 'Ana Reyes', ssn_masked: 'XXX-XX-3456', active: true }] });
  apiMocks.originalFilingRecords.mockResolvedValue({ data: [] });
  apiMocks.linkableDocuments.mockResolvedValue({ data: [] });
});

afterEach(() => cleanup());

describe('W2cCorrections', () => {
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
    apiMocks.show.mockResolvedValue({ data: detail({ permissions: { writable: false, switch_on: false, editable: false } }), meta: meta({ switch_on: false, writable: false }) });
    renderPage();

    expect(await screen.findByTestId('w2c-read-only-banner')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /New W-2c batch/ })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /W-2c batch 2025-1/ }));
    expect(((await screen.findByRole('button', { name: /Summary PDF/ })) as HTMLButtonElement).disabled).toBe(false);
    expect(screen.queryByRole('button', { name: /Add employee/ })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Verify Previously Reported' })).toBeNull();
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
});

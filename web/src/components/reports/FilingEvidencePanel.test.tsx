// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import type { PayrollFilingRecord } from '@/services/api';
import { FilingEvidencePanel } from './FilingEvidencePanel';

const apiMocks = vi.hoisted(() => ({
  payrollFilingRecord: vi.fn(),
  recordPayrollFilingEvent: vi.fn(),
  download: vi.fn(),
  w2cList: vi.fn(),
  auth: null as null | { isClient: boolean; hasCapability: (capability: string) => boolean },
}));

vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => apiMocks.auth }));
vi.mock('@/services/w2c-corrections', () => ({ w2cCorrectionsApi: { list: apiMocks.w2cList } }));

vi.mock('@/services/api', () => ({
  reportsApi: {
    payrollFilingRecord: apiMocks.payrollFilingRecord,
    recordPayrollFilingEvent: apiMocks.recordPayrollFilingEvent,
  },
  adminClientDocumentsApi: { download: apiMocks.download },
}));

const submitted: PayrollFilingRecord = {
  id: 14,
  filing_type: 'w1',
  display_name: 'Guam W-1',
  tax_year: 2026,
  quarter: 2,
  status: 'submitted',
  submitted_at: '2026-07-20T02:00:00Z',
  resolved_at: null,
  confirmation_number: 'W1-SUBMIT-1',
  source_fingerprint: 'a'.repeat(64),
  current_source_fingerprint: 'a'.repeat(64),
  source_changed: false,
  events: [{
    id: 21,
    event_type: 'submitted',
    from_status: null,
    to_status: 'submitted',
    occurred_at: '2026-07-20T02:00:00Z',
    reference_number: 'W1-SUBMIT-1',
    preparer_name: 'Dana Accountant',
    signer_name: 'Client Owner',
    signer_title: 'President',
    notes: null,
    source_fingerprint: 'a'.repeat(64),
    recorded_by: 'Dana Accountant',
    evidence_document: {
      id: 31,
      file_name: 'w1-receipt.pdf',
      content_type: 'application/pdf',
      preview_available: true,
    },
  }],
};

describe('FilingEvidencePanel', () => {
  afterEach(() => {
    cleanup();
    vi.unstubAllGlobals();
  });

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.auth = null;
    apiMocks.w2cList.mockResolvedValue({ meta: { switch_on: true, batch_count: 0 } });
    vi.stubGlobal('crypto', { randomUUID: () => 'filing-event-key-1' });
  });

  it('links a wage correction to the exact client, year, agency and filing when the workspace is available', async () => {
    apiMocks.auth = { isClient: false, hasCapability: (capability) => capability === 'payroll_operations' };
    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: { ...submitted, filing_type: 'w2_gu_w3_ss', agency: 'drt', quarter: null, status: 'needs_correction' },
    });
    render(<MemoryRouter><FilingEvidencePanel filingType="w2_gu_w3_ss" companyId={7} taxYear={2026} agency="drt" preparationReady readinessMessage="Ready" /></MemoryRouter>);
    expect((await screen.findByRole('link', { name: 'Open W-2c corrections' })).getAttribute('href'))
      .toBe('/app/w2c-corrections?company_id=7&tax_year=2026&filing_id=14&agency=drt');
    expect(apiMocks.w2cList).toHaveBeenCalledWith(7, expect.any(AbortSignal));
  });

  it.each([
    { filingType: 'form_1099_nec', isClient: false, payroll: true, available: true },
    { filingType: 'w2_gu_w3_ss', isClient: true, payroll: true, available: true },
    { filingType: 'w2_gu_w3_ss', isClient: false, payroll: false, available: true },
    { filingType: 'w2_gu_w3_ss', isClient: false, payroll: true, available: false },
  ] as const)('hides links when filing type or access prevents W-2c ($filingType, $isClient, $payroll, $available)', async ({ filingType, isClient, payroll, available }) => {
    apiMocks.auth = { isClient, hasCapability: () => payroll };
    apiMocks.w2cList.mockResolvedValue({ meta: { switch_on: available, batch_count: 0 } });
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: { ...submitted, filing_type: filingType, quarter: null, status: 'needs_correction' } });
    render(<MemoryRouter><FilingEvidencePanel filingType={filingType} companyId={7} taxYear={2026} agency="drt" preparationReady readinessMessage="Ready" /></MemoryRouter>);
    await screen.findByRole('button', { name: 'Record resubmission' });
    expect(screen.queryByRole('link', { name: 'Open W-2c corrections' })).toBeNull();
  });

  it('uses the accepted resubmission receipt and still requires a reference and notes', async () => {
    const resubmission = { ...submitted.events[0], id: 22, event_type: 'resubmitted', reference_number: 'RESUBMISSION-RECEIPT' };
    const acceptance = { ...submitted.events[0], id: 23, event_type: 'accepted', reference_number: 'AGENCY-ACCEPTANCE' };
    const filing = {
      ...submitted, filing_type: 'w2_gu_w3_ss', quarter: null, status: 'accepted',
      confirmation_number: acceptance.reference_number, events: [...submitted.events, resubmission, acceptance],
    };
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing });
    apiMocks.recordPayrollFilingEvent.mockResolvedValue({ filing: { ...filing, status: 'needs_correction' } });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record correction needed' }));
    const reference = screen.getByLabelText('Agency reference or accepted filing receipt number') as HTMLInputElement;
    expect(reference.required).toBe(true);
    expect(reference.value).toBe('');
    fireEvent.click(screen.getByRole('button', { name: 'Use the accepted filing’s receipt number' }));
    expect(reference.value).toBe(resubmission.reference_number);
    expect(document.activeElement).toBe(reference);
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Demo reviewer' } });
    fireEvent.change(screen.getByLabelText('Notes (required)'), { target: { value: 'Client called about a mistake.' } });
    fireEvent.submit(reference.form!);
    const data = apiMocks.recordPayrollFilingEvent.mock.calls[0][0] as FormData;
    expect(data.get('event_type')).toBe('correction_needed');
    expect(data.get('reference_number')).toBe(resubmission.reference_number);
    expect(data.get('notes')).toBe('Client called about a mistake.');
    await screen.findByText(/A correction is required/);
  });

  it('carries the upload receipt into the annual result form and saves only the result entry', async () => {
    const filing = { ...submitted, filing_type: 'w2_gu_w3_ss', quarter: null };
    const acceptance = { ...filing.events[0], id: 22, event_type: 'accepted', reference_number: 'AGENCY-RESULT' };
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing });
    apiMocks.recordPayrollFilingEvent.mockResolvedValue({ filing: { ...filing, status: 'accepted', events: [...filing.events, acceptance] } });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record acceptance' }));
    const reference = screen.getByLabelText('Agency reference number') as HTMLInputElement;
    expect(reference.value).toBe(submitted.confirmation_number);
    expect((screen.getByLabelText('Event date and time (Guam)') as HTMLInputElement).max).toBe('9999-12-31T23:59:59.999');
    fireEvent.change(reference, { target: { value: 'AGENCY-RESULT' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Demo reviewer' } });
    fireEvent.submit(reference.form!);
    expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(1);
    const data = apiMocks.recordPayrollFilingEvent.mock.calls[0][0] as FormData;
    expect(data.get('event_type')).toBe('accepted');
    expect(data.get('filing_record_id')).toBe('14');
    expect(data.get('reference_number')).toBe('AGENCY-RESULT');
    expect(await screen.findByText('Accepted · AGENCY-RESULT')).toBeTruthy();
    expect(screen.getByText(`Submitted · ${submitted.confirmation_number}`)).toBeTruthy();
  });

  it('uses the receipt path for prior years without an agency selector or final file', async () => {
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: null });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2025} preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    expect(screen.queryByLabelText('Agency')).toBeNull();
    expect(screen.queryByLabelText('Final file uploaded')).toBeNull();
    expect((screen.getByLabelText('Receipt or agency response') as HTMLInputElement).required).toBe(true);
  });

  it('reloads the final files when one was just downloaded on the same page', async () => {
    const file = { id: 92, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'c'.repeat(64), current: true };
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({ filing: null, downloads: [] }).mockResolvedValueOnce({ filing: null, downloads: [file] });
    const panel = (key: number) => <FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" companyId={7} preparationReady readinessMessage="Ready" filesRefreshKey={key} />;
    const { rerender } = render(panel(0));
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    expect(screen.getByText('Download the final W-2 e-file in Print and file first.')).toBeTruthy();
    rerender(panel(1));
    await waitFor(() => expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(2));
    const select = await screen.findByLabelText('Final file uploaded') as HTMLSelectElement;
    await waitFor(() => expect(select.value).toBe('92'));
    expect(screen.queryByText('Download the final W-2 e-file in Print and file first.')).toBeNull();
  });

  it('keeps the file someone picked when another final file is downloaded', async () => {
    const file = (id: number, current: boolean) => ({ id, created_at: `2026-11-${id}T01:00:00Z`, actor_name: 'Dana', file_digest: String(id).repeat(32), current });
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({ filing: null, downloads: [file(12, true), file(11, false)] })
      .mockResolvedValueOnce({ filing: null, downloads: [file(13, true), file(12, false), file(11, false)] });
    const panel = (key: number) => <FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" companyId={7} preparationReady readinessMessage="Ready" filesRefreshKey={key} />;
    const { rerender } = render(panel(0));
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    const select = await screen.findByLabelText('Final file uploaded') as HTMLSelectElement;
    fireEvent.change(select, { target: { value: '11' } });
    rerender(panel(1));
    await waitFor(() => expect(select.querySelector('option[value="13"]')).toBeTruthy());
    expect(select.value).toBe('11');
  });

  it('moves to the newest final file when nobody picked one', async () => {
    const file = (id: number, current: boolean) => ({ id, created_at: `2026-11-${id}T01:00:00Z`, actor_name: 'Dana', file_digest: String(id).repeat(32), current });
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({ filing: null, downloads: [file(12, true)] })
      .mockResolvedValueOnce({ filing: null, downloads: [file(13, true), file(12, false)] });
    const panel = (key: number) => <FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" companyId={7} preparationReady readinessMessage="Ready" filesRefreshKey={key} />;
    const { rerender } = render(panel(0));
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    const select = await screen.findByLabelText('Final file uploaded') as HTMLSelectElement;
    expect(select.value).toBe('12');
    rerender(panel(1));
    await waitFor(() => expect(select.value).toBe('13'));
  });

  it('keeps saved status and history when an earlier refresh resolves afterwards', async () => {
    const rejected: PayrollFilingRecord = { ...submitted, filing_type: 'w2_gu_w3_ss', quarter: null, status: 'rejected', confirmation_number: 'OLD' };
    const saved: PayrollFilingRecord = { ...rejected, status: 'submitted', confirmation_number: 'RETRY', events: [...rejected.events, {
      ...submitted.events[0], id: 22, event_type: 'resubmitted', from_status: 'rejected', to_status: 'submitted', reference_number: 'RETRY', notes: 'Saved retry history',
    }] };
    let resolveRefresh!: (response: { filing: PayrollFilingRecord }) => void;
    const refresh = new Promise<{ filing: PayrollFilingRecord }>((resolve) => { resolveRefresh = resolve; });
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({ filing: rejected, downloads: [{ id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: true }] }).mockReturnValueOnce(refresh);
    apiMocks.recordPayrollFilingEvent.mockResolvedValue({ filing: saved });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record resubmission' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'RETRY' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana' } });
    fireEvent.click(screen.getByRole('button', { name: 'Refresh files' }));
    await waitFor(() => expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(2));
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);
    expect(await screen.findByText('Saved retry history')).toBeTruthy();
    await act(async () => { resolveRefresh({ filing: rejected }); await refresh; });
    expect(screen.getByText('Submitted; waiting for the agency result.')).toBeTruthy();
    expect(screen.getByText('Saved retry history')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record resubmission' })).toBeNull();
  });

  it('keeps a save for the previous year out of the newly chosen year', async () => {
    const saved: PayrollFilingRecord = { ...submitted, filing_type: 'w2_gu_w3_ss', quarter: null, events: [{ ...submitted.events[0], notes: 'Saved for 2026' }] };
    let resolveSave!: (response: { filing: PayrollFilingRecord }) => void;
    const save = new Promise<{ filing: PayrollFilingRecord }>((resolve) => { resolveSave = resolve; });
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({ filing: null, downloads: [{ id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: true }] })
      .mockResolvedValue({ filing: null, downloads: [] });
    apiMocks.recordPayrollFilingEvent.mockReturnValue(save);
    const { rerender } = render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'CONF' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana' } });
    fireEvent.submit(screen.getByRole('button', { name: /Sav/ }).closest('form')!);
    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(1));
    rerender(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2027} agency="ssa" preparationReady readinessMessage="Ready" />);
    await waitFor(() => expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(2));
    await act(async () => { resolveSave({ filing: saved }); await save; });
    expect(await screen.findByText('No agency submission recorded.')).toBeTruthy();
    expect(screen.queryByText('Saved for 2026')).toBeNull();
  });

  it('refreshes to the newest current file and labels stale downloads', async () => {
    const file = { created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64) };
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({ filing: null, downloads: [{ ...file, id: 93, current: false }, { ...file, id: 91, current: true }] })
      .mockResolvedValue({ filing: null, downloads: [{ ...file, id: 94, current: true }] });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    expect((screen.getByLabelText('Final file uploaded') as HTMLSelectElement).value).toBe('91');
    expect(screen.getByRole('option', { name: /out of date/ })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Refresh files' }));
    await waitFor(() => expect((screen.getByLabelText('Final file uploaded') as HTMLSelectElement).value).toBe('94'));
  });

  it('explains how to get a final file and makes receipts optional for current years', async () => {
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: null, downloads: [] });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    expect(screen.getByText(/Download the final W-2 e-file in Print and file first/)).toBeTruthy();
    expect((screen.getByLabelText('Receipt or agency response (optional)') as HTMLInputElement).required).toBe(false);
  });

  it('shows earlier W-2 history once across the two agency panels', async () => {
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: null, legacy_filing: { ...submitted, filing_type: 'w2_gu_w3_ss', quarter: null } });
    render(<>{['ssa', 'drt'].map((agency) => <FilingEvidencePanel key={agency} filingType="w2_gu_w3_ss" taxYear={2026} agency={agency} preparationReady readinessMessage="Ready" />)}</>);
    await waitFor(() => expect(screen.getAllByText('Earlier W-2 history — agency not recorded')).toHaveLength(1));
  });

  it('does not claim retained proof for receipt-free annual acceptance', async () => {
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: { ...submitted, status: 'accepted', filing_type: 'w2_gu_w3_ss', quarter: null, events: [] } });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    expect(await screen.findByText('Agency acceptance recorded.')).toBeTruthy();
    expect(screen.queryByText(/retained proof/)).toBeNull();
  });

  it('keeps submission disabled until the preparation workflow is ready', async () => {
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: null });

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={2}
        preparationReady={false}
        readinessMessage="Mark Guam W-1 ready first."
      />,
    );

    expect(await screen.findByText('No agency submission recorded.')).toBeTruthy();
    expect(screen.getByText('Mark Guam W-1 ready first.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Record submission' }).hasAttribute('disabled')).toBe(true);
  });

  it('records an agency rejection with its required evidence and updates the timeline', async () => {
    const rejected: PayrollFilingRecord = {
      ...submitted,
      status: 'rejected',
      resolved_at: '2026-07-21T02:00:00Z',
      confirmation_number: 'W1-REJECT-2',
      events: [...submitted.events, {
        ...submitted.events[0],
        id: 22,
        event_type: 'rejected',
        from_status: 'submitted',
        to_status: 'rejected',
        occurred_at: '2026-07-21T02:00:00Z',
        reference_number: 'W1-REJECT-2',
        signer_name: null,
        signer_title: null,
        notes: 'TIN mismatch; correct and resubmit.',
        evidence_document: {
          id: 32,
          file_name: 'w1-rejection.pdf',
          content_type: 'application/pdf',
          preview_available: true,
        },
      }],
    };
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: submitted });
    apiMocks.recordPayrollFilingEvent
      .mockRejectedValueOnce(new Error('Temporary failure'))
      .mockResolvedValueOnce({ filing: rejected });

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={2}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Record rejection' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'W1-REJECT-2' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Notes (required)'), { target: { value: 'TIN mismatch; correct and resubmit.' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'w1-rejection.pdf', { type: 'application/pdf' })] },
    });
    const saveButton = screen.getByRole('button', { name: 'Save evidence' });
    fireEvent.submit(saveButton.closest('form')!);

    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledOnce());
    expect((await screen.findByRole('alert')).textContent).toContain('Temporary failure');
    fireEvent.submit(saveButton.closest('form')!);
    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(2));

    const firstBody = apiMocks.recordPayrollFilingEvent.mock.calls[0][0] as FormData;
    const retryBody = apiMocks.recordPayrollFilingEvent.mock.calls[1][0] as FormData;
    expect(firstBody.get('filing_type')).toBe('w1');
    expect(firstBody.get('tax_year')).toBe('2026');
    expect(firstBody.get('quarter')).toBe('2');
    expect(firstBody.get('event_type')).toBe('rejected');
    expect(firstBody.get('idempotency_key')).toBe('filing-event-key-1');
    expect(retryBody.get('idempotency_key')).toBe(firstBody.get('idempotency_key'));
    expect(firstBody.get('occurred_at')).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:00\+10:00$/);
    expect(firstBody.has('file')).toBe(true);

    expect(await screen.findByText('Rejected; correct the filing and record the resubmission.')).toBeTruthy();
    expect(screen.getByText('TIN mismatch; correct and resubmit.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Record resubmission' })).toBeTruthy();
  });

  it('preselects the latest final download and records the selected agency without a receipt', async () => {
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: null, downloads: [
      { id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: true },
      { id: 90, created_at: '2026-11-19T01:00:00Z', actor_name: 'Dana', file_digest: 'a'.repeat(64), current: false },
    ] });
    apiMocks.recordPayrollFilingEvent.mockResolvedValue({ filing: { ...submitted, filing_type: 'w2_gu_w3_ss', agency: 'ssa' } });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} companyId={3} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record submission' }));
    expect((screen.getByLabelText('Final file uploaded') as HTMLSelectElement).value).toBe('91');
    expect(screen.getByLabelText('Receipt or agency response (optional)').hasAttribute('required')).toBe(false);
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'WFID-1' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana' } });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);
    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledOnce());
    const data = apiMocks.recordPayrollFilingEvent.mock.calls[0][0] as FormData;
    expect(data.get('agency')).toBe('ssa');
    expect(data.get('download_audit_id')).toBe('91');
    expect(apiMocks.recordPayrollFilingEvent.mock.calls[0][1]).toBe(3);
  });

  it('surfaces loading failures through an accessible alert', async () => {
    apiMocks.payrollFilingRecord.mockRejectedValue(new Error('Evidence service unavailable'));

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={2}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('Evidence service unavailable'));
  });

  it('supports Journey J1.1(a): renders multi-attempt original chains with rejected Attempt #1 preserved immutably alongside accepted Attempt #2', async () => {
    const attempt1Submitted: PayrollFilingRecord = {
      ...submitted,
      id: 101,
      quarter: 3,
      filing_kind: 'original',
      sequence_number: 1,
      lineage_preserved: true,
      superseded_at: null,
      supersedes_filing_record_id: null,
      confirmation_number: 'W1-Q3-ORIG-1',
      submitted_at: '2026-10-15T00:00:00Z',
      events: [{
        ...submitted.events[0],
        id: 201,
        reference_number: 'W1-Q3-ORIG-1',
        occurred_at: '2026-10-15T00:00:00Z',
      }],
    };
    const attempt1Rejected: PayrollFilingRecord = {
      ...attempt1Submitted,
      status: 'rejected',
      resolved_at: '2026-10-16T01:00:00Z',
      events: [
        ...attempt1Submitted.events,
        {
          ...submitted.events[0],
          id: 202,
          event_type: 'rejected',
          from_status: 'submitted',
          to_status: 'rejected',
          occurred_at: '2026-10-16T01:00:00Z',
          reference_number: 'DRT-REJ-1',
          signer_name: null,
          signer_title: null,
          notes: 'EIN typo on Q3 Guam W-1',
        },
      ],
    };
    const attempt1Superseded: PayrollFilingRecord = {
      ...attempt1Rejected,
      superseded_at: '2026-10-17T02:00:00Z',
    };
    const attempt2Submitted: PayrollFilingRecord = {
      ...submitted,
      id: 102,
      quarter: 3,
      filing_kind: 'original',
      sequence_number: 2,
      lineage_preserved: true,
      superseded_at: null,
      supersedes_filing_record_id: 101,
      status: 'submitted',
      confirmation_number: 'W1-Q3-ORIG-2',
      submitted_at: '2026-10-17T02:00:00Z',
      resolved_at: null,
      events: [{
        ...submitted.events[0],
        id: 203,
        event_type: 'resubmitted',
        from_status: 'rejected',
        to_status: 'submitted',
        occurred_at: '2026-10-17T02:00:00Z',
        reference_number: 'W1-Q3-ORIG-2',
      }],
    };
    const attempt2Accepted: PayrollFilingRecord = {
      ...attempt2Submitted,
      status: 'accepted',
      resolved_at: '2026-10-18T03:00:00Z',
      events: [
        ...attempt2Submitted.events,
        {
          ...submitted.events[0],
          id: 204,
          event_type: 'accepted',
          from_status: 'submitted',
          to_status: 'accepted',
          occurred_at: '2026-10-18T03:00:00Z',
          reference_number: 'DRT-ACC-2',
          signer_name: null,
          signer_title: null,
          notes: 'Accepted by DRT',
        },
      ],
    };

    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: attempt1Rejected, filings: [attempt1Rejected] });
    apiMocks.recordPayrollFilingEvent
      .mockResolvedValueOnce({ filing: attempt2Submitted, filings: [attempt1Superseded, attempt2Submitted] })
      .mockResolvedValueOnce({ filing: attempt2Accepted, filings: [attempt1Superseded, attempt2Accepted] });

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={3}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    expect(await screen.findByText(/Confirmation W1-Q3-ORIG-1/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Record resubmission' }));
    expect(screen.getByText(/Records Attempt #2 as a replacement original while preserving Attempt #1 immutably/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'W1-Q3-ORIG-2' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Authorized signer'), { target: { value: 'Client Owner' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'w1-attempt-2.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);

    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(1));
    const resubmitFormData = apiMocks.recordPayrollFilingEvent.mock.calls[0][0] as FormData;
    expect(resubmitFormData.get('filing_record_id')).toBe('101');
    expect(resubmitFormData.get('event_type')).toBe('resubmitted');

    expect(await screen.findByText('Filing history (2 attempts)')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Record acceptance' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'DRT-ACC-2' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'w1-accepted.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);

    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(2));
    const acceptFormData = apiMocks.recordPayrollFilingEvent.mock.calls[1][0] as FormData;
    expect(acceptFormData.get('filing_record_id')).toBe('102');
    expect(acceptFormData.get('event_type')).toBe('accepted');

    const historySection = await screen.findByLabelText('Filing attempt history');
    const attemptItems = Array.from(historySection.querySelectorAll<HTMLElement>(':scope > ol > li'));
    expect(attemptItems).toHaveLength(2);

    const attempt2Row = within(attemptItems[0]);
    expect(attempt2Row.getByText('Attempt #2')).toBeTruthy();
    expect(attempt2Row.getByText('Current')).toBeTruthy();
    expect(attempt2Row.getByText('Accepted')).toBeTruthy();
    expect(attempt2Row.getByText(/Confirmation W1-Q3-ORIG-2/)).toBeTruthy();
    expect(attempt2Row.getByText('Accepted by DRT')).toBeTruthy();

    const attempt1Row = within(attemptItems[1]);
    expect(attempt1Row.getByText('Attempt #1')).toBeTruthy();
    expect(attempt1Row.getByText('Superseded')).toBeTruthy();
    expect(attempt1Row.getByText('Rejected')).toBeTruthy();
    expect(attempt1Row.getByText(/Confirmation W1-Q3-ORIG-1/)).toBeTruthy();
    expect(attempt1Row.getByText('EIN typo on Q3 Guam W-1')).toBeTruthy();
  });

  it('blocks saving and warns if refreshing annual downloads loads a newer filing attempt while the resubmission form is open', async () => {
    const download1 = { id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: true };
    const download2 = { id: 92, created_at: '2026-11-21T01:00:00Z', actor_name: 'Dana', file_digest: 'c'.repeat(64), current: true };
    const attempt1Rejected: PayrollFilingRecord = {
      ...submitted,
      id: 101,
      filing_type: 'w2_gu_w3_ss',
      agency: 'ssa',
      quarter: null,
      filing_kind: 'original',
      sequence_number: 1,
      lineage_preserved: true,
      superseded_at: null,
      status: 'rejected',
      resolved_at: '2026-11-20T03:00:00Z',
      confirmation_number: 'SSA-ATTEMPT-1',
    };
    const attempt1Superseded: PayrollFilingRecord = {
      ...attempt1Rejected,
      superseded_at: '2026-11-21T02:00:00Z',
    };
    const attempt2Rejected: PayrollFilingRecord = {
      ...attempt1Rejected,
      id: 102,
      sequence_number: 2,
      supersedes_filing_record_id: 101,
      superseded_at: null,
      status: 'rejected',
      submitted_at: '2026-11-21T02:00:00Z',
      resolved_at: '2026-11-21T04:00:00Z',
      confirmation_number: 'SSA-ATTEMPT-2',
    };

    apiMocks.payrollFilingRecord
      .mockResolvedValueOnce({ filing: attempt1Rejected, filings: [attempt1Rejected], downloads: [download1] })
      .mockResolvedValueOnce({ filing: attempt2Rejected, filings: [attempt1Superseded, attempt2Rejected], downloads: [download2] });

    render(
      <FilingEvidencePanel
        filingType="w2_gu_w3_ss"
        taxYear={2026}
        agency="ssa"
        preparationReady
        readinessMessage="Ready"
      />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Record resubmission' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'SSA-RETRY' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Notes (optional)'), { target: { value: 'Stale draft note' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response (optional)'), {
      target: { files: [new File(['proof'], 'attempt-1-retry.pdf', { type: 'application/pdf' })] },
    });

    fireEvent.click(screen.getByRole('button', { name: 'Refresh files' }));
    await waitFor(() => expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(2));

    expect(
      await screen.findByText(/A newer filing attempt was loaded after you opened this form\. Close and reopen the form to record against the latest filing attempt\./),
    ).toBeTruthy();

    const saveButton = screen.getByRole('button', { name: 'Save evidence' });
    expect(saveButton.hasAttribute('disabled')).toBe(true);

    // Action button must be disabled while the stale draft is open so the operator cannot retarget without closing.
    const resubmitButton = screen.getByRole('button', { name: 'Record resubmission' });
    expect(resubmitButton.hasAttribute('disabled')).toBe(true);
    fireEvent.click(resubmitButton);
    expect(screen.getByRole('button', { name: 'Save evidence' }).hasAttribute('disabled')).toBe(true);

    fireEvent.submit(saveButton.closest('form')!);
    expect(apiMocks.recordPayrollFilingEvent).not.toHaveBeenCalled();

    // Closing and reopening clears the warning, resets all previously entered draft inputs, and targets Attempt #2 explicitly.
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    const reopenResubmitButton = screen.getByRole('button', { name: 'Record resubmission' });
    expect(reopenResubmitButton.hasAttribute('disabled')).toBe(false);
    fireEvent.click(reopenResubmitButton);
    expect(screen.queryByText(/A newer filing attempt was loaded/)).toBeNull();
    expect(screen.getByRole('button', { name: 'Save evidence' }).hasAttribute('disabled')).toBe(false);
    expect((screen.getByLabelText('Agency reference number') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('Prepared / recorded by') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('Notes (optional)') as HTMLTextAreaElement).value).toBe('');
    expect((screen.getByLabelText('Receipt or agency response (optional)') as HTMLInputElement).files).toHaveLength(0);
    expect((screen.getByLabelText('Final file uploaded') as HTMLSelectElement).value).toBe('92');
  });

  it('resets controlled downloadId back to the current download when openForm is triggered directly', async () => {
    const olderDownload = { id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: false };
    const currentDownload = { id: 92, created_at: '2026-11-21T01:00:00Z', actor_name: 'Dana', file_digest: 'c'.repeat(64), current: true };
    const rejectedAnnual: PayrollFilingRecord = {
      ...submitted,
      id: 101,
      filing_type: 'w2_gu_w3_ss',
      agency: 'ssa',
      quarter: null,
      filing_kind: 'original',
      sequence_number: 1,
      lineage_preserved: true,
      superseded_at: null,
      status: 'rejected',
      resolved_at: '2026-11-20T03:00:00Z',
      confirmation_number: 'SSA-ATTEMPT-1',
    };

    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: rejectedAnnual,
      filings: [rejectedAnnual],
      downloads: [olderDownload, currentDownload],
    });

    render(
      <FilingEvidencePanel
        filingType="w2_gu_w3_ss"
        taxYear={2026}
        agency="ssa"
        preparationReady
        readinessMessage="Ready"
      />,
    );

    const resubmitButton = await screen.findByRole('button', { name: 'Record resubmission' });
    fireEvent.click(resubmitButton);

    const fileSelect = screen.getByLabelText('Final file uploaded') as HTMLSelectElement;
    expect(fileSelect.value).toBe('92');

    // Select the older non-current download, then invoke openForm directly without Cancel or Refresh.
    fireEvent.change(fileSelect, { target: { value: '91' } });
    expect(fileSelect.value).toBe('91');

    fireEvent.click(resubmitButton);
    expect((screen.getByLabelText('Final file uploaded') as HTMLSelectElement).value).toBe('92');
    expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(1);
  });

  it('clears draft form inputs and resets idempotency key when switching actions via openForm', async () => {
    let keyCounter = 0;
    vi.stubGlobal('crypto', { randomUUID: () => `filing-event-key-${++keyCounter}` });
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: submitted, filings: [submitted] });
    apiMocks.recordPayrollFilingEvent
      .mockRejectedValueOnce(new Error('First attempt failed'))
      .mockResolvedValueOnce({ filing: { ...submitted, status: 'rejected' }, filings: [{ ...submitted, status: 'rejected' }] });

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={2}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Record acceptance' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'ACC-DRAFT' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Notes (optional)'), { target: { value: 'Acceptance draft note' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'acc-draft.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);
    expect((await screen.findByRole('alert')).textContent).toContain('First attempt failed');

    // Switching to another action resets all inputs, error, and idempotency key.
    fireEvent.click(screen.getByRole('button', { name: 'Record rejection' }));
    expect(screen.queryByRole('alert')).toBeNull();
    expect((screen.getByLabelText('Agency reference number') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('Prepared / recorded by') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('Notes (required)') as HTMLTextAreaElement).value).toBe('');
    expect((screen.getByLabelText('Receipt or agency response') as HTMLInputElement).files).toHaveLength(0);

    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'REJ-FINAL' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Notes (required)'), { target: { value: 'Rejection reason' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'rej-final.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);
    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(2));
    const firstKey = (apiMocks.recordPayrollFilingEvent.mock.calls[0][0] as FormData).get('idempotency_key');
    const secondKey = (apiMocks.recordPayrollFilingEvent.mock.calls[1][0] as FormData).get('idempotency_key');
    expect(firstKey).toBe('filing-event-key-1');
    expect(secondKey).toBe('filing-event-key-2');
  });

  it('selects the preferred current original from filings on delayed replay after a newer replacement exists', async () => {
    const attempt1Superseded: PayrollFilingRecord = {
      ...submitted,
      id: 101,
      quarter: 3,
      filing_kind: 'original',
      sequence_number: 1,
      lineage_preserved: true,
      status: 'rejected',
      resolved_at: '2026-10-16T01:00:00Z',
      superseded_at: '2026-10-17T02:00:00Z',
      confirmation_number: 'W1-Q3-ORIG-1',
    };
    const attempt2Superseded: PayrollFilingRecord = {
      ...submitted,
      id: 102,
      quarter: 3,
      filing_kind: 'original',
      sequence_number: 2,
      lineage_preserved: true,
      supersedes_filing_record_id: 101,
      status: 'rejected',
      resolved_at: '2026-10-18T01:00:00Z',
      superseded_at: '2026-10-19T02:00:00Z',
      confirmation_number: 'W1-Q3-ORIG-2',
    };
    const attempt3Submitted: PayrollFilingRecord = {
      ...submitted,
      id: 103,
      quarter: 3,
      filing_kind: 'original',
      sequence_number: 3,
      lineage_preserved: true,
      supersedes_filing_record_id: 102,
      status: 'submitted',
      resolved_at: null,
      superseded_at: null,
      confirmation_number: 'W1-Q3-ORIG-3',
    };
    const attempt3Accepted: PayrollFilingRecord = {
      ...attempt3Submitted,
      status: 'accepted',
      resolved_at: '2026-10-20T03:00:00Z',
    };

    const initialRejected: PayrollFilingRecord = { ...attempt1Superseded, superseded_at: null };
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: initialRejected, filings: [initialRejected] });
    apiMocks.recordPayrollFilingEvent
      .mockResolvedValueOnce({
        // Even if a stale response set `filing` to superseded attempt2, the panel derives Attempt #3 from `filings`.
        filing: attempt2Superseded,
        recorded_filing: attempt2Superseded,
        filings: [attempt1Superseded, attempt2Superseded, attempt3Submitted],
      })
      .mockResolvedValueOnce({
        filing: attempt3Accepted,
        recorded_filing: attempt3Accepted,
        filings: [attempt1Superseded, attempt2Superseded, attempt3Accepted],
      });

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={3}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Record resubmission' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'W1-Q3-ORIG-2' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Authorized signer'), { target: { value: 'Client Owner' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'w1-attempt-2.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);

    expect(await screen.findByText('Filing history (3 attempts)')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record resubmission' })).toBeNull();

    // Next action targets Attempt #3 (103), not superseded Attempt #2 (102)
    fireEvent.click(screen.getByRole('button', { name: 'Record acceptance' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'DRT-ACC-3' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Dana Accountant' } });
    fireEvent.change(screen.getByLabelText('Receipt or agency response'), {
      target: { files: [new File(['proof'], 'w1-attempt-3-acc.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);

    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(2));
    const acceptFormData = apiMocks.recordPayrollFilingEvent.mock.calls[1][0] as FormData;
    expect(acceptFormData.get('filing_record_id')).toBe('103');
  });

  it('renders recorded amendment history with track/external-original metadata and hides original correction_needed once amendments exist', async () => {
    const acceptedOriginal: PayrollFilingRecord = {
      ...submitted,
      id: 201,
      filing_type: 'federal_941',
      display_name: 'Federal Form 941',
      quarter: 2,
      filing_kind: 'original',
      sequence_number: 1,
      lineage_preserved: true,
      status: 'accepted',
      resolved_at: '2026-07-22T02:00:00Z',
      confirmation_number: '941-ORIG-1',
    };
    const amendment1: PayrollFilingRecord = {
      ...acceptedOriginal,
      id: 202,
      filing_kind: 'amendment',
      sequence_number: 1,
      amendment_track: 'adjustment',
      supersedes_filing_record_id: 201,
      effective_baseline_filing_record_id: 201,
      status: 'accepted',
      submitted_at: '2026-08-01T02:00:00Z',
      resolved_at: '2026-08-05T02:00:00Z',
      confirmation_number: '941X-ADJ-1',
      external_original_reference: {
        provider_label: 'Prior Payroll Co',
        confirmation_number: 'EXT-941-1',
        original_filed_on: '2026-07-15',
      },
      external_original_document: {
        id: 88,
        file_name: 'prior-941.pdf',
        content_type: 'application/pdf',
        preview_available: true,
      },
      events: [{
        ...submitted.events[0],
        id: 301,
        event_type: 'submitted',
        reference_number: '941X-ADJ-1',
        notes: 'Adjusted Q2 taxable wages',
      }],
    };

    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: acceptedOriginal,
      filings: [acceptedOriginal],
      amendments: [amendment1],
    });

    render(
      <FilingEvidencePanel
        filingType="federal_941"
        taxYear={2026}
        quarter={2}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    const amendmentSection = await screen.findByLabelText('Amendment history');
    expect(within(amendmentSection).getByText('Amendment #1 · Adjustment')).toBeTruthy();
    expect(within(amendmentSection).getByText(/Confirmation 941X-ADJ-1/)).toBeTruthy();
    expect(within(amendmentSection).getByText(/Prior Payroll Co · EXT-941-1/)).toBeTruthy();
    expect(within(amendmentSection).getByRole('button', { name: 'Download external original proof' })).toBeTruthy();
    expect(within(amendmentSection).getByText('Adjusted Q2 taxable wages')).toBeTruthy();

    // Original correction_needed action is hidden once an amendment exists
    expect(screen.queryByRole('button', { name: 'Record correction needed' })).toBeNull();
  });

  it('handles filing: null with external-original amendments safely without rendering original outcome controls against an amendment', async () => {
    const submittedExternalAmendment: PayrollFilingRecord = {
      ...submitted,
      id: 305,
      filing_type: 'w1',
      display_name: 'Guam W-1',
      quarter: 3,
      filing_kind: 'amendment',
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record_id: null,
      effective_baseline_filing_record_id: null,
      status: 'submitted',
      resolved_at: null,
      confirmation_number: 'W1-EXT-AMEND-1',
      external_original_reference: {
        provider_label: 'Prior Payroll Co',
        confirmation_number: 'PRIOR-W1-Q3',
        original_filed_on: '2026-10-10',
      },
      events: [{
        ...submitted.events[0],
        id: 401,
        event_type: 'submitted',
        reference_number: 'W1-EXT-AMEND-1',
        notes: 'Amending prior-provider Q3 Guam W-1',
      }],
    };

    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: null,
      filings: [],
      amendments: [submittedExternalAmendment],
    });

    const { unmount } = render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={3}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    const amendmentSection = await screen.findByLabelText('Amendment history');
    expect(within(amendmentSection).getByText('Amendment #1')).toBeTruthy();
    expect(within(amendmentSection).getByText(/Confirmation W1-EXT-AMEND-1/)).toBeTruthy();
    expect(within(amendmentSection).getByText(/Prior Payroll Co · PRIOR-W1-Q3/)).toBeTruthy();

    // Must NOT render original outcome controls against an amendment,
    // but MUST keep "Record submission" available and clickable so an in-app original can still be recorded.
    expect(screen.queryByRole('button', { name: 'Record acceptance' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record accepted with errors' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record rejection' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record resubmission' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record correction needed' })).toBeNull();

    const recordSubmissionButton = screen.getByRole('button', { name: 'Record submission' });
    expect(recordSubmissionButton.hasAttribute('disabled')).toBe(false);
    fireEvent.click(recordSubmissionButton);
    expect(screen.getByRole('button', { name: 'Save evidence' })).toBeTruthy();

    unmount();

    // Defensive check: even if a response mistakenly places an amendment in `filing`, it is ignored as original fallback
    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: submittedExternalAmendment,
      filings: [],
      amendments: [submittedExternalAmendment],
    });

    render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={3}
        preparationReady
        readinessMessage="Ready"
      />,
    );

    await screen.findByLabelText('Amendment history');
    expect(screen.queryByRole('button', { name: 'Record acceptance' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record rejection' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record accepted with errors' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Record submission' })).toBeTruthy();
  });

  it('uses the API amendment flag so an SSA view of a 2025 legacy original amended at DRT offers no resubmission', async () => {
    const legacyOriginal: PayrollFilingRecord = {
      ...submitted,
      id: 401,
      filing_type: 'w2_gu_w3_ss',
      agency: 'legacy',
      quarter: null,
      tax_year: 2025,
      filing_kind: 'original',
      sequence_number: 1,
      lineage_preserved: true,
      status: 'accepted_with_errors',
      resolved_at: '2026-02-10T02:00:00Z',
      confirmation_number: 'W2-2025-LEGACY',
    };

    apiMocks.payrollFilingRecord.mockResolvedValueOnce({
      filing: { ...legacyOriginal, has_amendment_children: false },
      filings: [{ ...legacyOriginal, has_amendment_children: false }],
      amendments: [],
    });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2025} agency="ssa" preparationReady readinessMessage="Ready" />);
    expect(await screen.findByRole('button', { name: 'Record resubmission' })).toBeTruthy();
    cleanup();

    // The DRT amendment is outside the SSA-filtered amendment list.
    apiMocks.payrollFilingRecord.mockResolvedValueOnce({
      filing: { ...legacyOriginal, has_amendment_children: true },
      filings: [{ ...legacyOriginal, has_amendment_children: true }],
      amendments: [],
    });
    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2025} agency="ssa" preparationReady readinessMessage="Ready" />);
    expect(await screen.findByText('Accepted with errors; correct the filing and record the resubmission.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record resubmission' })).toBeNull();
  });

  it('reloads instead of wiping an amendment that a refresh loaded while the save was in flight', async () => {
    const download = { id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: true };
    const rejected: PayrollFilingRecord = { ...submitted, id: 501, filing_type: 'w2_gu_w3_ss', agency: 'ssa', quarter: null, filing_kind: 'original', status: 'rejected', confirmation_number: 'SSA-REJ' };
    const saved: PayrollFilingRecord = { ...rejected, status: 'submitted', confirmation_number: 'SSA-RETRY' };
    const newerAmendment: PayrollFilingRecord = {
      ...rejected,
      id: 502,
      filing_kind: 'amendment',
      sequence_number: 1,
      status: 'submitted',
      confirmation_number: 'SSA-W2C-1',
      events: [],
    };
    let resolveRefresh!: (response: unknown) => void;
    const refresh = new Promise((resolve) => { resolveRefresh = resolve; });
    let resolveSave!: (response: unknown) => void;
    const save = new Promise((resolve) => { resolveSave = resolve; });
    apiMocks.payrollFilingRecord
      .mockResolvedValueOnce({ filing: rejected, filings: [rejected], amendments: [], downloads: [download] })
      .mockReturnValueOnce(refresh)
      .mockResolvedValueOnce({ filing: saved, filings: [saved], amendments: [newerAmendment], downloads: [download] });
    apiMocks.recordPayrollFilingEvent.mockReturnValue(save);

    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record resubmission' }));
    fireEvent.click(screen.getByRole('button', { name: 'Refresh files' }));
    await waitFor(() => expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(2));
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);
    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(1));

    await act(async () => {
      resolveRefresh({ filing: rejected, filings: [rejected], amendments: [newerAmendment], downloads: [download] });
      await refresh;
    });
    expect(await screen.findByText(/Confirmation SSA-W2C-1/)).toBeTruthy();

    await act(async () => {
      resolveSave({ filing: saved, filings: [saved], amendments: [] });
      await save;
    });
    await waitFor(() => expect(apiMocks.payrollFilingRecord).toHaveBeenCalledTimes(3));
    expect(await screen.findByText('Submitted; waiting for the agency result.')).toBeTruthy();
    expect(screen.getByText(/Confirmation SSA-W2C-1/)).toBeTruthy();
  });

  it('blocks saving an open resubmission form once a refresh shows the original was amended', async () => {
    const download = { id: 91, created_at: '2026-11-20T01:00:00Z', actor_name: 'Dana', file_digest: 'b'.repeat(64), current: true };
    const withErrors: PayrollFilingRecord = { ...submitted, id: 601, filing_type: 'w2_gu_w3_ss', agency: 'ssa', quarter: null, filing_kind: 'original', status: 'accepted_with_errors', confirmation_number: 'SSA-AWE' };
    const amendment: PayrollFilingRecord = {
      ...withErrors,
      id: 602,
      filing_kind: 'amendment',
      sequence_number: 1,
      supersedes_filing_record_id: 601,
      status: 'submitted',
      confirmation_number: 'SSA-W2C-1',
      events: [],
    };
    apiMocks.payrollFilingRecord
      .mockResolvedValueOnce({ filing: withErrors, filings: [withErrors], amendments: [], downloads: [download] })
      .mockResolvedValueOnce({ filing: withErrors, filings: [withErrors], amendments: [amendment], downloads: [download] });

    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2026} agency="ssa" preparationReady readinessMessage="Ready" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Record resubmission' }));
    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'SSA-RETRY' } });
    fireEvent.click(screen.getByRole('button', { name: 'Refresh files' }));

    expect(await screen.findByText(/this action is no longer available/)).toBeTruthy();
    const saveButton = screen.getByRole('button', { name: 'Save evidence' });
    expect(saveButton.hasAttribute('disabled')).toBe(true);
    fireEvent.submit(saveButton.closest('form')!);
    expect(apiMocks.recordPayrollFilingEvent).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: 'Record resubmission' })).toBeNull();
  });

  it('names the agency on each W-2 amendment so SSA and DRT chains read apart', async () => {
    const legacyOriginal: PayrollFilingRecord = {
      ...submitted,
      id: 701,
      filing_type: 'w2_gu_w3_ss',
      agency: 'legacy',
      quarter: null,
      tax_year: 2025,
      filing_kind: 'original',
      status: 'accepted',
      confirmation_number: 'W2-2025',
      has_amendment_children: true,
    };
    const amendmentFor = (id: number, agency: string, agencyLabel: string | undefined, confirmation: string): PayrollFilingRecord => ({
      ...legacyOriginal,
      id,
      agency,
      agency_label: agencyLabel,
      filing_kind: 'amendment',
      sequence_number: 1,
      supersedes_filing_record_id: 701,
      confirmation_number: confirmation,
      has_amendment_children: undefined,
      events: [],
    });
    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: legacyOriginal,
      filings: [legacyOriginal],
      amendments: [
        amendmentFor(702, 'ssa', 'Social Security (BSO)', 'SSA-W2C-1'),
        amendmentFor(703, 'drt', undefined, 'DRT-W2C-1'),
      ],
    });

    render(<FilingEvidencePanel filingType="w2_gu_w3_ss" taxYear={2025} preparationReady readinessMessage="Ready" />);
    const amendmentSection = await screen.findByLabelText('Amendment history');
    expect(within(amendmentSection).getByText('Social Security (BSO) · Amendment #1')).toBeTruthy();
    expect(within(amendmentSection).getByText('Guam DRT (GuamTax) · Amendment #1')).toBeTruthy();
  });

  it('does not notify onFilingStatusChange if a pending save resolves after unmount', async () => {
    const onFilingStatusChange = vi.fn();
    let resolveSave!: (value: { filing: PayrollFilingRecord; filings: PayrollFilingRecord[] }) => void;
    apiMocks.payrollFilingRecord.mockResolvedValue({ filing: submitted, filings: [submitted] });
    apiMocks.recordPayrollFilingEvent.mockImplementation(
      () => new Promise((resolve) => { resolveSave = resolve; }),
    );

    const { unmount } = render(
      <FilingEvidencePanel
        filingType="w1"
        taxYear={2026}
        quarter={2}
        preparationReady
        readinessMessage="Ready"
        onFilingStatusChange={onFilingStatusChange}
      />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Record acceptance' }));
    onFilingStatusChange.mockClear();

    fireEvent.change(screen.getByLabelText('Agency reference number'), { target: { value: 'W1-ACC-2' } });
    fireEvent.change(screen.getByLabelText('Prepared / recorded by'), { target: { value: 'Payroll Admin' } });
    const fileInput = screen.getByLabelText('Receipt or agency response') as HTMLInputElement;
    fireEvent.change(fileInput, { target: { files: [new File(['pdf'], 'acc.pdf', { type: 'application/pdf' })] } });
    fireEvent.submit(screen.getByRole('button', { name: 'Save evidence' }).closest('form')!);

    await waitFor(() => expect(apiMocks.recordPayrollFilingEvent).toHaveBeenCalledTimes(1));
    unmount();

    const accepted: PayrollFilingRecord = { ...submitted, status: 'accepted' };
    resolveSave({ filing: accepted, filings: [accepted] });
    await Promise.resolve();
    await Promise.resolve();

    expect(onFilingStatusChange).not.toHaveBeenCalled();
  });
});

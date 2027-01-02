// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Form941xDetail, Form941xMeta, Form941xStatuteEvaluation, Form941xSummary } from '@/services/form-941x';
import { Form941xCorrections } from './Form941xCorrections';

const apiMocks = vi.hoisted(() => ({
  list: vi.fn(),
  show: vi.fn(),
  preview: vi.fn(),
  suggestCorrected: vi.fn(),
  create: vi.fn(),
  createPairedGroup: vi.fn(),
  splitIntoPairedGroup: vi.fn(),
  update: vi.fn(),
  transition: vi.fn(),
  reopenAfterRejection: vi.fn(),
  verifyBaseline: vi.fn(),
  void: vi.fn(),
  recordDisposition: vi.fn(),
  attachEvidence: vi.fn(),
  downloadDocument: vi.fn(),
  downloadWorksheetPdf: vi.fn(),
  recordFilingEvent: vi.fn(),
}));

const companyState = vi.hoisted(() => ({
  activeCompanyId: 7 as number | null,
  companies: [
    { id: 7, name: 'Harbor Supply Co' },
    { id: 20, name: 'Pacific Crest Builders' },
  ],
  switchCompany: vi.fn(),
}));

vi.mock('@/services/form-941x', () => ({ form941xApi: apiMocks }));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: companyState.activeCompanyId,
    activeCompany: { id: 7, name: 'Harbor Supply Co' },
    companies: companyState.companies,
    switchCompany: companyState.switchCompany,
  }),
}));

function renderPage(initialEntries?: string[]) {
  return render(
    <MemoryRouter initialEntries={initialEntries}>
      <Form941xCorrections />
    </MemoryRouter>,
  );
}

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, actions }: { title: string; actions?: React.ReactNode }) => (
    <header>
      <h1>{title}</h1>
      {actions}
    </header>
  ),
}));

const guidance = 'Guam employers skip Form 941-X Lines 6-7 unless employees are subject to U.S. federal income tax withholding.';

const meta: Form941xMeta = {
  switch_on: true,
  can_write: true,
  can_record_disposition: true,
  can_mark_ready: true,
  as_of_chst: '2026-12-06',
  guam_w1_guidance: guidance,
  line_definitions: [
    { key: 'line_6_fit_wages', number: 6, label: 'Wages, tips, and other compensation (U.S. income tax)', kind: 'fit_wages' },
    { key: 'line_7_fit_withheld', number: 7, label: 'U.S. federal income tax withheld', kind: 'fit_withheld' },
    { key: 'line_8_ss_wages', number: 8, label: 'Taxable social security wages', kind: 'fica' },
    { key: 'line_9_qualified_sick_leave', number: 9, label: 'Qualified sick leave wages', kind: 'leave' },
    { key: 'line_12_medicare_wages_tips', number: 12, label: 'Taxable Medicare wages and tips', kind: 'fica' },
    { key: 'line_13_additional_medicare_wages', number: 13, label: 'Wages and tips subject to Additional Medicare Tax', kind: 'additional_medicare' },
  ],
  original_filing_records: [
    { id: 501, tax_year: 2026, quarter: 3, status: 'accepted', confirmation_number: 'MEF-Q3', submitted_at: '2026-10-30T00:00:00Z' },
    { id: 502, tax_year: 2026, quarter: 2, status: 'accepted', confirmation_number: 'MEF-Q2', submitted_at: '2026-07-30T00:00:00Z' },
  ],
  w2c_batches: [
    {
      id: 701,
      display_name: 'W-2c batch 2026-1',
      tax_year: 2026,
      sequence_number: 1,
      status: 'ready_to_file',
      target_agencies: ['ssa', 'drt'],
      employee_count: 1,
      fica_deltas: {
        social_security_wages: '1000.00',
        social_security_tips: '0.00',
        medicare_wages_tips: '0.00',
        social_security_tax_withheld: '62.00',
        medicare_tax_withheld: '0.00',
      },
    },
  ],
  depositor_schedules_by_year: { '2026': 'semiweekly' },
};

const summary: Form941xSummary = {
  id: 41,
  label: 'Form 941-X Q3 2026 #1',
  tax_year: 2026,
  quarter: 3,
  sequence_number: 1,
  process_type: 'underreported',
  amendment_track: 'adjustment',
  status: 'filed',
  irs_disposition: 'pending',
  total_tax_correction: '124.00',
  manual_cpa_review_required: true,
  holds_quarter: true,
  lock_version: 3,
  updated_at: '2026-12-01T00:00:00Z',
};

function statuteEvaluation(overrides: Partial<Form941xStatuteEvaluation> = {}): Form941xStatuteEvaluation {
  return {
    effective_filing_date: '2026-12-06',
    filing_date_basis: 'current_chst_date',
    deemed_filing_date: '2027-04-15',
    original_filed_on: '2026-10-30',
    three_year_expires_on: '2030-04-15',
    two_year_payment_expires_on: null,
    consent_assessment_expires_on: null,
    consent_refund_expires_on: null,
    refund_statute_expires_on: null,
    assessment_statute_expires_on: '2030-04-15',
    remaining_refund_days: null,
    paid_recovery: false,
    adjustment_blocked_90_day: null,
    refund_statute_expired: null,
    unpaid_abatement_exempt: false,
    consent_verified: false,
    consent_active: false,
    governing_cap_basis: null,
    lookback_start_date: null,
    holiday_lookback_applied: false,
    requested_refund: null,
    recoverable_cap: null,
    cap_exceeded: false,
    section_7502_proof_required: false,
    section_7502_proof_valid: false,
    discovery_due_date: null,
    timely_by_discovery_due_date: false,
    interest_free_eligible: false,
    interest_free_checks: [
      { key: 'open_assessment_period', status: 'pass', message: 'The assessment period is open through 2030-04-15.' },
      { key: 'timely_by_discovery_due_date', status: 'fail', message: 'Enter the date the error was discovered.' },
      { key: 'full_payment_by_filing', status: 'fail', message: 'No full payment of the underreported tax is recorded. A credit from a paired Claim does not count as payment.' },
      { key: 'no_statutory_exclusion', status: 'pass', message: 'No statutory exclusion applies.' },
    ],
    blocking_reasons: [],
    adjustment_blocking_reasons: [],
    warnings: [],
    manual_cpa_review_reasons: [],
    manual_cpa_review_required: false,
    ...overrides,
  };
}

function detail(overrides: Partial<Form941xDetail> = {}): Form941xDetail {
  return {
    ...summary,
    includes_us_fit_withholding: false,
    irc_3509_applicable: false,
    line_values: {
      line_8_ss_wages: {
        line_number: 8,
        label: 'Taxable social security wages',
        corrected: '11000.00',
        previously_reported: '10000.00',
        difference: '1000.00',
        tax_correction: '124.00',
        share_split: 'both_shares',
      },
      totals: { line_23_total_tax_correction: '124.00', line_27_total_tax_correction: '124.00' },
    },
    baseline: { verified: true, verified_at: null, verified_by_name: 'Staff Reviewer', stale: false, previously_reported: {}, applied_correction_ids: [],
      pending_verification_lines: {}, stored_column2_differs_from_live_baseline: false, fingerprint: 'f'.repeat(64) },
    overreporting_recovery_kind: null,
    unpaid_assessment_reference: null,
    prior_claim_for_same_overpayment: false,
    prior_claim_reference: null,
    overpayment_category_key: null,
    distinct_overpayment_note: null,
    irs_adjustment_impermissible_notice: false,
    irs_impermissible_notice_reference: null,
    discovery_date: null,
    expected_filing_date: null,
    overpayment_paid_on: null,
    lookback_eligible_payment_total: null,
    underpayment_paid_on: null,
    underpayment_payment_reference: null,
    interest_free_exclusion_reason: null,
    qualifying_postmark_proof: null,
    has_statute_consent_agreement: false,
    consent_executed_on: null,
    consent_assessment_expires_on: null,
    consent_refund_expires_on: null,
    statute_extension_recoverable_cap: null,
    stored_statute_dates: {
      three_year_expires_on: '2030-04-15',
      two_year_payment_expires_on: null,
      refund_statute_expires_on: null,
      assessment_statute_expires_on: '2030-04-15',
    },
    statute_evaluation: statuteEvaluation(),
    schedule_b_mode: 'not_applicable_monthly',
    amended_schedule_b: { depositor_schedule: 'monthly' },
    part2_certifications: {},
    cawr_w2_certification: {
      line_3_certified: true,
      w2_status: 'w2_not_yet_filed',
      w2c_required: false,
      explanation: 'Current-year W-2s not yet filed.',
    },
    cawr_comparison: null,
    linked_w2c_batch_id: null,
    part4_explanation: 'Bonus wages omitted.',
    original_filing_record_id: null,
    amendment_filing_record_id: null,
    external_original_reference: { original_filed_on: '2026-10-30', original_form_variant: '941' },
    effective_original_form_variant: '941',
    statute_extension_authority: null,
    manual_cpa_review_reasons: ['IRC section 3509 reduced rates apply; route this correction to manual CPA review'],
    verified_applied_deltas: null,
    irs_disposition_metadata: {},
    irs_disposition_recorded_at: null,
    irs_disposition_recorded_by_name: null,
    prepared_by_name: 'Staff Preparer',
    reviewed_by_name: null,
    reviewed_at: null,
    readiness_blockers: [],
    warnings: [guidance],
    evidence: {
      external_original: { id: 900, title: 'Original Form 941 (replacement)', file_name: 'q3-941-v2.pdf', archived: false, created_at: null },
      statute_extension: null,
      history: [
        { field: 'external_original', previous_document_id: null, new_document_id: 899, linked_at: '2026-11-01T00:00:00Z', actor_name: 'Staff',
          previous_document: null, new_document: { id: 899, title: 'Original Form 941', file_name: 'q3-941.pdf', archived: false, created_at: null } },
        { field: 'external_original', previous_document_id: 899, new_document_id: 900, linked_at: '2026-11-02T00:00:00Z', actor_name: 'Staff',
          previous_document: { id: 899, title: 'Original Form 941', file_name: 'q3-941.pdf', archived: false, created_at: null },
          new_document: { id: 900, title: 'Original Form 941 (replacement)', file_name: 'q3-941-v2.pdf', archived: false, created_at: null } },
      ],
    },
    permissions: {
      can_edit: false,
      can_verify_baseline: false,
      can_review: false,
      can_mark_ready: false,
      can_void: false,
      can_record_disposition: true,
      can_attach_evidence: false,
    },
    ...overrides,
  };
}

describe('Form941xCorrections', () => {
  beforeEach(() => {
    companyState.activeCompanyId = 7;
    companyState.switchCompany.mockReset();
    apiMocks.list.mockResolvedValue({ data: [summary], meta });
    apiMocks.show.mockResolvedValue({ data: detail(), meta });
    apiMocks.preview.mockResolvedValue({
      data: {
        line_values: {
          line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '1100.00', previously_reported: '1000.00', difference: '100.00', tax_correction: '12.40' },
        },
        total_tax_correction: '12.40',
        errors: [],
        readiness_blockers: ['Verify Column 2 against the filed return before review.'],
        warnings: [guidance],
        cpa_review_reasons: [],
        statute_evaluation: statuteEvaluation(),
        process_bars: { overreported_adjustment: [], overreported_claim: [] },
        baseline_previously_reported: {},
        baseline_fingerprint: 'b'.repeat(64),
        baseline_verified: false,
      },
    });
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it('asks for a client before loading anything', () => {
    companyState.activeCompanyId = null;
    renderPage();
    expect(screen.getByText(/Choose a client/)).toBeTruthy();
    expect(apiMocks.list).not.toHaveBeenCalled();
  });

  it('lists corrections with quarter hold and CPA review flags, and keeps the Guam W-1 guidance inside the form', async () => {
    renderPage();

    expect(await screen.findByText('Q3 2026 · #1')).toBeTruthy();
    expect(screen.getByText('Holds quarter')).toBeTruthy();
    expect(screen.getByText('CPA review')).toBeTruthy();
    expect(screen.queryByTestId('guam-w1-guidance')).toBeNull();
    expect(screen.queryByTestId('read-only-banner')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Start a correction' }));
    expect(screen.getByTestId('guam-w1-guidance').textContent).toContain('Lines 6-7');
  });

  it('shows one message with the button in it when the client has no corrections', async () => {
    apiMocks.list.mockResolvedValue({ data: [], meta });
    renderPage();
    expect(await screen.findByRole('heading', { name: 'No corrections for this client yet' })).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'Start a correction' })).toHaveLength(1);
    expect(screen.queryByText(/Choose a correction/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Start a correction' }));
    expect(screen.getByRole('heading', { name: 'New correction' })).toBeTruthy();
  });

  it('shows a read-only banner and hides creation when the switch is off', async () => {
    apiMocks.list.mockResolvedValue({ data: [summary], meta: { ...meta, switch_on: false, can_write: false } });
    renderPage();

    expect(await screen.findByTestId('read-only-banner')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Start a correction/ })).toBeNull();
  });

  it('opens a filed correction with the CPA banner, no local void, IRS disposition controls, and replaced proof', async () => {
    renderPage();
    fireEvent.click(await screen.findByText('Q3 2026 · #1'));

    expect(await screen.findByTestId('cpa-review-banner')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Void draft/ })).toBeNull();
    expect(screen.getByText(/cannot be voided here/)).toBeTruthy();
    expect(screen.getByRole('form', { name: 'Record IRS disposition' })).toBeTruthy();

    const proof = screen.getByRole('region', { name: 'Proof documents' });
    expect(within(proof).getByText('Original Form 941 (replacement)')).toBeTruthy();
    expect(within(proof).getByText('Replaced proof (kept)')).toBeTruthy();
    expect(within(proof).getByText('Original Form 941')).toBeTruthy();
  });

  it('records a verified IRS disposition', async () => {
    apiMocks.recordDisposition.mockResolvedValue({ data: detail({ irs_disposition: 'denied', holds_quarter: false }) });
    renderPage();
    fireEvent.click(await screen.findByText('Q3 2026 · #1'));
    const form = await screen.findByRole('form', { name: 'Record IRS disposition' });

    fireEvent.change(within(form).getByLabelText('Outcome'), { target: { value: 'denied' } });
    fireEvent.change(within(form).getByLabelText('IRS notice, transcript, or proof reference'), { target: { value: 'Letter 105C' } });
    fireEvent.change(within(form).getByLabelText('IRS notice or transcript date'), { target: { value: '2026-11-20' } });
    fireEvent.click(within(form).getByRole('button', { name: 'Record outcome' }));

    await waitFor(() => expect(apiMocks.recordDisposition).toHaveBeenCalledWith(41, expect.objectContaining({
      irs_disposition: 'denied', lock_version: 3,
      irs_disposition_metadata: { reference: 'Letter 105C', note: undefined, notice_date: '2026-11-20' },
    })));
    expect(apiMocks.recordDisposition.mock.calls[0][1]).not.toHaveProperty('reference');
  });

  it('keeps Record outcome disabled until the reference and a date or verification note are entered', async () => {
    renderPage();
    fireEvent.click(await screen.findByText('Q3 2026 · #1'));
    const form = await screen.findByRole('form', { name: 'Record IRS disposition' });
    const submit = within(form).getByRole('button', { name: 'Record outcome' }) as HTMLButtonElement;

    expect(submit.disabled).toBe(true);
    expect(within(form).getByTestId('disposition-proof-needed').textContent).toContain('IRS notice, transcript, or letter reference');
    fireEvent.change(within(form).getByLabelText('IRS notice, transcript, or proof reference'), { target: { value: 'CP 2026-11' } });
    expect(submit.disabled).toBe(true);
    fireEvent.change(within(form).getByLabelText('How you verified it'), { target: { value: 'Checked the IRS account transcript.' } });
    expect(submit.disabled).toBe(false);

    fireEvent.change(within(form).getByLabelText('Outcome'), { target: { value: 'abandoned_unfiled' } });
    expect(submit.disabled).toBe(true);
    fireEvent.click(within(form).getByLabelText(/never filed, or MeF rejected/));
    expect(submit.disabled).toBe(false);
    fireEvent.click(submit);
    expect(apiMocks.recordDisposition).toHaveBeenCalledTimes(1);
  });

  it('creates a correction with live Column 3/4 totals, hiding Lines 6-7 until opted in', async () => {
    apiMocks.create.mockResolvedValue({ data: detail({ id: 42, status: 'draft' }) });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));

    expect(screen.queryByText(/Line 7:/)).toBeNull();
    expect(screen.queryByText(/Line 9:/)).toBeNull();
    fireEvent.click(screen.getByLabelText(/Include Lines 6–7/));
    expect(screen.getByText(/Line 7:/)).toBeTruthy();
    fireEvent.click(screen.getByLabelText(/Include Lines 6–7/));

    const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
    fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '1100' } });
    fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '1000' } });
    expect(within(line8).getByLabelText('Share split')).toBeTruthy();

    await waitFor(() => expect(screen.getByTestId('live-total').textContent).toBe('$12.40'));
    expect(screen.getByText('Verify Column 2 against the filed return before review.')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Create Form 941-X' }));
    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({
      process_type: 'underreported',
      includes_us_fit_withholding: false,
      line_values: { line_8_ss_wages: { corrected: '1100', previously_reported: '1000' } },
    })));
  });

  it('blocks saving a line with Column 1 but a blank Column 2 until 0.00 is entered explicitly', async () => {
    apiMocks.create.mockResolvedValue({ data: detail({ id: 42, status: 'draft' }) });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));

    const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
    fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '1100' } });
    const createButton = screen.getByRole('button', { name: 'Create Form 941-X' }) as HTMLButtonElement;
    expect(createButton.disabled).toBe(true);
    expect(within(line8).getByText(/or 0.00 if the filed return left this line blank/)).toBeTruthy();

    fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '0.00' } });
    expect(createButton.disabled).toBe(false);
    fireEvent.click(createButton);
    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({
      line_values: { line_8_ss_wages: { corrected: '1100', previously_reported: '0.00' } },
    })));
  });

  it('ignores a slow payroll suggestion that resolves after the quarter changed', async () => {
    let resolveSuggestion: (value: unknown) => void = () => {};
    apiMocks.suggestCorrected.mockReturnValue(new Promise(resolve => { resolveSuggestion = resolve; }));
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));

    fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '2' } });
    fireEvent.click(screen.getByRole('button', { name: /Suggest Column 1/ }));
    expect(apiMocks.suggestCorrected).toHaveBeenCalledWith(2026, 2);
    fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '3' } });

    resolveSuggestion({ data: { column: 'corrected', corrected: { line_8_ss_wages: '9999.00' }, note: 'Q2 suggestion.' } });
    await waitFor(() => expect(apiMocks.suggestCorrected).toHaveBeenCalledTimes(1));
    await new Promise(resolve => setTimeout(resolve, 0));

    const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
    expect((within(line8).getByLabelText('Column 1 · Corrected') as HTMLInputElement).value).toBe('');
    expect(screen.queryByText('Q2 suggestion.')).toBeNull();
  });

  it('links an accepted in-app Form 941 original for the chosen quarter', async () => {
    apiMocks.create.mockResolvedValue({ data: detail({ id: 42, status: 'draft' }) });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));

    fireEvent.click(screen.getByLabelText('Filed in this app'));
    const select = screen.getByLabelText('Accepted Form 941 original') as HTMLSelectElement;
    expect(Array.from(select.options).map(option => option.textContent)).toEqual([
      'Choose the accepted original', 'Form 941 Q3 2026 · MEF-Q3 (accepted)',
    ]);
    expect(select.value).toBe('501');
    fireEvent.change(select, { target: { value: '501' } });
    const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
    fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '1100' } });
    fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '1000' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create Form 941-X' }));

    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({ original_filing_record_id: 501 })));
  });

  it('switches a draft from the external original to the in-app original', async () => {
    const draft = detail({ status: 'draft', permissions: { ...detail().permissions, can_edit: true, can_attach_evidence: true } });
    apiMocks.show.mockResolvedValue({ data: draft, meta });
    apiMocks.update.mockResolvedValue({ data: detail({ status: 'draft', original_filing_record_id: 501 }) });
    renderPage();
    fireEvent.click(await screen.findByText('Q3 2026 · #1'));
    fireEvent.click(await screen.findByRole('button', { name: 'Edit' }));

    expect((screen.getByLabelText('External prior provider') as HTMLInputElement).checked).toBe(true);
    fireEvent.click(screen.getByLabelText('Filed in this app'));
    fireEvent.change(screen.getByLabelText('Accepted Form 941 original'), { target: { value: '501' } });
    expect(screen.getByTestId('switch-original-notice').textContent).toContain('stays retained');
    fireEvent.click(screen.getByRole('button', { name: 'Save changes' }));

    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledWith(41, expect.objectContaining({
      original_filing_record_id: 501, lock_version: 3,
    })));
  });

  it('sends the loaded lock_version with proof uploads and reloads on a 409 conflict', async () => {
    const draft = detail({ status: 'draft', permissions: { ...detail().permissions, can_attach_evidence: true } });
    apiMocks.show.mockResolvedValue({ data: draft, meta });
    apiMocks.attachEvidence.mockRejectedValue(Object.assign(new Error('Conflict'), { status: 409 }));
    renderPage();
    fireEvent.click(await screen.findByText('Q3 2026 · #1'));

    const proof = await screen.findByRole('region', { name: 'Proof documents' });
    const file = new File(['proof'], 'extension.pdf', { type: 'application/pdf' });
    fireEvent.change(within(proof).getByLabelText('Upload file'), { target: { files: [file] } });
    fireEvent.click(within(proof).getByRole('button', { name: 'Attach proof' }));

    await waitFor(() => expect(apiMocks.attachEvidence).toHaveBeenCalledWith(41, 'statute_extension', file, 3, expect.anything()));
    expect(await screen.findByText(/Someone else changed this Form 941-X/)).toBeTruthy();
    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledTimes(2));
  });

  it('offers unpaid abatement only on the Claim process', async () => {
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));

    fireEvent.change(screen.getByLabelText('Process'), { target: { value: 'overreported_adjustment' } });
    const recoveryOptions = () => Array.from((screen.getByLabelText('Recovery') as HTMLSelectElement).options).map(option => option.value);
    expect(recoveryOptions()).not.toContain('unpaid_abatement');
    fireEvent.change(screen.getByLabelText('Process'), { target: { value: 'overreported_claim' } });
    expect(recoveryOptions()).toContain('unpaid_abatement');
    expect(screen.getByTestId('claim-guidance').textContent).toContain('Line 27 must be negative');
  });

  it('fills only Column 1 from the payroll suggestion', async () => {
    apiMocks.suggestCorrected.mockResolvedValue({
      data: { column: 'corrected', corrected: { line_8_ss_wages: '2500.00' }, note: 'Suggested for Column 1 (Corrected) only.' },
    });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));
    fireEvent.click(screen.getByRole('button', { name: /Suggest Column 1/ }));

    const line8 = (await screen.findByText(/Line 8:/)).closest('fieldset')!;
    await waitFor(() => expect((within(line8).getByLabelText('Column 1 · Corrected') as HTMLInputElement).value).toBe('2500.00'));
    expect((within(line8).getByLabelText('Column 2 · Previously reported') as HTMLInputElement).value).toBe('');
    expect(screen.getByText(/Column 1 \(Corrected\) only/)).toBeTruthy();
  });

  describe('review fixes', () => {
    const draftPermissions = { ...detail().permissions, can_edit: true, can_verify_baseline: true, can_attach_evidence: true };

    function previewWith(overrides: Record<string, unknown>) {
      apiMocks.preview.mockResolvedValue({
        data: {
          line_values: {
            line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '1100.00', previously_reported: '1000.00', difference: '100.00', tax_correction: '12.40' },
          },
          total_tax_correction: '12.40',
          errors: [],
          readiness_blockers: [],
          warnings: [guidance],
          cpa_review_reasons: [],
          statute_evaluation: statuteEvaluation(),
          process_bars: { overreported_adjustment: [], overreported_claim: [] },
          baseline_previously_reported: {},
          baseline_fingerprint: 'b'.repeat(64),
          baseline_verified: false,
          ...overrides,
        },
      });
    }

    async function openEditor() {
      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));
    }

    it('disables a barred Adjustment and blocks Save with the bar message', async () => {
      const bar = 'A Claim was already filed for this same overpayment, so the Adjustment process is not available.';
      previewWith({ process_bars: { overreported_adjustment: [bar], overreported_claim: [] }, errors: [bar] });
      await openEditor();

      const process = screen.getByLabelText('Process') as HTMLSelectElement;
      await waitFor(() => expect((process.querySelector('option[value="overreported_adjustment"]') as HTMLOptionElement).disabled).toBe(true));
      expect((process.querySelector('option[value="overreported_claim"]') as HTMLOptionElement).disabled).toBe(false);

      fireEvent.change(process, { target: { value: 'overreported_adjustment' } });
      expect((await screen.findByTestId('process-bar')).textContent).toContain('Claim was already filed');
      expect((screen.getByRole('button', { name: 'Create Form 941-X' }) as HTMLButtonElement).disabled).toBe(true);
    });

    it('disables a Claim for actually-withheld tax and blocks Save with the Part 1 Line 2 message', async () => {
      const bar = 'Line 13: a Claim (Part 1 Line 2) cannot recover Additional Medicare Tax actually withheld from employees.';
      previewWith({ process_bars: { overreported_adjustment: [], overreported_claim: [bar] } });
      await openEditor();

      const process = screen.getByLabelText('Process') as HTMLSelectElement;
      await waitFor(() => expect((process.querySelector('option[value="overreported_claim"]') as HTMLOptionElement).disabled).toBe(true));
      fireEvent.change(process, { target: { value: 'overreported_claim' } });
      expect((await screen.findByTestId('process-bar')).textContent).toContain('Part 1 Line 2');
      expect((screen.getByRole('button', { name: 'Create Form 941-X' }) as HTMLButtonElement).disabled).toBe(true);
    });

    it('clears unedited suggested Column 1 amounts when the period changes and keeps staff edits', async () => {
      apiMocks.suggestCorrected.mockResolvedValue({
        data: { column: 'corrected', corrected: { line_8_ss_wages: '2500.00', line_12_medicare_wages_tips: '2600.00' }, note: 'Suggested.' },
      });
      await openEditor();
      fireEvent.click(screen.getByRole('button', { name: /Suggest Column 1/ }));

      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      const line12 = screen.getByText(/Line 12:/).closest('fieldset')!;
      const corrected = (fieldset: HTMLElement) => within(fieldset).getByLabelText('Column 1 · Corrected') as HTMLInputElement;
      await waitFor(() => expect(corrected(line8).value).toBe('2500.00'));
      fireEvent.change(corrected(line12), { target: { value: '3000.00' } });

      fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '2' } });
      expect(corrected(line8).value).toBe('');
      expect(corrected(line12).value).toBe('3000.00');
    });

    it('keeps an action rejection visible after the detail reloads', async () => {
      apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', permissions: draftPermissions }), meta });
      apiMocks.verifyBaseline.mockRejectedValue(new Error('Line 8: the IRS-allowed delta must move in the same direction as Column 3.'));
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));
      fireEvent.click(await screen.findByRole('button', { name: 'Verify Column 2' }));

      await waitFor(() => expect(apiMocks.show).toHaveBeenCalledTimes(2));
      await new Promise(resolve => setTimeout(resolve, 0));
      expect(screen.getByTestId('action-error').textContent).toContain('same direction as Column 3');
    });

    it('verifies Column 2 against the loaded baseline fingerprint', async () => {
      apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', permissions: draftPermissions }), meta });
      apiMocks.verifyBaseline.mockResolvedValue({ data: detail({ status: 'draft' }) });
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));
      fireEvent.click(await screen.findByRole('button', { name: 'Verify Column 2' }));

      await waitFor(() => expect(apiMocks.verifyBaseline).toHaveBeenCalledWith(41, 3, 'f'.repeat(64)));
    });

    it('refreshes proof fields from the latest version after a 409 reload', async () => {
      const first = detail({ status: 'draft', permissions: draftPermissions,
        external_original_reference: { original_filed_on: '2026-10-30', original_form_variant: '941', confirmation_number: 'IRS-1' } });
      const latest = detail({ status: 'draft', lock_version: 4, permissions: draftPermissions,
        external_original_reference: { original_filed_on: '2026-10-31', original_form_variant: '941', confirmation_number: 'IRS-2' } });
      apiMocks.show.mockResolvedValueOnce({ data: first, meta }).mockResolvedValue({ data: latest, meta });
      apiMocks.attachEvidence.mockRejectedValue(Object.assign(new Error('Conflict'), { status: 409 }));
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const proof = await screen.findByRole('region', { name: 'Proof documents' });
      expect((within(proof).getByLabelText('Confirmation number') as HTMLInputElement).value).toBe('IRS-1');
      const file = new File(['proof'], 'original.pdf', { type: 'application/pdf' });
      fireEvent.change(within(proof).getByLabelText('Replace file'), { target: { files: [file] } });
      fireEvent.click(within(proof).getByRole('button', { name: 'Replace proof' }));

      await waitFor(() => expect((within(screen.getByRole('region', { name: 'Proof documents' })).getByLabelText('Confirmation number') as HTMLInputElement).value).toBe('IRS-2'));
      expect(screen.getByText(/Someone else changed this Form 941-X/)).toBeTruthy();
    });

    it('caps the IRS notice date at today in Guam, not UTC', async () => {
      vi.useFakeTimers({ toFake: ['Date'] });
      vi.setSystemTime(new Date('2026-12-06T15:30:00Z')); // 2026-12-07 01:30 ChST
      try {
        renderPage();
        fireEvent.click(await screen.findByText('Q3 2026 · #1'));
        const form = await screen.findByRole('form', { name: 'Record IRS disposition' });
        expect((within(form).getByLabelText('IRS notice or transcript date') as HTMLInputElement).max).toBe('2026-12-07');
      } finally {
        vi.useRealTimers();
      }
    });

    it('offers only Both shares for an underreported increase', async () => {
      await openEditor();
      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '1100' } });
      fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '1000' } });

      expect(await within(line8).findByTestId('share-split-increase')).toBeTruthy();
      const split = within(line8).getByLabelText('Share split') as HTMLSelectElement;
      expect((split.querySelector('option[value="employer_only"]') as HTMLOptionElement).disabled).toBe(true);
      expect((split.querySelector('option[value="mixed"]') as HTMLOptionElement).disabled).toBe(true);
    });

    it('keeps Employer only and Mixed for an overreported decrease', async () => {
      previewWith({
        line_values: {
          line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '900.00', previously_reported: '1000.00', difference: '-100.00', tax_correction: '-12.40' },
        },
        total_tax_correction: '-12.40',
      });
      await openEditor();
      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '900' } });
      await waitFor(() => expect(apiMocks.preview).toHaveBeenCalled());
      await new Promise(resolve => setTimeout(resolve, 0));

      expect(within(line8).queryByTestId('share-split-increase')).toBeNull();
      const split = within(line8).getByLabelText('Share split') as HTMLSelectElement;
      expect((split.querySelector('option[value="employer_only"]') as HTMLOptionElement).disabled).toBe(false);
    });

    it('turns off the Lines 6-7 opt-in for a Q4 2023 Form 941-SS original, own or inherited', async () => {
      for (const ownReference of [{ original_filed_on: '2024-01-30', original_form_variant: '941_ss' }, null]) {
        apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', tax_year: 2023, quarter: 4, permissions: draftPermissions,
          external_original_reference: ownReference, effective_original_form_variant: '941_ss' }), meta });
        renderPage();
        fireEvent.click(await screen.findByText('Q3 2026 · #1'));
        fireEvent.click(await screen.findByRole('button', { name: 'Edit' }));

        expect((screen.getByLabelText(/Include Lines 6–7/) as HTMLInputElement).disabled).toBe(true);
        expect(screen.getByText('Lines 6–7 do not apply to a Form 941-SS original.')).toBeTruthy();
        cleanup();
      }
    });

    it('enables the Lines 6-7 opt-in once staff pick an in-app Form 941 over an inherited Form 941-SS source', async () => {
      const q4Original = { id: 503, tax_year: 2023, quarter: 4, status: 'accepted', confirmation_number: 'MEF-Q4', submitted_at: '2024-01-30T00:00:00Z' };
      apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', tax_year: 2023, quarter: 4, permissions: draftPermissions,
        external_original_reference: null, effective_original_form_variant: '941_ss' }),
        meta: { ...meta, original_filing_records: [...meta.original_filing_records, q4Original] } });
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));
      fireEvent.click(await screen.findByRole('button', { name: 'Edit' }));

      const optIn = screen.getByLabelText(/Include Lines 6–7/) as HTMLInputElement;
      expect(optIn.disabled).toBe(true);
      fireEvent.click(screen.getByLabelText('Filed in this app'));
      fireEvent.change(screen.getByLabelText('Accepted Form 941 original'), { target: { value: '503' } });

      expect(optIn.disabled).toBe(false);
      expect(screen.queryByText('Lines 6–7 do not apply to a Form 941-SS original.')).toBeNull();
    });

    it('offers Form 941-SS as the original form only for 2023 and earlier quarters', async () => {
      for (const [taxYear, offered] of [[2026, false], [2023, true]] as const) {
        apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', tax_year: taxYear, permissions: draftPermissions }), meta });
        renderPage();
        fireEvent.click(await screen.findByText('Q3 2026 · #1'));
        const originalForm = await screen.findByLabelText('Original form') as HTMLSelectElement;
        expect(!!originalForm.querySelector('option[value="941_ss"]')).toBe(offered);
        cleanup();
      }
    });

    it('shows no recovery choice for a $0.00 Adjustment and saves it without one', async () => {
      apiMocks.create.mockResolvedValue({ data: detail({ id: 42, status: 'draft' }) });
      previewWith({
        line_values: {
          line_13_additional_medicare_wages: { line_number: 13, label: 'Wages and tips subject to Additional Medicare Tax', corrected: '20000.00', previously_reported: '21000.00', difference: '-1000.00', tax_correction: '0.00' },
        },
        total_tax_correction: '0.00',
      });
      await openEditor();
      fireEvent.change(screen.getByLabelText('Process'), { target: { value: 'overreported_adjustment' } });
      const line13 = screen.getByText(/Line 13:/).closest('fieldset')!;
      fireEvent.change(within(line13).getByLabelText('Column 1 · Corrected'), { target: { value: '20000' } });
      fireEvent.change(within(line13).getByLabelText('Column 2 · Previously reported'), { target: { value: '21000' } });

      const recovery = await screen.findByTestId('recovery-not-applicable') as HTMLSelectElement;
      expect(recovery.disabled).toBe(true);
      expect(recovery.textContent).toContain('Not applicable ($0.00 tax correction)');
      fireEvent.click(screen.getByRole('button', { name: 'Create Form 941-X' }));
      await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({ overreporting_recovery_kind: '' })));
    });

    it('previews edits with the correction id and locks Column 2 only where the baseline governs', async () => {
      apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', permissions: draftPermissions,
        line_values: {
          line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '11000.00', previously_reported: '10000.00', difference: '1000.00', tax_correction: '124.00' },
          line_12_medicare_wages_tips: { line_number: 12, label: 'Taxable Medicare wages and tips', corrected: '11000.00', previously_reported: '12000.00', difference: '-1000.00', tax_correction: '-29.00' },
        } }), meta });
      previewWith({ baseline_previously_reported: { line_8_ss_wages: '10000.00' }, baseline_verified: true });
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));
      fireEvent.click(await screen.findByRole('button', { name: 'Edit' }));

      await waitFor(() => expect(apiMocks.preview).toHaveBeenCalledWith(expect.anything(), expect.anything(), 41));
      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      const line12 = screen.getByText(/Line 12:/).closest('fieldset')!;
      await waitFor(() => expect((within(line8).getByLabelText('Column 2 · Previously reported') as HTMLInputElement).disabled).toBe(true));
      expect((within(line12).getByLabelText('Column 2 · Previously reported') as HTMLInputElement).disabled).toBe(false);
    });

    const settledSiblingBaseline = {
      ...detail().baseline,
      verified: false,
      pending_verification_lines: { line_8_ss_wages: '11000.00' },
      stored_column2_differs_from_live_baseline: true,
      fingerprint: 'c'.repeat(64),
    };

    it('shows the live Column 2 that Verify Column 2 will freeze when a sibling settled before the detail loaded', async () => {
      apiMocks.show.mockResolvedValue({ data: detail({ status: 'draft', permissions: draftPermissions, baseline: settledSiblingBaseline }), meta });
      apiMocks.verifyBaseline.mockResolvedValue({ data: detail({ status: 'draft' }) });
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const callout = await screen.findByTestId('column2-changed');
      expect(callout.textContent).toContain('Line 8: $11,000.00 (was $10,000.00)');
      const cell = screen.getByTestId('column2-line_8_ss_wages');
      expect(cell.textContent).toContain('$11,000.00');
      expect(cell.textContent).toContain('saved $10,000.00');

      fireEvent.click(screen.getByRole('button', { name: 'Verify Column 2' }));
      await waitFor(() => expect(apiMocks.verifyBaseline).toHaveBeenCalledWith(41, 3, 'c'.repeat(64)));
    });

    it('shows the updated live Column 2 after a 409 reload on Verify Column 2', async () => {
      const loaded = detail({ status: 'draft', permissions: draftPermissions,
        baseline: { ...detail().baseline, verified: false, pending_verification_lines: { line_8_ss_wages: '10000.00' } } });
      const reloaded = detail({ status: 'draft', lock_version: 4, permissions: draftPermissions, baseline: settledSiblingBaseline });
      apiMocks.show.mockResolvedValueOnce({ data: loaded, meta }).mockResolvedValue({ data: reloaded, meta });
      apiMocks.verifyBaseline.mockRejectedValue(Object.assign(new Error(
        "The quarter's Column 2 baseline changed after you loaded this Form 941-X. Reload it, check Column 2, then verify again.",
      ), { status: 409 }));
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      expect(await screen.findByTestId('column2-line_8_ss_wages')).toBeTruthy();
      expect(screen.queryByTestId('column2-changed')).toBeNull();
      expect(screen.getByTestId('column2-line_8_ss_wages').textContent).toBe('$10,000.00');
      fireEvent.click(screen.getByRole('button', { name: 'Verify Column 2' }));

      expect(await screen.findByTestId('column2-changed')).toBeTruthy();
      expect(apiMocks.verifyBaseline).toHaveBeenCalledWith(41, 3, 'f'.repeat(64));
      expect(screen.getByTestId('column2-line_8_ss_wages').textContent).toContain('$11,000.00');
      expect(screen.getByTestId('action-error').textContent).toContain('baseline changed');
    });

    it('requires the employer share to cover the whole decrease on a mixed split', async () => {
      previewWith({
        line_values: {
          line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '900.00', previously_reported: '1000.00', difference: '-100.00', tax_correction: '0.00' },
        },
        total_tax_correction: '0.00',
      });
      await openEditor();
      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '900' } });
      fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '1000' } });
      await waitFor(() => expect(apiMocks.preview).toHaveBeenCalled());
      await new Promise(resolve => setTimeout(resolve, 0));
      fireEvent.change(within(line8).getByLabelText('Share split'), { target: { value: 'mixed' } });
      fireEvent.change(within(line8).getByLabelText('Employee-share wage change'), { target: { value: '-100' } });
      fireEvent.change(within(line8).getByLabelText('Employer-share wage change'), { target: { value: '0' } });

      const createButton = screen.getByRole('button', { name: 'Create Form 941-X' }) as HTMLButtonElement;
      await waitFor(() => expect(within(line8).getByText(/Must equal Column 3 \(-\$100.00\)/)).toBeTruthy());
      expect(createButton.disabled).toBe(true);

      fireEvent.change(within(line8).getByLabelText('Employee-share wage change'), { target: { value: '-150' } });
      fireEvent.change(within(line8).getByLabelText('Employer-share wage change'), { target: { value: '-100' } });
      expect(within(line8).getByText('Must be between -$100.00 and $0.00.')).toBeTruthy();
      expect(createButton.disabled).toBe(true);

      fireEvent.change(within(line8).getByLabelText('Employee-share wage change'), { target: { value: '-40' } });
      expect(within(line8).queryByText(/Must equal Column 3/)).toBeNull();
      expect(within(line8).queryByText(/Must be between/)).toBeNull();
      expect(createButton.disabled).toBe(false);
    });

    it('blocks saving a line with Column 2 but a blank Column 1, including after a period switch clears a suggestion', async () => {
      apiMocks.suggestCorrected.mockResolvedValue({
        data: { column: 'corrected', corrected: { line_8_ss_wages: '876.00' }, note: 'Suggested.' },
      });
      await openEditor();
      fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '2' } });
      fireEvent.click(screen.getByRole('button', { name: /Suggest Column 1/ }));

      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      const corrected = within(line8).getByLabelText('Column 1 · Corrected') as HTMLInputElement;
      await waitFor(() => expect(corrected.value).toBe('876.00'));
      fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '1000' } });
      const createButton = screen.getByRole('button', { name: 'Create Form 941-X' }) as HTMLButtonElement;
      expect(createButton.disabled).toBe(false);

      fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '3' } });
      expect(corrected.value).toBe('');
      expect(createButton.disabled).toBe(true);
      expect(within(line8).getByText('Enter the corrected amount, or 0.00 if it is zero.')).toBeTruthy();

      fireEvent.change(corrected, { target: { value: '0.00' } });
      expect(createButton.disabled).toBe(false);
    });

    it('shows Lines 9-10 only from Q2 2020 through 2023', async () => {
      await openEditor();
      fireEvent.change(screen.getByLabelText('Tax year'), { target: { value: '2020' } });
      fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '1' } });
      expect(screen.queryByText(/Line 9:/)).toBeNull();
      fireEvent.change(screen.getByLabelText('Quarter'), { target: { value: '2' } });
      expect(screen.getByText(/Line 9:/)).toBeTruthy();
      fireEvent.change(screen.getByLabelText('Tax year'), { target: { value: '2019' } });
      expect(screen.queryByText(/Line 9:/)).toBeNull();
    });
  });

  it('auto-selects a correction from ?correction_id, switches company when ?company_id differs, and shows clickable linked agency notices even when switch is off', async () => {
    const readOnlyMeta: Form941xMeta = { ...meta, switch_on: false, can_write: false, can_mark_ready: false };
    apiMocks.list.mockResolvedValue({ data: [summary], meta: readOnlyMeta });
    apiMocks.show.mockResolvedValue({
      data: detail({
        linked_agency_notices: [
          { id: 108, agency: 'irs', agency_label: 'IRS', notice_code: 'CP161', title: 'Form 941 Q3 deposit mismatch', status: 'open', response_due_on: '2026-12-20' },
        ],
      }),
      meta: readOnlyMeta,
    });

    renderPage(['/app/form-941x?correction_id=41&company_id=7']);

    expect(await screen.findByTestId('read-only-banner')).toBeTruthy();
    const linksBox = await screen.findByTestId('form-941x-linked-agency-notices');
    const noticeLink = within(linksBox).getByRole('link', { name: /IRS CP161 — Form 941 Q3 deposit mismatch/ }) as HTMLAnchorElement;
    expect(noticeLink.getAttribute('href')).toBe('/app/agency-notices?notice_id=108');

    cleanup();
    renderPage(['/app/form-941x?correction_id=41&company_id=20']);
    await waitFor(() => expect(companyState.switchCompany).toHaveBeenCalledWith(20));
  });

  it('clears ?company_id and ?correction_id after applying deep link so switching to another company does not bounce back', async () => {
    const view = render(
      <MemoryRouter initialEntries={['/app/form-941x?correction_id=41&company_id=20']}>
        <Form941xCorrections />
      </MemoryRouter>,
    );

    await waitFor(() => expect(companyState.switchCompany).toHaveBeenCalledTimes(1));
    expect(companyState.switchCompany).toHaveBeenCalledWith(20);

    // Complete the switch to company 20 (the deep-linked company)
    companyState.activeCompanyId = 20;
    view.rerender(
      <MemoryRouter initialEntries={['/app/form-941x?correction_id=41&company_id=20']}>
        <Form941xCorrections />
      </MemoryRouter>,
    );

    await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(41, expect.anything()));
    expect(companyState.switchCompany).toHaveBeenCalledTimes(1);

    // User manually switches to company 7 via the company switcher — must stay on 7 and not bounce back to 20
    const listCallsBeforeSwitch = apiMocks.list.mock.calls.length;
    companyState.activeCompanyId = 7;
    view.rerender(
      <MemoryRouter initialEntries={['/app/form-941x?correction_id=41&company_id=20']}>
        <Form941xCorrections />
      </MemoryRouter>,
    );

    await waitFor(() => expect(apiMocks.list.mock.calls.length).toBeGreaterThan(listCallsBeforeSwitch));
    expect(companyState.switchCompany).toHaveBeenCalledTimes(1);
    expect(companyState.activeCompanyId).toBe(7);
  });

  describe('statutory deadlines, refundable cap & interest-free UI', () => {
    const draftPermissions = { ...detail().permissions, can_edit: true, can_verify_baseline: true, can_attach_evidence: true };

    it('renders J1.2(a) 90-day Adjustment block, Claim requirement, and Rev. Rul. 66-118 refundable cap on detail', async () => {
      const claimDetail = detail({
        status: 'draft',
        tax_year: 2022,
        quarter: 4,
        process_type: 'overreported_claim',
        amendment_track: 'claim',
        overreporting_recovery_kind: 'paid_refund_or_credit',
        overpayment_paid_on: '2025-01-24',
        lookback_eligible_payment_total: '124.00',
        total_tax_correction: '-124.00',
        manual_cpa_review_required: false,
        manual_cpa_review_reasons: [],
        statute_evaluation: statuteEvaluation({
          effective_filing_date: '2026-12-10',
          filing_date_basis: 'current_chst_date',
          deemed_filing_date: '2023-04-15',
          original_filed_on: '2024-01-24',
          three_year_expires_on: '2027-01-25',
          two_year_payment_expires_on: '2027-01-25',
          refund_statute_expires_on: '2027-01-25',
          assessment_statute_expires_on: '2027-01-25',
          remaining_refund_days: 46,
          paid_recovery: true,
          adjustment_blocked_90_day: true,
          refund_statute_expired: false,
          governing_cap_basis: 'section_6511b2_three_year_lookback',
          lookback_start_date: '2023-12-10',
          holiday_lookback_applied: true,
          requested_refund: '124.00',
          recoverable_cap: '124.00',
          cap_exceeded: false,
          interest_free_checks: [],
          adjustment_blocking_reasons: [
            'Only 46 days remain before the controlling refund statute expires on 2027-01-25. 26 CFR 31.6413(a)-2(d)(2) bars an Adjustment within 90 days of that date; file an overreported Claim instead.',
          ],
        }),
      });
      apiMocks.show.mockResolvedValue({ data: claimDetail, meta });

      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const panel = await screen.findByTestId('statute-evaluation-panel');
      expect(within(panel).getByText('90-day Adjustment block · Claim required')).toBeTruthy();
      expect(within(panel).getByTestId('controlling-refund-expiry').textContent).toBe('2027-01-25');
      expect(within(panel).getByTestId('remaining-refund-days').textContent).toContain('46 days remaining');
      expect(within(panel).getByTestId('recoverable-cap-amount').textContent).toContain('$124.00');
      expect(within(panel).getByText('Rev. Rul. 66-118 holiday lookback')).toBeTruthy();
      expect(within(panel).getByTestId('rev-rul-66-118-note').textContent).toContain('Rev. Rul. 66-118');
      expect(within(panel).getByTestId('adjustment-block-reasons').textContent).toContain('Only 46 days remain');
    });

    it('submits §6511(c) consent inputs and §7502 postmark proof from the editor', async () => {
      apiMocks.create.mockResolvedValue({ data: detail({ id: 42, status: 'draft' }) });
      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));

      fireEvent.change(screen.getByLabelText('Process'), { target: { value: 'overreported_claim' } });
      fireEvent.change(screen.getByLabelText('Recovery'), { target: { value: 'paid_refund_or_credit' } });
      fireEvent.change(screen.getByLabelText('Expected filing date'), { target: { value: '2026-12-20' } });
      fireEvent.change(screen.getByLabelText('Overpaid tax payment date'), { target: { value: '2025-01-24' } });
      fireEvent.change(screen.getByLabelText('Lookback-eligible payment total'), { target: { value: '124.00' } });

      fireEvent.click(screen.getByLabelText(/Timeliness relies on mailing or submission date/));
      fireEvent.change(screen.getByLabelText('Section 7502 proof type'), { target: { value: 'certified_registered_mail' } });
      fireEvent.change(screen.getByLabelText('Postmark or submission date'), { target: { value: '2026-12-06' } });
      fireEvent.change(screen.getByLabelText('Carrier or channel'), { target: { value: 'USPS Certified Mail' } });
      fireEvent.change(screen.getByLabelText('Tracking or receipt reference'), { target: { value: 'TRACK-0001' } });
      fireEvent.click(screen.getByLabelText(/Non-standard or disputed postmark/));

      fireEvent.click(screen.getByLabelText(/Signed §6511\(c\) consent agreement extends the statute/));
      fireEvent.change(screen.getByLabelText('Consent execution date'), { target: { value: '2026-11-01' } });
      fireEvent.change(screen.getByLabelText('Agreed assessment expiration'), { target: { value: '2031-04-15' } });
      fireEvent.change(screen.getByLabelText('Consent refund claim expiration'), { target: { value: '2031-10-15' } });
      fireEvent.change(screen.getByLabelText('Extension authority'), { target: { value: 'Signed Form SS-10 consent' } });
      fireEvent.change(screen.getByLabelText('Verified recoverable cap under consent'), { target: { value: '300.00' } });
      expect(screen.getByTestId('consent-proof-status').textContent).toContain('Attach or link the signed consent agreement');

      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '9000' } });
      fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '10000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Create Form 941-X' }));

      await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({
        expected_filing_date: '2026-12-20',
        overpayment_paid_on: '2025-01-24',
        lookback_eligible_payment_total: '124.00',
        has_statute_consent_agreement: true,
        consent_executed_on: '2026-11-01',
        consent_assessment_expires_on: '2031-04-15',
        consent_refund_expires_on: '2031-10-15',
        statute_extension_authority: 'Signed Form SS-10 consent',
        statute_extension_recoverable_cap: '300.00',
        qualifying_postmark_proof: {
          relies_on_section_7502: true,
          proof_type: 'certified_registered_mail',
          postmark_date: '2026-12-06',
          carrier_or_channel: 'USPS Certified Mail',
          tracking_or_receipt_reference: 'TRACK-0001',
          non_standard_postmark_dispute: true,
        },
      })));
    });

    it('links an existing client document ID for statute extension proof', async () => {
      const draft = detail({ status: 'draft', permissions: draftPermissions });
      apiMocks.show.mockResolvedValue({ data: draft, meta });
      apiMocks.attachEvidence.mockResolvedValue({ data: draft });
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const proof = await screen.findByRole('region', { name: 'Proof documents' });
      fireEvent.click(within(proof).getByLabelText('Link existing document ID'));
      fireEvent.change(within(proof).getByLabelText('Extension authority'), { target: { value: 'Signed Form SS-10' } });
      fireEvent.change(within(proof).getByLabelText('Existing client document ID'), { target: { value: '777' } });
      fireEvent.click(within(proof).getByRole('button', { name: 'Link proof' }));

      await waitFor(() => expect(apiMocks.attachEvidence).toHaveBeenCalledWith(41, 'statute_extension', null, 3, {
        clientDocumentId: 777,
        statuteExtensionAuthority: 'Signed Form SS-10',
      }));
    });

    it('clears a selected statute-extension file when switching upload → link → upload', async () => {
      const draft = detail({ status: 'draft', permissions: draftPermissions });
      apiMocks.show.mockResolvedValue({ data: draft, meta });
      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const proof = await screen.findByRole('region', { name: 'Proof documents' });
      const file = new File(['proof'], 'extension.pdf', { type: 'application/pdf' });
      fireEvent.change(within(proof).getByLabelText('Upload file'), { target: { files: [file] } });
      expect((within(proof).getByRole('button', { name: 'Attach proof' }) as HTMLButtonElement).disabled).toBe(false);

      fireEvent.click(within(proof).getByLabelText('Link existing document ID'));
      expect((within(proof).getByRole('button', { name: 'Link proof' }) as HTMLButtonElement).disabled).toBe(true);

      fireEvent.click(within(proof).getByLabelText('Upload new file'));
      expect((within(proof).getByRole('button', { name: 'Attach proof' }) as HTMLButtonElement).disabled).toBe(true);
    });

    it('clearly marks recoverable cap as unverified when lookback total is omitted on paid-tax recovery', async () => {
      const unverifiedClaim = detail({
        status: 'draft',
        process_type: 'overreported_claim',
        amendment_track: 'claim',
        overreporting_recovery_kind: 'paid_refund_or_credit',
        overpayment_paid_on: '2026-10-15',
        lookback_eligible_payment_total: null,
        total_tax_correction: '-124.00',
        statute_evaluation: statuteEvaluation({
          paid_recovery: true,
          refund_statute_expires_on: '2030-04-15',
          remaining_refund_days: 1226,
          adjustment_blocked_90_day: false,
          refund_statute_expired: false,
          governing_cap_basis: 'section_6511b2_three_year_lookback',
          lookback_start_date: '2023-12-06',
          requested_refund: '124.00',
          recoverable_cap: null,
          cap_exceeded: false,
          interest_free_checks: [],
        }),
      });
      apiMocks.show.mockResolvedValue({ data: unverifiedClaim, meta });

      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const panel = await screen.findByTestId('statute-evaluation-panel');
      expect(within(panel).getByTestId('recoverable-cap-amount').textContent).toContain('Unverified (required)');
      expect(within(panel).getByTestId('recoverable-cap-amount').textContent).toContain('requested $124.00');
      expect(within(panel).getByTestId('cap-unverified-note').textContent).toContain('verified lookback-eligible tax payment total');
    });

    it('displays the 4-part interest-free underreporting checklist and submits underpayment payment fields', async () => {
      const underreportedDetail = detail({
        status: 'draft',
        process_type: 'underreported',
        discovery_date: '2026-11-20',
        underpayment_paid_on: '2026-12-05',
        underpayment_payment_reference: 'EFTPS-9001',
        interest_free_exclusion_reason: 'irs_examination',
        statute_evaluation: statuteEvaluation({
          discovery_due_date: '2027-02-01',
          timely_by_discovery_due_date: true,
          interest_free_eligible: false,
          manual_cpa_review_required: true,
          manual_cpa_review_reasons: ['Interest-free treatment is excluded (Issue raised in an IRS examination of a prior return period); route to manual CPA review.'],
          interest_free_checks: [
            { key: 'open_assessment_period', status: 'pass', message: 'The assessment period is open through 2030-04-15.' },
            { key: 'timely_by_discovery_due_date', status: 'pass', message: 'Filed by the discovery due date 2027-02-01.' },
            { key: 'full_payment_by_filing', status: 'pass', message: 'Paid in full on 2026-12-05, by the filing date.' },
            { key: 'no_statutory_exclusion', status: 'fail', message: 'Excluded: Issue raised in an IRS examination of a prior return period.' },
          ],
        }),
      });
      apiMocks.show.mockResolvedValue({ data: underreportedDetail, meta });

      renderPage();
      fireEvent.click(await screen.findByText('Q3 2026 · #1'));

      const panel = await screen.findByTestId('statute-evaluation-panel');
      expect(within(panel).getByText('Not interest-free')).toBeTruthy();
      const checklist = within(panel).getByTestId('interest-free-checklist');
      expect(checklist.textContent).toContain('2027-02-01');
      expect(checklist.textContent).toContain('Open assessment period');
      expect(checklist.textContent).toContain('Timely by discovery due date');
      expect(checklist.textContent).toContain('Full tax payment remitted by filing');
      expect(checklist.textContent).toContain('Excluded: Issue raised in an IRS examination of a prior return period.');
      expect(within(panel).getByTestId('statute-cpa-review').textContent).toContain('Issue raised in an IRS examination of a prior return period');

      // Also verify underpayment & exclusion fields submit in the editor
      apiMocks.create.mockResolvedValue({ data: underreportedDetail });
      fireEvent.click(screen.getByRole('button', { name: /Start a correction/ }));
      fireEvent.change(screen.getByLabelText('Discovery date'), { target: { value: '2026-11-20' } });
      fireEvent.change(screen.getByLabelText('Underreported tax payment date'), { target: { value: '2026-12-05' } });
      fireEvent.change(screen.getByLabelText('Underpayment payment reference'), { target: { value: 'EFTPS-9001' } });
      const exclusionSelect = screen.getByLabelText('Interest-free exclusion') as HTMLSelectElement;
      expect(exclusionSelect.querySelector('option[value="irs_examination"]')?.textContent)
        .toBe('Issue raised in an IRS examination of a prior return period');
      fireEvent.change(exclusionSelect, { target: { value: 'irs_examination' } });
      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '1100' } });
      fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '1000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Create Form 941-X' }));

      await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({
        discovery_date: '2026-11-20',
        underpayment_paid_on: '2026-12-05',
        underpayment_payment_reference: 'EFTPS-9001',
        interest_free_exclusion_reason: 'irs_examination',
      })));
    });

    it('renders unpaid abatement exemption and required §7502 proof status in live preview', async () => {
      apiMocks.preview.mockResolvedValue({
        data: {
          line_values: {
            line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '9000.00', previously_reported: '10000.00', difference: '-1000.00', tax_correction: '-124.00' },
          },
          total_tax_correction: '-124.00',
          errors: [],
          readiness_blockers: ['Section 7502 timely-mailing proof is required.'],
          warnings: [guidance],
          cpa_review_reasons: [],
          statute_evaluation: statuteEvaluation({
            paid_recovery: false,
            unpaid_abatement_exempt: true,
            governing_cap_basis: 'unpaid_abatement_not_applicable',
            section_7502_proof_required: true,
            section_7502_proof_valid: false,
            interest_free_checks: [],
          }),
          process_bars: { overreported_adjustment: [], overreported_claim: [] },
          baseline_previously_reported: {},
          baseline_fingerprint: 'b'.repeat(64),
          baseline_verified: false,
        },
      });

      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));
      fireEvent.change(screen.getByLabelText('Process'), { target: { value: 'overreported_claim' } });

      const panel = await screen.findByTestId('statute-evaluation-panel');
      expect(within(panel).getByText('Unpaid abatement (exempt from §6511)')).toBeTruthy();
      expect(within(panel).getByTestId('controlling-refund-expiry').textContent).toBe('Not applicable');
      expect(within(panel).getByTestId('section-7502-status').textContent).toContain('Required');
    });
  });

  describe('Schedule B, Part 2 certifications, CAWR W-2c linkage, worksheet PDF, and filing submission (p1.08)', () => {
    it('edits Schedule B daily liabilities with live reconciliation, Part 2 Line 5c protective Claim, and W-2c batch linkage', async () => {
      apiMocks.preview.mockResolvedValue({
        data: {
          line_values: {
            line_8_ss_wages: { line_number: 8, label: 'Taxable social security wages', corrected: '9000.00', previously_reported: '10000.00', difference: '-1000.00', tax_correction: '-124.00' },
          },
          total_tax_correction: '-124.00',
          errors: [],
          readiness_blockers: [],
          warnings: [guidance],
          cpa_review_reasons: [],
          statute_evaluation: statuteEvaluation({ remaining_refund_days: 45, adjustment_blocked_90_day: true }),
          schedule_b_evaluation: {
            mode: 'reconciled_amended_schedule_b',
            mode_label: 'Reconciled Amended Schedule B required',
            disposition_explanation: 'Amended Schedule B is required for a semiweekly decrease with an assessed FTD penalty.',
            depositor_schedule: 'semiweekly',
            has_assessed_ftd_penalty: true,
            ftd_penalty_caused_by_schedule_b_error: false,
            prior_ftd_abatement_or_interest_free: false,
            schedule_b_contested_or_uncertain: false,
            original_line_12_total_tax: '10000.00',
            target_total_liability: null,
            resolved_target_total_liability: '9876.00',
            daily_liabilities: { month_1: {}, month_2: {}, month_3: {} },
            month_totals: { month_1: '0.00', month_2: '0.00', month_3: '0.00' },
            quarter_total: '0.00',
            reconciliation_difference: '-9876.00',
            reconciled: false,
            month_metadata: [
              { key: 'month_1', slot: 1, month: 7, name: 'July', days_in_month: 31 },
              { key: 'month_2', slot: 2, month: 8, name: 'August', days_in_month: 31 },
              { key: 'month_3', slot: 3, month: 9, name: 'September', days_in_month: 30 },
            ],
            errors: [],
            readiness_blockers: [],
            warnings: [],
            manual_cpa_review_reasons: [],
            manual_cpa_review_required: false,
          },
          cawr_comparison: {
            linked_batch: { id: 701, display_name: 'W-2c batch 2026-1', tax_year: 2026, sequence_number: 1, status: 'ready_to_file', employee_count: 1 },
            form_941x_fica_deltas: { social_security_wages: '-1000.00' },
            w2c_fica_deltas: { social_security_wages: '1000.00' },
            aligned: false,
            discrepancies: [
              { field: 'social_security_wages', label: 'Social security wages', form_941x_delta: '-1000.00', w2c_delta: '1000.00', difference: '-2000.00' },
            ],
            discrepancy_snapshot: {
              social_security_wages: { form_941x_delta: '-1000.00', w2c_delta: '1000.00', difference: '-2000.00' },
            },
          },
          includes_employee_share: true,
          within_protective_claim_window: true,
          process_bars: { overreported_adjustment: [], overreported_claim: [] },
          baseline_previously_reported: {},
          baseline_fingerprint: 'b'.repeat(64),
          baseline_verified: false,
        },
      });
      apiMocks.create.mockResolvedValue({ data: detail({ id: 55, status: 'draft' }) });

      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /Start a correction/ }));
      fireEvent.change(screen.getByLabelText('Process'), { target: { value: 'overreported_claim' } });

      const line8 = screen.getByText(/Line 8:/).closest('fieldset')!;
      fireEvent.change(within(line8).getByLabelText('Column 1 · Corrected'), { target: { value: '9000' } });
      fireEvent.change(within(line8).getByLabelText('Column 2 · Previously reported'), { target: { value: '10000' } });

      const scheduleB = await screen.findByTestId('schedule-b-editor');
      fireEvent.change(within(scheduleB).getByLabelText('Federal depositor schedule'), { target: { value: 'semiweekly' } });
      fireEvent.click(within(scheduleB).getByLabelText(/Assessed FTD penalty for this quarter/));

      const dailyGrid = await screen.findByTestId('schedule-b-daily-grid');
      fireEvent.change(within(dailyGrid).getByLabelText('Original Form 941 Line 12 total tax'), { target: { value: '10000.00' } });
      fireEvent.change(within(dailyGrid).getByLabelText('July amount'), { target: { value: '9876.00' } });
      fireEvent.click(within(dailyGrid).getByRole('button', { name: 'Add July liability' }));

      await waitFor(() => expect(within(dailyGrid).getByTestId('schedule-b-reconciliation').textContent).toContain('Reconciled ($0.00)'));

      // Empty Add clears an existing day entry instead of overwriting with 0.00
      fireEvent.change(within(dailyGrid).getByLabelText('August amount'), { target: { value: '10.00' } });
      fireEvent.click(within(dailyGrid).getByRole('button', { name: 'Add August liability' }));
      expect(within(dailyGrid).getByLabelText('August day 15 liability')).toBeTruthy();
      fireEvent.click(within(dailyGrid).getByRole('button', { name: 'Add August liability' }));
      expect(within(dailyGrid).queryByLabelText('August day 15 liability')).toBeNull();

      const part2 = screen.getByTestId('part2-certifications-editor');
      expect(within(part2).queryByText(/Explicitly attest/)).toBeNull();
      const protectiveBox = within(part2).getByLabelText(/Near-expiration protective Claim/);
      fireEvent.click(protectiveBox);
      fireEvent.change(within(part2).getByLabelText(/Part 4 \/ Line 43 protective Claim explanation/), { target: { value: 'Temporary text.' } });
      // Unchecking clears Line 43 explanation; re-checking starts empty
      fireEvent.click(protectiveBox);
      fireEvent.click(protectiveBox);
      expect((within(part2).getByLabelText(/Part 4 \/ Line 43 protective Claim explanation/) as HTMLTextAreaElement).value).toBe('');
      fireEvent.change(within(part2).getByLabelText(/Part 4 \/ Line 43 protective Claim explanation/), { target: { value: 'Pending employee consent before expiration.' } });

      const cawr = screen.getByTestId('cawr-w2c-editor');
      fireEvent.click(within(cawr).getByLabelText(/Certify Part 2 Line 3/));
      fireEvent.change(within(cawr).getByLabelText('Linked W-2c correction batch'), { target: { value: '701' } });
      await screen.findByTestId('cawr-alignment-badge');
      fireEvent.change(within(cawr).getByLabelText(/Discrepancy explanation/), { target: { value: 'Multi-quarter W-2c aggregation.' } });

      fireEvent.click(screen.getByRole('button', { name: 'Create Form 941-X' }));
      await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(expect.objectContaining({
        process_type: 'overreported_claim',
        linked_w2c_batch_id: 701,
        amended_schedule_b: expect.objectContaining({
          depositor_schedule: 'semiweekly',
          has_assessed_ftd_penalty: true,
          original_line_12_total_tax: '10000.00',
          daily_liabilities: { month_1: { '15': '9876.00' } },
        }),
        part2_certifications: expect.objectContaining({
          near_expiration_protective_claim: true,
          line_43_protective_claim_explanation: 'Pending employee consent before expiration.',
        }),
        cawr_w2_certification: expect.objectContaining({
          line_3_certified: true,
          w2c_required: true,
          discrepancy_explanation: 'Multi-quarter W-2c aggregation.',
          reviewed_discrepancy_snapshot: {
            social_security_wages: { form_941x_delta: '-1000.00', w2c_delta: '1000.00', difference: '-2000.00' },
          },
        }),
      })));
    });

    it('downloads the Form 941-X worksheet PDF and submits in Guam ChST (+10:00) with stable retry idempotency key, independent outcome timestamp, and reopen-after-rejection', async () => {
      const readyDetail = detail({
        status: 'ready_to_file',
        manual_cpa_review_required: false,
        manual_cpa_review_reasons: [],
        filing_submission: {
          amendment_filing_record: null,
          chain_head_id: 501,
          effective_baseline_id: 501,
          next_sequence_number: 1,
          in_flight_amendment_id: null,
          can_submit: true,
          can_resubmit: false,
          can_reopen_after_rejection: false,
          can_record_outcome: false,
        },
        permissions: {
          can_edit: true,
          can_verify_baseline: false,
          can_review: false,
          can_mark_ready: false,
          can_reopen_after_rejection: false,
          can_void: true,
          can_record_disposition: false,
          can_attach_evidence: false,
          can_download_worksheet_pdf: true,
        },
      });
      const submittedDetail = detail({
        status: 'filed',
        amendment_filing_record_id: 88,
        manual_cpa_review_required: false,
        manual_cpa_review_reasons: [],
        filing_submission: {
          amendment_filing_record: {
            id: 88,
            sequence_number: 1,
            amendment_track: 'adjustment',
            status: 'submitted',
            confirmation_number: 'MEF-941X-777',
            submitted_at: '2026-12-10T10:00:00+10:00',
            resolved_at: null,
          },
          chain_head_id: 88,
          effective_baseline_id: 501,
          next_sequence_number: 2,
          in_flight_amendment_id: 88,
          can_submit: false,
          can_resubmit: false,
          can_reopen_after_rejection: false,
          can_record_outcome: true,
        },
        permissions: {
          can_edit: false,
          can_verify_baseline: false,
          can_review: false,
          can_mark_ready: false,
          can_reopen_after_rejection: false,
          can_void: false,
          can_record_disposition: true,
          can_attach_evidence: false,
          can_download_worksheet_pdf: true,
        },
      });
      const rejectedDetail = detail({
        status: 'filed',
        lock_version: 3,
        amendment_filing_record_id: 88,
        manual_cpa_review_required: false,
        manual_cpa_review_reasons: [],
        filing_submission: {
          amendment_filing_record: {
            id: 88,
            sequence_number: 1,
            amendment_track: 'adjustment',
            status: 'rejected',
            confirmation_number: 'MEF-941X-777',
            submitted_at: '2026-12-10T10:00:00+10:00',
            resolved_at: '2026-12-10T15:00:00+10:00',
          },
          chain_head_id: 88,
          effective_baseline_id: 501,
          next_sequence_number: 2,
          in_flight_amendment_id: null,
          can_submit: false,
          can_resubmit: true,
          can_reopen_after_rejection: true,
          can_record_outcome: false,
        },
        permissions: {
          can_edit: false,
          can_verify_baseline: false,
          can_review: false,
          can_mark_ready: false,
          can_reopen_after_rejection: true,
          can_void: false,
          can_record_disposition: true,
          can_attach_evidence: false,
          can_download_worksheet_pdf: true,
        },
      });

      apiMocks.show
        .mockResolvedValueOnce({ data: readyDetail, meta })
        .mockResolvedValueOnce({ data: submittedDetail, meta })
        .mockResolvedValueOnce({ data: rejectedDetail, meta })
        .mockResolvedValue({ data: detail({ status: 'draft', amendment_filing_record_id: 88 }), meta });
      apiMocks.downloadWorksheetPdf.mockResolvedValue({
        blob: new Blob(['%PDF-1.4'], { type: 'application/pdf' }),
        filename: 'form_941x_worksheet_Harbor_Supply_Co_2026_q3_1.pdf',
      });
      // First call fails so we can verify retry keeps the exact same idempotency_key; second & third succeed
      apiMocks.recordFilingEvent
        .mockRejectedValueOnce(new Error('Temporary network error'))
        .mockResolvedValueOnce({ recorded_filing: { id: 88, status: 'submitted' } })
        .mockResolvedValueOnce({ recorded_filing: { id: 88, status: 'rejected' } });
      apiMocks.reopenAfterRejection.mockResolvedValue({ data: detail({ status: 'draft', amendment_filing_record_id: 88 }) });

      const originalCreateUrl = URL.createObjectURL;
      const originalRevokeUrl = URL.revokeObjectURL;
      URL.createObjectURL = vi.fn(() => 'blob:worksheet');
      URL.revokeObjectURL = vi.fn();

      try {
        renderPage();
        fireEvent.click(await screen.findByText('Q3 2026 · #1'));

        const pdfButton = await screen.findByTestId('download-worksheet-pdf');
        fireEvent.click(pdfButton);
        await waitFor(() => expect(apiMocks.downloadWorksheetPdf).toHaveBeenCalledWith(41));

        const form = screen.getByRole('form', { name: 'Record Form 941-X filing submission' });
        fireEvent.change(within(form).getByLabelText('Filing date & time (Guam / ChST)'), { target: { value: '2026-12-10T10:00' } });
        fireEvent.change(within(form).getByLabelText('Confirmation / receipt number'), { target: { value: 'MEF-941X-777' } });
        fireEvent.change(within(form).getByLabelText('Preparer name'), { target: { value: 'Dana Preparer' } });
        fireEvent.change(within(form).getByLabelText(/Filing notes/), { target: { value: 'Transmitted via IRS MeF.' } });
        const receiptFile = new File(['receipt'], 'mef-receipt.pdf', { type: 'application/pdf' });
        fireEvent.change(within(form).getByLabelText(/Agency submission receipt/), { target: { files: [receiptFile] } });
        fireEvent.click(within(form).getByRole('button', { name: 'Record filing submission' }));

        await waitFor(() => expect(apiMocks.recordFilingEvent).toHaveBeenCalledTimes(1));
        const firstKey = (apiMocks.recordFilingEvent.mock.calls[0][0] as FormData).get('idempotency_key');

        // Retry same attempt without changing inputs reuses exact same idempotency_key and sends +10:00 ChST
        fireEvent.click(within(form).getByRole('button', { name: 'Record filing submission' }));
        await waitFor(() => expect(apiMocks.recordFilingEvent).toHaveBeenCalledTimes(2));
        const sentFormData = apiMocks.recordFilingEvent.mock.calls[1][0] as FormData;
        expect(sentFormData.get('idempotency_key')).toBe(firstKey);
        expect(sentFormData.get('occurred_at')).toBe('2026-12-10T10:00:00+10:00');
        expect(sentFormData.get('filing_type')).toBe('federal_941');
        expect(sentFormData.get('filing_kind')).toBe('amendment');
        expect(sentFormData.get('amendment_track')).toBe('adjustment');
        expect(sentFormData.get('correction_record_type')).toBe('Form941xCorrection');
        expect(sentFormData.get('correction_record_id')).toBe('41');
        expect(sentFormData.get('event_type')).toBe('submitted');
        expect(sentFormData.get('reference_number')).toBe('MEF-941X-777');
        expect(sentFormData.get('expected_head_id')).toBe('501');

        // Record agency receipt outcome using its OWN independent Guam ChST date/time field
        const outcomeForm = await screen.findByRole('form', { name: 'Record agency receipt outcome' });
        fireEvent.change(within(outcomeForm).getByLabelText('Agency receipt outcome'), { target: { value: 'rejected' } });
        fireEvent.change(within(outcomeForm).getByLabelText('Agency response date & time (Guam / ChST)'), { target: { value: '2026-12-10T15:00' } });
        fireEvent.change(within(outcomeForm).getByLabelText('Response reference number'), { target: { value: 'MEF-REJ-99' } });
        fireEvent.change(within(outcomeForm).getByLabelText('Recorded by (preparer)'), { target: { value: 'Dana Preparer' } });
        fireEvent.change(within(outcomeForm).getByLabelText(/Agency response notes/), { target: { value: 'Rejected for missing Schedule B.' } });
        const responseFile = new File(['reject'], 'mef-reject.pdf', { type: 'application/pdf' });
        fireEvent.change(within(outcomeForm).getByLabelText(/Agency response file/), { target: { files: [responseFile] } });
        fireEvent.click(within(outcomeForm).getByRole('button', { name: 'Record agency receipt outcome' }));

        await waitFor(() => expect(apiMocks.recordFilingEvent).toHaveBeenCalledTimes(3));
        const outcomeFormData = apiMocks.recordFilingEvent.mock.calls[2][0] as FormData;
        expect(outcomeFormData.get('event_type')).toBe('rejected');
        expect(outcomeFormData.get('occurred_at')).toBe('2026-12-10T15:00:00+10:00');
        expect(outcomeFormData.get('occurred_at')).not.toBe(sentFormData.get('occurred_at'));

        // Reopen-after-rejection button appears on rejected filed correction and calls reopenAfterRejection
        const reopenButton = await screen.findByTestId('reopen-after-rejection-button');
        fireEvent.click(reopenButton);
        await waitFor(() => expect(apiMocks.reopenAfterRejection).toHaveBeenCalledWith(41, 3));
      } finally {
        URL.createObjectURL = originalCreateUrl;
        URL.revokeObjectURL = originalRevokeUrl;
      }
    });
  });

  describe('paired mixed-error groups, submission attempts & verified IRS disposition', () => {
    const groupId = '11111111-2222-4333-8444-555555555555';

    const pairedAdjustmentDetail = () => detail({
      id: 41,
      label: 'Form 941-X Q3 2026 #1',
      sequence_number: 1,
      process_type: 'underreported',
      amendment_track: 'adjustment',
      status: 'filed',
      irs_disposition: 'pending',
      holds_quarter: true,
      total_tax_correction: '1240.00',
      correction_group_id: groupId,
      paired_941x_correction_id: 42,
      paired_claim_credit_prohibited: true,
      paired_claim_credit_notice:
        'IRS rules prohibit applying a paired Form 941-X Claim credit to pay the Adjustment balance due; remit full payment independently by the filing date for interest-free treatment.',
      paired_sibling: {
        id: 42,
        label: 'Form 941-X Q3 2026 #2',
        sequence_number: 2,
        process_type: 'overreported_claim',
        amendment_track: 'claim',
        status: 'filed',
        irs_disposition: 'pending',
        holds_quarter: true,
        total_tax_correction: '-145.00',
        amendment_filing_record_id: 602,
      },
      quarter_hold_status: {
        held: true,
        pending_correction_ids: [41, 42],
        pending_count: 2,
        paired_group_active: true,
      },
      submission_attempts: [
        {
          id: 601,
          attempt_id: 601,
          sequence_number: 1,
          amendment_track: 'adjustment',
          correction_group_id: groupId,
          status: 'rejected',
          confirmation_number: 'MEF-ATT-1',
          submitted_at: '2026-12-01T00:00:00Z',
          resolved_at: '2026-12-01T00:10:00Z',
          supersedes_filing_record_id: 501,
          mef_processing_rejection_confirmed: false,
          mef_rejection: null,
        },
        {
          id: 603,
          attempt_id: 603,
          sequence_number: 2,
          amendment_track: 'adjustment',
          correction_group_id: groupId,
          status: 'rejected',
          confirmation_number: 'MEF-ATT-2',
          submitted_at: '2026-12-02T00:00:00Z',
          resolved_at: '2026-12-02T00:10:00Z',
          supersedes_filing_record_id: 601,
          mef_processing_rejection_confirmed: true,
          mef_rejection: {
            mef_processing_rejection: true,
            mef_submission_id: 'MEF-DUP-002',
            rejected_at: '2026-12-02T00:10:00Z',
            reject_codes: ['R0000-902'],
          },
        },
      ],
      abandoned_unfiled_eligibility: {
        eligible: false,
        attempt_count: 2,
        unconfirmed_attempt_ids: [601],
        reason:
          'Cannot record abandoned_unfiled: submission attempt(s) #1 (rejected) lack a confirmed unfiled MeF processing rejection. Release the quarter hold using withdrawn_or_resolved instead.',
      },
      manual_cpa_review_required: false,
      manual_cpa_review_reasons: [],
      permissions: {
        can_edit: false,
        can_verify_baseline: false,
        can_review: false,
        can_mark_ready: false,
        can_void: false,
        can_record_disposition: true,
        can_attach_evidence: false,
        can_split_into_paired_group: false,
      },
    });

    const pairedClaimDetail = () => detail({
      id: 42,
      label: 'Form 941-X Q3 2026 #2',
      sequence_number: 2,
      process_type: 'overreported_claim',
      amendment_track: 'claim',
      status: 'filed',
      irs_disposition: 'pending',
      holds_quarter: true,
      total_tax_correction: '-145.00',
      correction_group_id: groupId,
      paired_941x_correction_id: 41,
      paired_claim_credit_prohibited: false,
      paired_claim_credit_notice: null,
      paired_sibling: {
        id: 41,
        label: 'Form 941-X Q3 2026 #1',
        sequence_number: 1,
        process_type: 'underreported',
        amendment_track: 'adjustment',
        status: 'filed',
        irs_disposition: 'pending',
        holds_quarter: true,
        total_tax_correction: '1240.00',
        amendment_filing_record_id: 603,
      },
      manual_cpa_review_required: false,
      manual_cpa_review_reasons: [],
      permissions: {
        can_edit: false,
        can_verify_baseline: false,
        can_review: false,
        can_mark_ready: false,
        can_void: false,
        can_record_disposition: true,
        can_attach_evidence: false,
      },
    });

    it('renders paired group banner, Claim credit prohibition warning, one-click sibling switcher, submission attempts, and blocks ineligible abandoned_unfiled', async () => {
      const adj = pairedAdjustmentDetail();
      const claim = pairedClaimDetail();
      apiMocks.list.mockResolvedValue({
        data: [
          { ...summary, id: 41, correction_group_id: groupId, paired_941x_correction_id: 42 },
          {
            ...summary,
            id: 42,
            label: 'Form 941-X Q3 2026 #2',
            sequence_number: 2,
            process_type: 'overreported_claim',
            amendment_track: 'claim',
            total_tax_correction: '-145.00',
            correction_group_id: groupId,
            paired_941x_correction_id: 41,
          },
        ],
        meta,
      });
      apiMocks.show.mockImplementation(async (id: number) => ({
        data: id === 42 ? claim : adj,
        meta,
      }));
      apiMocks.recordDisposition.mockResolvedValue({
        data: { ...adj, irs_disposition: 'partially_allowed', verified_applied_deltas: { line_8_ss_wages: '600.00' } },
      });

      renderPage();
      await screen.findByText(/Q3 2026 · #1/);
      fireEvent.click(screen.getByText(/Q3 2026 · #1/));

      const banner = await screen.findByTestId('paired-group-banner');
      expect(within(banner).getByTestId('paired-group-id-badge').textContent).toBe('Paired group');
      expect(within(banner).getByTestId('paired-group-id-badge').textContent).not.toContain('11111111');
      expect(within(banner).getByTestId('paired-quarter-hold-status').textContent).toContain('Quarter hold active');
      expect(within(banner).getByTestId('paired-sibling-card').textContent).toContain('Form 941-X Q3 2026 #2');
      expect(within(banner).getByTestId('paired-claim-credit-warning').textContent).toContain(
        'prohibit applying a paired Form 941-X Claim credit',
      );

      // Submission attempts list shows both attempts and their MeF rejection confirmation status
      const attemptsBox = screen.getByTestId('submission-attempts-history');
      expect(within(attemptsBox).getByTestId('submission-attempt-601').textContent).toContain('No confirmed unfiled MeF rejection');
      expect(within(attemptsBox).getByTestId('submission-attempt-603').textContent).toContain('Confirmed unfiled MeF rejection');
      expect(within(attemptsBox).getByTestId('submission-attempt-603').textContent).toContain('MEF-DUP-002');

      // Choosing abandoned_unfiled displays blocked warning and disables submit
      const dispForm = screen.getByRole('form', { name: 'Record IRS disposition' });
      fireEvent.change(within(dispForm).getByLabelText('Outcome'), { target: { value: 'abandoned_unfiled' } });
      expect(within(dispForm).getByTestId('abandoned-unfiled-blocked-warning').textContent).toContain('withdrawn_or_resolved');
      const recordButton = within(dispForm).getByRole('button', { name: 'Record outcome' }) as HTMLButtonElement;
      expect(recordButton.disabled).toBe(true);

      // Recording partially_allowed sends per-line verified_applied_deltas
      fireEvent.change(within(dispForm).getByLabelText('Outcome'), { target: { value: 'partially_allowed' } });
      fireEvent.change(within(dispForm).getByLabelText('IRS notice, transcript, or proof reference'), {
        target: { value: 'IRS-PARTIAL-01' },
      });
      fireEvent.change(within(dispForm).getByLabelText('How you verified it'), {
        target: { value: 'Verified IRS transcript partial allowance.' },
      });
      fireEvent.change(within(dispForm).getByLabelText(/Line 8: IRS-allowed change/), { target: { value: '600.00' } });
      fireEvent.click(recordButton);

      await waitFor(() => {
        expect(apiMocks.recordDisposition).toHaveBeenCalledWith(41, {
          lock_version: 3,
          irs_disposition: 'partially_allowed',
          irs_disposition_metadata: {
            reference: 'IRS-PARTIAL-01',
            note: 'Verified IRS transcript partial allowance.',
            notice_date: undefined,
          },
          unfiled_confirmation: undefined,
          verified_applied_deltas: { line_8_ss_wages: '600.00' },
        });
      });

      // One-click sibling switcher opens paired Claim #42
      fireEvent.click(screen.getByTestId('open-paired-sibling-button'));
      await waitFor(() => expect(apiMocks.show).toHaveBeenCalledWith(42, expect.any(AbortSignal)));
      expect(await screen.findByRole('button', { name: 'Open paired Adjustment' })).toBeTruthy();

      // Claim partial-allowance input displays an explicit negative-sign hint
      const claimDispForm = screen.getByRole('form', { name: 'Record IRS disposition' });
      fireEvent.change(within(claimDispForm).getByLabelText('Outcome'), { target: { value: 'partially_allowed' } });
      expect(within(claimDispForm).getByText(/Enter a negative amount/)).toBeTruthy();
    });

    it('splits an unfiled draft into a paired Adjustment + Claim group', async () => {
      const draftDetail = detail({
        id: 41,
        status: 'draft',
        irs_disposition: 'pending',
        manual_cpa_review_required: false,
        manual_cpa_review_reasons: [],
        permissions: {
          can_edit: true,
          can_verify_baseline: true,
          can_review: true,
          can_mark_ready: false,
          can_void: true,
          can_record_disposition: false,
          can_attach_evidence: true,
          can_split_into_paired_group: true,
        },
      });
      const splitAdj = pairedAdjustmentDetail();
      const splitClaim = pairedClaimDetail();
      apiMocks.list.mockResolvedValue({ data: [{ ...summary, status: 'draft' }], meta });
      apiMocks.show.mockResolvedValue({ data: draftDetail, meta });
      apiMocks.splitIntoPairedGroup.mockResolvedValue({
        data: { correction_group_id: groupId, adjustment: splitAdj, claim: splitClaim },
      });

      renderPage();
      fireEvent.click(await screen.findByText(/Q3 2026 · #1/));

      const splitToggle = await screen.findByTestId('toggle-split-paired-group-button');
      fireEvent.click(splitToggle);
      const splitForm = screen.getByRole('form', { name: 'Split draft into paired group' });
      fireEvent.change(within(splitForm).getByLabelText('Partner Column 1 · Corrected'), { target: { value: '9000.00' } });
      fireEvent.change(within(splitForm).getByLabelText('Partner Column 2 · Previously reported'), { target: { value: '10000.00' } });
      fireEvent.click(within(splitForm).getByTestId('confirm-split-paired-group-button'));

      await waitFor(() => {
        expect(apiMocks.splitIntoPairedGroup).toHaveBeenCalledWith(41, expect.objectContaining({
          lock_version: 3,
          claim_attributes: expect.objectContaining({
            overreporting_recovery_kind: 'paid_refund_or_credit',
            line_values: {
              line_12_medicare_wages_tips: { corrected: '9000.00', previously_reported: '10000.00' },
            },
          }),
        }));
      });
      expect(await screen.findByTestId('paired-group-banner')).toBeTruthy();
    });

    it('sends correction_group_id and optional MeF rejection details when recording a rejected agency receipt outcome', async () => {
      const submittedPairedDetail = detail({
        ...pairedAdjustmentDetail(),
        filing_submission: {
          amendment_filing_record: {
            id: 701,
            sequence_number: 1,
            amendment_track: 'adjustment',
            correction_group_id: groupId,
            status: 'submitted',
            confirmation_number: 'MEF-701',
            submitted_at: '2026-12-10T00:00:00Z',
            resolved_at: null,
          },
          chain_head_id: 701,
          effective_baseline_id: 501,
          next_sequence_number: 2,
          in_flight_amendment_id: 701,
          can_submit: false,
          can_resubmit: false,
          can_reopen_after_rejection: false,
          can_record_outcome: true,
        },
      });
      apiMocks.list.mockResolvedValue({
        data: [{ ...summary, status: 'filed', correction_group_id: groupId, paired_941x_correction_id: 42 }],
        meta,
      });
      apiMocks.show.mockResolvedValue({ data: submittedPairedDetail, meta });
      apiMocks.recordFilingEvent.mockResolvedValue({ recorded_filing: null });

      renderPage();
      fireEvent.click(await screen.findByText(/Q3 2026 · #1/));

      const outcomeForm = await screen.findByRole('form', { name: 'Record agency receipt outcome' });
      fireEvent.change(within(outcomeForm).getByLabelText('Agency receipt outcome'), { target: { value: 'rejected' } });
      const mefFieldset = within(outcomeForm).getByTestId('mef-rejection-fields');
      fireEvent.click(within(mefFieldset).getByLabelText(/Confirmed unfiled MeF processing rejection/));
      fireEvent.change(within(mefFieldset).getByLabelText('MeF submission ID'), { target: { value: 'MEF-SUB-441' } });
      fireEvent.change(within(mefFieldset).getByLabelText(/MeF reject codes/), { target: { value: 'F941X-001, R0000-500' } });
      fireEvent.change(within(outcomeForm).getByLabelText('Response reference number'), { target: { value: 'REJ-441' } });
      fireEvent.change(within(outcomeForm).getByLabelText('Recorded by (preparer)'), { target: { value: 'Staff Preparer' } });
      fireEvent.change(within(outcomeForm).getByLabelText(/Agency response notes/), { target: { value: 'MeF schema reject' } });
      fireEvent.change(within(outcomeForm).getByLabelText(/Agency response file/), {
        target: { files: [new File(['mef'], 'mef-ack.xml', { type: 'text/xml' })] },
      });
      fireEvent.click(within(outcomeForm).getByRole('button', { name: 'Record agency receipt outcome' }));

      await waitFor(() => expect(apiMocks.recordFilingEvent).toHaveBeenCalledTimes(1));
      const sent = apiMocks.recordFilingEvent.mock.calls[0][0] as FormData;
      expect(sent.get('correction_group_id')).toBe(groupId);
      expect(sent.get('mef_processing_rejection')).toBe('true');
      expect(sent.get('mef_submission_id')).toBe('MEF-SUB-441');
      expect(sent.getAll('reject_codes[]')).toEqual(['F941X-001', 'R0000-500']);
    });

    it('offers one-click paired Adjustment + Claim creation from the editor when mixed-sign errors are detected', async () => {
      const adj = pairedAdjustmentDetail();
      const claim = pairedClaimDetail();
      apiMocks.list.mockResolvedValue({ data: [], meta });
      apiMocks.show.mockResolvedValue({ data: adj, meta });
      apiMocks.preview.mockResolvedValue({
        data: {
          line_values: {
            line_8_ss_wages: {
              line_number: 8,
              label: 'Taxable social security wages',
              corrected: '11000.00',
              previously_reported: '10000.00',
              difference: '1000.00',
              tax_correction: '124.00',
            },
            line_12_medicare_wages_tips: {
              line_number: 12,
              label: 'Taxable Medicare wages and tips',
              corrected: '9000.00',
              previously_reported: '10000.00',
              difference: '-1000.00',
              tax_correction: '-29.00',
            },
          },
          total_tax_correction: '95.00',
          errors: ['Underreported corrections cannot include tax decreases (Lines 12). Mixed underreported and overreported errors must be split into a paired Adjustment and Claim correction group.'],
          readiness_blockers: [],
          warnings: [guidance],
          cpa_review_reasons: [],
          statute_evaluation: statuteEvaluation(),
          process_bars: { overreported_adjustment: [], overreported_claim: [] },
          mixed_errors_detected: true,
          baseline_previously_reported: {},
          baseline_fingerprint: 'b'.repeat(64),
          baseline_verified: false,
        },
      });
      apiMocks.createPairedGroup.mockResolvedValue({
        data: { correction_group_id: groupId, adjustment: adj, claim },
      });

      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /Start a correction/i }));
      fireEvent.change(document.getElementById('line-line_8_ss_wages-corrected')!, { target: { value: '11000.00' } });
      fireEvent.change(document.getElementById('line-line_8_ss_wages-previous')!, { target: { value: '10000.00' } });
      fireEvent.change(document.getElementById('line-line_12_medicare_wages_tips-corrected')!, { target: { value: '9000.00' } });
      fireEvent.change(document.getElementById('line-line_12_medicare_wages_tips-previous')!, { target: { value: '10000.00' } });

      const splitCallout = await screen.findByTestId('mixed-errors-split-callout');
      fireEvent.click(within(splitCallout).getByTestId('create-paired-group-button'));

      await waitFor(() => {
        expect(apiMocks.createPairedGroup).toHaveBeenCalledWith(expect.objectContaining({
          claim_attributes: { overreporting_recovery_kind: 'paid_refund_or_credit' },
          line_values: expect.objectContaining({
            line_8_ss_wages: expect.objectContaining({ corrected: '11000.00', previously_reported: '10000.00' }),
            line_12_medicare_wages_tips: expect.objectContaining({ corrected: '9000.00', previously_reported: '10000.00' }),
          }),
        }));
      });
    });

    it('renders plain-English CAWR status labels and proof download links on recorded submission attempts', async () => {
      const filedCorrection = detail({
        id: 88,
        status: 'filed',
        cawr_w2_certification: {
          line_3_certified: true,
          w2_status: 'w2_already_accurate',
          w2c_required: false,
          explanation: 'Original Forms W-2 already matched.',
        },
        submission_attempts: [
          {
            id: 701,
            attempt_id: 701,
            sequence_number: 1,
            amendment_track: 'adjustment',
            status: 'accepted',
            confirmation_number: 'MEF-941X-701',
            // 2026-07-31T14:00:00Z is 2026-08-01 00:00 ChST (Guam midnight)
            submitted_at: '2026-07-31T14:00:00Z',
            resolved_at: '2026-08-01T01:00:00+10:00',
            supersedes_filing_record_id: null,
            mef_processing_rejection_confirmed: false,
            mef_rejection: null,
            proof_document_id: 912,
            proof_filename: 'mef-941x-receipt.pdf',
          },
        ],
        filing_submission: {
          amendment_filing_record: {
            id: 701,
            sequence_number: 1,
            amendment_track: 'adjustment',
            status: 'accepted',
            confirmation_number: 'MEF-941X-701',
            submitted_at: '2026-07-31T14:00:00Z',
            resolved_at: '2026-08-01T01:00:00+10:00',
            proof_document_id: 912,
            proof_filename: 'mef-941x-receipt.pdf',
          },
          chain_head_id: 701,
          effective_baseline_id: 501,
          next_sequence_number: 2,
          in_flight_amendment_id: null,
          can_submit: false,
          can_resubmit: false,
          can_record_outcome: false,
          can_reopen_after_rejection: false,
        },
      });
      apiMocks.list.mockResolvedValue({ data: [filedCorrection], meta });
      apiMocks.show.mockResolvedValue({ data: filedCorrection, meta });
      apiMocks.downloadDocument.mockResolvedValue({ blob: new Blob(['pdf']), filename: 'mef-941x-receipt.pdf' });

      renderPage();
      fireEvent.click(await screen.findByText(/Q3 2026 · #1/));

      const certsPanel = await screen.findByTestId('detail-certifications-panel');
      expect(certsPanel.textContent).toContain('Already-filed Forms W-2 accurately reported wages and taxes');
      expect(certsPanel.textContent).not.toContain('w2 already accurate');

      const submissionPanel = screen.getByTestId('filing-submission-panel');
      expect(submissionPanel.textContent).toContain('submitted 2026-08-01');
      expect(submissionPanel.textContent).not.toContain('2026-07-31');

      const attemptRow = screen.getByTestId('submission-attempt-701');
      expect(attemptRow.textContent).toContain('2026-08-01');
      expect(attemptRow.textContent).not.toContain('2026-07-31');
      const downloadBtn = within(attemptRow).getByRole('button', { name: /Download proof/i });
      expect(downloadBtn.className).toContain('min-h-11');
      fireEvent.click(downloadBtn);

      await waitFor(() => {
        expect(apiMocks.downloadDocument).toHaveBeenCalledWith(88, 912);
      });
    });

    it('hides the external original upload slot when a Form 941-X is linked to an in-app original with no external file', async () => {
      const inAppCorrection = detail({
        id: 49,
        status: 'draft',
        original_filing_record_id: 501,
        evidence: {
          external_original: null,
          statute_extension: null,
          history: [],
        },
      });
      apiMocks.list.mockResolvedValue({ data: [inAppCorrection], meta });
      apiMocks.show.mockResolvedValue({ data: inAppCorrection, meta });

      renderPage();
      fireEvent.click(await screen.findByText(/Q3 2026 · #1/));

      const proofSection = await screen.findByRole('region', { name: 'Proof documents' });
      expect(within(proofSection).queryByText('External original return')).toBeNull();
      expect(within(proofSection).getByText('Statute extension proof')).toBeTruthy();
    });
  });
});

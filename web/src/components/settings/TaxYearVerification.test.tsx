// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { TaxYearVerification } from './TaxYearVerification';
import { TaxYearWarning } from './TaxYearWarning';
import type { TaxConfig } from '@/services/api';

const mocks = vi.hoisted(() => ({ verify: vi.fn(), replaceWithholding: vi.fn(), readiness: vi.fn() }));
vi.mock('@/services/api', () => ({
  taxConfigsApi: { verify: mocks.verify, replaceWithholding: mocks.replaceWithholding },
  taxYearReadinessApi: { get: mocks.readiness },
}));
afterEach(() => { cleanup(); vi.clearAllMocks(); });
const config: TaxConfig = {
  id: 7, tax_year: 2026, verification_status: 'draft', verified_by: null, verified_at: null,
  review_digest: 'review-digest', source_references: 'Synthetic 2026 rules', ss_wage_base: 184500, ss_rate: 0.062,
  medicare_rate: 0.0145, additional_medicare_rate: 0.009, additional_medicare_threshold: 200000,
  supplemental_flat_rate: '0.22', supplemental_mandatory_rate: '0.37', supplemental_mandatory_threshold: '1000000.0',
  is_active: false, created_at: '2026-10-24', updated_at: '2026-10-24', filing_statuses: [],
};

const holdMessage = "2027 withholding can't be verified yet. The official IRS Pub. 15-T Worksheet 1A method for 2027 is unavailable. Contact Shimizu Technology.";

describe('tax year operator guidance', () => {
  it('compares the base and labels absent withholding without allowing a blank source note', () => {
    render(<TaxYearVerification config={config} previous={{ ...config, tax_year: 2025, ss_wage_base: 176100 }} onSaved={vi.fn()} />);
    expect(screen.getByText('$176,100.00')).toBeTruthy();
    expect(screen.getByText('$184,500.00')).toBeTruthy();
    expect(screen.getByText('single withholding comparison — absent / held')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Verify 2026 tax tables' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('shows the supplemental withholding rates an administrator verifies', () => {
    render(<TaxYearVerification config={config} previous={{ ...config, tax_year: 2025, supplemental_flat_rate: '0.25' }} onSaved={vi.fn()} />);
    const row = screen.getByText('Supplemental flat rate (bonus runs)').closest('tr')!;
    expect(row.textContent).toContain('25.00%');
    expect(row.textContent).toContain('22.00%');
    expect(screen.getByText('Mandatory supplemental rate').closest('tr')!.textContent).toContain('37.00%');
    expect(screen.getByText('Mandatory supplemental threshold').closest('tr')!.textContent).toContain('$1,000,000.00');
  });

  it('retains the source note and displays a server rejection so the admin can recover', async () => {
    mocks.verify.mockRejectedValue(new Error('Complete withholding tables for every filing status before verification'));
    render(<TaxYearVerification config={config} previous={null} onSaved={vi.fn()} />);
    fireEvent.change(screen.getByLabelText('Verification source note (required)'), { target: { value: 'SSA synthetic review source' } });
    fireEvent.click(screen.getByRole('button', { name: 'Verify 2026 tax tables' }));
    await screen.findByRole('alert');
    expect(mocks.verify).toHaveBeenCalledWith(7, 'SSA synthetic review source', 'review-digest');
    expect((screen.getByLabelText('Verification source note (required)') as HTMLTextAreaElement).value).toBe('SSA synthetic review source');
  });

  it('requires renewed review after a concurrent edit and preserves the source note while reloading', async () => {
    mocks.verify.mockRejectedValueOnce(new Error('These tax tables changed after you opened the review. Reload them and review the current values before verifying.'));
    const onReload = vi.fn().mockResolvedValue(undefined);
    const { rerender } = render(<TaxYearVerification config={config} previous={null} onSaved={vi.fn()} onReload={onReload} />);
    fireEvent.change(screen.getByLabelText('Verification source note (required)'), { target: { value: 'Review source retained' } });
    fireEvent.click(screen.getByRole('button', { name: 'Verify 2026 tax tables' }));
    await screen.findByRole('alert');
    expect((screen.getByRole('button', { name: 'Verify 2026 tax tables' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Reload values for review' }));
    await waitFor(() => expect(onReload).toHaveBeenCalledOnce());
    rerender(<TaxYearVerification config={{ ...config, review_digest: 'fresh-review', ss_rate: 0.07 }} previous={null} onSaved={vi.fn()} onReload={onReload} />);
    await waitFor(() => expect(screen.queryByRole('alert')).toBeNull());
    expect((screen.getByLabelText('Verification source note (required)') as HTMLTextAreaElement).value).toBe('Review source retained');
    mocks.verify.mockResolvedValueOnce({});
    fireEvent.click(screen.getByRole('button', { name: 'Verify 2026 tax tables' }));
    await waitFor(() => expect(mocks.verify).toHaveBeenLastCalledWith(7, 'Review source retained', 'fresh-review'));
  });

  it.each(['draft', 'verified'] as const)('shows the verification hold for a 2027 config marked %s', (status) => {
    render(<TaxYearVerification config={{ ...config, tax_year: 2027, verification_status: status, verification_hold_message: holdMessage }}
      previous={config} onSaved={vi.fn()} />);

    expect(screen.getByRole('heading', { name: '2027 · Withholding unavailable' })).toBeTruthy();
    expect(screen.getByRole('status').textContent).toBe(holdMessage);
    expect(screen.queryByRole('button', { name: 'Verify 2027 tax tables' })).toBeNull();
  });

  it('reviews and edits separate 2027 schedules and submits their published amounts in a draft', async () => {
    const row = { id: 1, bracket_order: 1, min_income: 0, max_income: null, rate: 0.1, rate_percent: 10, base_tax: 0, excess_threshold: 0 };
    mocks.replaceWithholding.mockResolvedValueOnce({});
    const onSaved = vi.fn().mockResolvedValue(undefined);
    render(<TaxYearVerification config={{
      ...config, tax_year: 2027, verification_hold_message: holdMessage,
      filing_statuses: [{ id: 1, filing_status: 'single', standard_deduction: 8600, brackets: [row], step2_brackets: [{ ...row, rate: 0.12 }] }],
    }} previous={null} onSaved={onSaved} />);

    expect(screen.getByText('$0.00–No limit · $0.00 plus 12.00% over $0.00')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Enter withholding tables' }));
    expect(screen.getByRole('region', { name: 'single Standard schedule' })).toBeTruthy();
    expect(screen.getByRole('region', { name: 'single Step 2(c) checkbox schedule' })).toBeTruthy();
    const baseTax = screen.getByLabelText('single Step 2(c) checkbox schedule bracket 1 Base tax (C)');
    fireEvent.change(baseTax, { target: { value: '21.09' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save draft tables' }));
    await waitFor(() => expect(onSaved).toHaveBeenCalledOnce());
    expect(mocks.replaceWithholding).toHaveBeenCalledWith(7, expect.arrayContaining([
      expect.objectContaining({
        filing_status: 'single',
        brackets: [{ min_income: 0, max_income: null, rate: 0.1, base_tax: 0, excess_threshold: 0 }],
        step2_brackets: [{ min_income: 0, max_income: null, rate: 0.12, base_tax: 21.09, excess_threshold: 0 }],
      }),
    ]));
    expect(screen.queryByRole('region', { name: 'single Step 2(c) checkbox schedule' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Verify 2027 tax tables' })).toBeNull();
  });

  it('uses the readiness warning for the selected pay year', async () => {
    const unrelatedWarning = '2026 tax tables require review.';
    mocks.readiness.mockResolvedValue({
      verified_years: [],
      warnings: [{ tax_year: 2026, message: unrelatedWarning }, { tax_year: 2027, message: holdMessage }],
    });
    render(<TaxYearWarning companyId={1} payDate="2027-01-15" />);

    expect(await screen.findByText(holdMessage)).toBeTruthy();
    expect(screen.queryByText(unrelatedWarning)).toBeNull();
  });

  it('closes the table editor when a source appears and keeps the imported draft available for verification', () => {
    const draft = { ...config, tax_year: 2027 };
    const onSaved = vi.fn();
    const { rerender } = render(<TaxYearVerification config={draft} previous={null} onSaved={onSaved} />);
    fireEvent.change(screen.getByLabelText('Verification source note (required)'), { target: { value: 'Reviewed all schedules' } });
    const verify = screen.getByRole('button', { name: 'Verify 2027 tax tables' }) as HTMLButtonElement;
    expect(verify.disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Enter withholding tables' }));
    expect(screen.getByRole('button', { name: 'Save draft tables' })).toBeTruthy();

    rerender(<TaxYearVerification config={{ ...draft, final_worksheet_1a: true, withholding_source: {
      url: 'https://www.irs.gov/pub/irs-prior/p15t--2027.pdf', revision: '2027 Publication 15-T', pages: [10],
      sha256: 'pdf-hash', manifest_sha256: 'manifest-hash', dataset_sha256: 'dataset-hash',
    } }} previous={null} onSaved={onSaved} />);
    expect(screen.getByText('To change imported rules, re-import a reviewed manifest.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Enter withholding tables' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save draft tables' })).toBeNull();
    expect(verify.disabled).toBe(false);
  });

  it('warns for a selected January pay date even before the calendar lookahead begins', async () => {
    mocks.readiness.mockResolvedValue({ verified_years: [2026], warnings: [] });
    render(<TaxYearWarning companyId={1} payDate="2027-01-15" />);
    await waitFor(() => expect(screen.getByText(/2027 tax tables have not been verified/)).toBeTruthy());
    expect(screen.getByText('You can still save a draft pay period.')).toBeTruthy();
  });
});

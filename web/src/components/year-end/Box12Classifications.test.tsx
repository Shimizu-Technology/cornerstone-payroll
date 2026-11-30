// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { Box12Classifications } from './Box12Classifications';
import type { Box12ClassificationsWorkspace } from '@/services/box12-classifications';

const mocks = vi.hoisted(() => ({
  list: vi.fn(),
  upsert: vi.fn(),
  remove: vi.fn(),
  downloadCsvPreview: vi.fn(),
  onSaved: vi.fn(async () => undefined),
  onRefresh: vi.fn(async () => undefined),
}));

vi.mock('@/services/box12-classifications', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/box12-classifications')>(),
  box12ClassificationsApi: {
    list: mocks.list,
    upsert: mocks.upsert,
    remove: mocks.remove,
    downloadCsvPreview: mocks.downloadCsvPreview,
  },
}));

const baseWorkspace: Box12ClassificationsWorkspace = {
  tax_year: 2026,
  can_review: true,
  methods: [
    { value: 'pos_tender_reconciliation', label: 'POS tender & tip-out reconciliation', description: 'Voluntary cash/charged/tip-pool tips verified from POS.' },
    { value: 'flsa_workweek_recalculation', label: 'FLSA workweek recalculation', description: 'FLSA 0.5x half-time premium from weekly hours.' },
    { value: 'verified_nonqualifying_zero', label: 'Verified nonqualifying (reviewed $0.00)', description: 'Non-cash tips excluded from Box 7 or non-FLSA OT.' },
    { value: 'service_charge_wage_reclassification', label: 'Mandatory service charges booked as tips (correction needed)', description: 'Blocks close-out until Box 7 tips are reclassified to wages.' },
  ],
  summary: {
    employee_count: 1,
    unresolved_tip_employees: 1,
    unresolved_overtime_employees: 1,
    stale_classification_count: 0,
    total_box12_tp: 200,
    total_box12_tt: 0,
  },
  employees: [
    {
      employee_id: 11,
      employee_name: 'Sample Worker',
      missing_tip_classification: true,
      missing_qualified_overtime: true,
      unresolved_tip_preview: true,
      reported_tips_total: 200,
      box12_tp: 200,
      box12_tt: 0,
      box14b_tipped_occupation_codes: ['101'],
      sources: [
        {
          source_scope: 'payroll_item',
          source_id: 42,
          label: 'Paycheck #42 · 2026-09-18',
          pay_date: '2026-09-18',
          gross_pay: 1500,
          reported_tips: 200,
          overtime_hours: 5,
          overtime_info: '5.00 hrs',
          native_cash_tips_reported: null,
          native_qualified_overtime_compensation: null,
          effective_cash_tips_reported: 200,
          effective_qualified_overtime_compensation: 0,
          uses_unresolved_tip_fallback: true,
          needs_tip_review: true,
          needs_overtime_review: true,
          status: 'unresolved',
          current_source_digest: 'a'.repeat(64),
          classification: null,
        },
      ],
    },
  ],
  csv_preview_rows: [
    {
      employee_name: 'Sample Worker',
      tax_year: 2026,
      source_scope: 'payroll_item',
      source_reference: 'Paycheck #42 · 2026-09-18',
      source_reported_tips: 200,
      source_overtime_info: '5.00 hrs',
      native_tp: null,
      reviewed_tp: null,
      effective_tp: 200,
      uses_unresolved_tip_fallback: true,
      native_tt: null,
      reviewed_tt: null,
      effective_tt: 0,
      status: 'unresolved',
      classification_method: null,
      evidence_reference: null,
      reviewed_by: null,
      reviewed_at: null,
    },
  ],
};

function mount() {
  return render(<Box12Classifications companyId={7} year={2026} onSaved={mocks.onSaved} onRefresh={mocks.onRefresh} />);
}

describe('Box12Classifications', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('renders employee sources, opens CSV preview, and submits reviewed $0.00 vs blank NULL', async () => {
    mocks.list.mockResolvedValue({ data: baseWorkspace });
    mocks.upsert.mockResolvedValue({ data: { id: 9 } });

    mount();

    const region = screen.getByRole('region', { name: 'Box 12 TP & TT classifications' });
    await within(region).findByText('Sample Worker');
    expect(within(region).getByText(/unresolved preview fallback/)).toBeTruthy();

    fireEvent.click(within(region).getByRole('button', { name: 'Preview CSV' }));
    expect(within(region).getByText('CSV preview (1 rows)')).toBeTruthy();
    expect(within(region).getByText(/unreviewed NULL field/)).toBeTruthy();

    fireEvent.click(within(region).getByRole('button', { name: 'Enter review' }));
    const dialog = screen.getByRole('dialog', { name: 'Record Box 12 classification' });

    const setZeroButtons = within(dialog).getAllByRole('button', { name: 'Set reviewed $0.00' });
    fireEvent.click(setZeroButtons[0]);
    fireEvent.change(within(dialog).getByLabelText('Classification method'), { target: { value: 'service_charge_wage_reclassification' } });
    fireEvent.change(within(dialog).getByLabelText('Evidence reference'), { target: { value: 'POS report confirms mandatory service charge' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save classification' }));

    await waitFor(() => expect(mocks.upsert).toHaveBeenCalledWith(7, {
      tax_year: 2026,
      employee_id: 11,
      source_scope: 'payroll_item',
      payroll_item_id: 42,
      historical_paycheck_id: null,
      historical_employee_ytd_balance_id: null,
      cash_tips_reported: '0.00',
      qualified_overtime_compensation: null,
      classification_method: 'service_charge_wage_reclassification',
      evidence_reference: 'POS report confirms mandatory service charge',
      expected_source_digest: 'a'.repeat(64),
    }));
    expect(mocks.onSaved).toHaveBeenCalledWith('Saved Box 12 classification for Sample Worker.');
  });

  it('handles stale source conflicts (409) by prompting refresh', async () => {
    mocks.list.mockResolvedValue({ data: baseWorkspace });
    mocks.upsert.mockRejectedValueOnce(new ApiError('The underlying payroll source changed.', 409));

    mount();

    fireEvent.click(await screen.findByRole('button', { name: 'Enter review' }));
    const dialog = screen.getByRole('dialog', { name: 'Record Box 12 classification' });
    fireEvent.change(within(dialog).getByLabelText('Box 12 TT — Qualified OT ($)'), { target: { value: '45.00' } });
    fireEvent.change(within(dialog).getByLabelText('Classification method'), { target: { value: 'flsa_workweek_recalculation' } });
    fireEvent.change(within(dialog).getByLabelText('Evidence reference'), { target: { value: 'Weekly hours sheet 2026-09' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save classification' }));

    expect(await within(dialog).findByRole('alert')).toHaveProperty('textContent', 'The underlying payroll source changed.');
    expect(within(dialog).getByRole('button', { name: 'Refresh sources' })).toBeTruthy();
  });

  it('surfaces wage-vs-tip misclassification, Box 14b gap, and full-balance review guidance', async () => {
    mocks.list.mockResolvedValue({
      data: {
        ...baseWorkspace,
        employees: [
          {
            ...baseWorkspace.employees[0],
            missing_tip_classification: false,
            missing_qualified_overtime: false,
            tip_wage_misclassification: true,
            missing_box14b_occupation_code: true,
            sources: [
              {
                ...baseWorkspace.employees[0].sources[0],
                tip_wage_misclassification: true,
                coverage_note: 'Includes 1 corrective supplemental. Enter the reconciled lineage total.',
              },
              {
                source_scope: 'historical_balance',
                source_id: 99,
                label: 'Historical YTD balance #99 (through 2026-08-14)',
                through_pay_date: '2026-08-14',
                gross_pay: 5200,
                reported_tips: 1200,
                overtime_info: 'Double Time $400.00',
                native_cash_tips_reported: null,
                native_qualified_overtime_compensation: null,
                effective_cash_tips_reported: 0,
                effective_qualified_overtime_compensation: 0,
                uses_unresolved_tip_fallback: false,
                needs_tip_review: true,
                needs_overtime_review: true,
                has_paycheck_classifications: false,
                requires_balance_review: true,
                coverage_note: 'This applied bridge includes 1 ledger adjustment. Review the full current historical YTD balance.',
                status: 'unresolved',
                current_source_digest: 'b'.repeat(64),
                classification: null,
                paychecks: [
                  {
                    source_scope: 'historical_paycheck',
                    source_id: 101,
                    label: 'Imported check qb-1 · 2026-08-14',
                    pay_date: '2026-08-14',
                    gross_pay: 5000,
                    reported_tips: 1000,
                    overtime_info: '',
                    native_cash_tips_reported: null,
                    native_qualified_overtime_compensation: null,
                    effective_cash_tips_reported: 0,
                    effective_qualified_overtime_compensation: 0,
                    uses_unresolved_tip_fallback: false,
                    needs_tip_review: true,
                    needs_overtime_review: false,
                    status: 'unresolved',
                    current_source_digest: 'c'.repeat(64),
                    classification: null,
                  },
                ],
              },
            ],
          },
        ],
      },
    });

    mount();

    const region = screen.getByRole('region', { name: 'Box 12 TP & TT classifications' });
    await within(region).findByText('Sample Worker');
    expect(within(region).getAllByText('Wage vs tip correction needed').length).toBeGreaterThanOrEqual(1);
    expect(within(region).getByText('Box 14b gap')).toBeTruthy();
    expect(within(region).getByText(/ledger adjustment/i)).toBeTruthy();
    expect(within(region).queryByText(/Or classify individual imported checks/)).toBeNull();
  });

  it('offers automatic clearing of stale check-level reviews when starting a whole-balance review', async () => {
    mocks.list.mockResolvedValue({
      data: {
        ...baseWorkspace,
        employees: [
          {
            ...baseWorkspace.employees[0],
            sources: [
              {
                source_scope: 'historical_balance',
                source_id: 99,
                label: 'Historical YTD balance #99 (through 2026-08-14)',
                through_pay_date: '2026-08-14',
                gross_pay: 5200,
                reported_tips: 1200,
                overtime_info: 'Over Time / 6.00 hrs',
                native_cash_tips_reported: null,
                native_qualified_overtime_compensation: null,
                effective_cash_tips_reported: 0,
                effective_qualified_overtime_compensation: 0,
                uses_unresolved_tip_fallback: false,
                needs_tip_review: true,
                needs_overtime_review: true,
                has_paycheck_classifications: true,
                requires_balance_review: true,
                coverage_note: 'This applied bridge includes 1 ledger adjustment. Review the full current historical YTD balance.',
                status: 'stale',
                current_source_digest: 'b'.repeat(64),
                classification: null,
                paychecks: [
                  {
                    source_scope: 'historical_paycheck',
                    source_id: 101,
                    label: 'Imported check qb-1 · 2026-08-14',
                    pay_date: '2026-08-14',
                    gross_pay: 5000,
                    reported_tips: 1000,
                    overtime_info: 'Over Time / 6.00 hrs',
                    native_cash_tips_reported: null,
                    native_qualified_overtime_compensation: null,
                    effective_cash_tips_reported: 0,
                    effective_qualified_overtime_compensation: 0,
                    uses_unresolved_tip_fallback: false,
                    needs_tip_review: true,
                    needs_overtime_review: true,
                    status: 'stale',
                    current_source_digest: 'c'.repeat(64),
                    classification: {
                      id: 55,
                      company_id: 7,
                      employee_id: 11,
                      tax_year: 2026,
                      source_scope: 'historical_paycheck',
                      payroll_item_id: null,
                      historical_paycheck_id: 101,
                      historical_employee_ytd_balance_id: null,
                      cash_tips_reported: 1000,
                      qualified_overtime_compensation: null,
                      classification_method: 'pos_tender_reconciliation',
                      classification_method_label: 'POS tender & tip-out reconciliation',
                      evidence_reference: 'Prior check review',
                      source_evidence_digest: 'd'.repeat(64),
                      stale: true,
                      reviewed_by: { id: 1, name: 'Reviewer', role: 'admin' },
                      reviewed_at: '2026-10-01T00:00:00Z',
                    },
                  },
                ],
              },
            ],
          },
        ],
      },
    });
    mocks.upsert.mockResolvedValue({ data: { id: 10 } });

    mount();

    const region = screen.getByRole('region', { name: 'Box 12 TP & TT classifications' });
    await within(region).findByText('Sample Worker');

    fireEvent.click(within(region).getByRole('button', { name: 'Enter review' }));
    const dialog = screen.getByRole('dialog', { name: 'Record Box 12 classification' });
    const clearCheckbox = within(dialog).getByRole('checkbox', { name: /Automatically clear 1 stale check-level review/i });
    expect((clearCheckbox as HTMLInputElement).checked).toBe(true);

    fireEvent.change(within(dialog).getByLabelText('Box 12 TP — Cash tips ($)'), { target: { value: '1200.00' } });
    fireEvent.change(within(dialog).getByLabelText('Box 12 TT — Qualified OT ($)'), { target: { value: '0.00' } });
    fireEvent.change(within(dialog).getByLabelText('Classification method'), { target: { value: 'pos_tender_reconciliation' } });
    fireEvent.change(within(dialog).getByLabelText('Evidence reference'), { target: { value: 'Full bridge reconciliation after adjustment' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save classification' }));

    await waitFor(() => expect(mocks.upsert).toHaveBeenCalledWith(7, {
      tax_year: 2026,
      employee_id: 11,
      source_scope: 'historical_balance',
      payroll_item_id: null,
      historical_paycheck_id: null,
      historical_employee_ytd_balance_id: 99,
      cash_tips_reported: '1200.00',
      qualified_overtime_compensation: '0.00',
      classification_method: 'pos_tender_reconciliation',
      evidence_reference: 'Full bridge reconciliation after adjustment',
      expected_source_digest: 'b'.repeat(64),
      replace_paycheck_classifications: true,
    }));
  });
});

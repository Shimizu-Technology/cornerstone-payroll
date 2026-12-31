// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ImportModal } from './ImportModal';
import type { ImportPreviewResponse, ImportPreviewRow } from '@/services/api';

vi.mock('@/services/api', async original => ({
  ...await original<typeof import('@/services/api')>(),
  payrollIntakeImportsApi: { list: vi.fn().mockResolvedValue({ imports: [] }) },
  payrollItemsApi: { list: vi.fn().mockResolvedValue({ payroll_items: [] }) },
}));

const avery = {
  source_row_id: 1, employee_id: 1, employee_name: 'Avery Server', employment_type: 'hourly', pay_rate: 10, confidence: 0.85, matched_name: 'Avery Server',
  regular_hours: 40, overtime_hours: 0, total_hours: 40, pdf_employee_name: 'Server, Avery', total_tips: 0, tip_pool: null, loan_deduction: 0, overwrite_required: true,
  hand_edited_hours: { saved_regular_hours: '30', source_regular_hours: '40', saved_overtime_hours: '0', source_overtime_hours: '0' },
} as unknown as ImportPreviewRow;
const ownerPay = { change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '4000.00' } as const;

function preview(overrides: Partial<ImportPreviewResponse> = {}): ImportPreviewResponse {
  return {
    import_id: 30,
    source_package: { id: 1, package_id: 'abcdef123456', package_revision: 3, package_schema_version: '1', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [] },
    portal_source: { selection_id: 5, submission_id: 20, revision: 2, period_id: 90, current: true, no_changes: false, changes: [
      { kind: 'wage_change', label: 'Raise', employee_name: 'Avery Server', new_wage: '20.00', wage_per: 'hour', answer: { status: 'approved', starts_on: '2026-11-02' } },
      { kind: 'wage_change', label: 'Raise', employee_name: 'Blake Server', new_wage: '30.00', wage_per: 'hour', answer: { status: 'declined', reason: 'Not yet' } },
    ] },
    preview: {
      matched: [{ ...avery, overwrite_required: false, hand_edited_hours: undefined }], unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [],
      pdf_count: 1, excel_count: 0, matched_count: 1, can_apply: true, tips_paid_out_from_tips: false,
      source_rows: [{ id: 1, position: 1, source_employee_name: 'Server, Avery', employee_id: 1, row_kind: 'matched', disposition: 'pending', errors: [], warnings: [] }],
    },
    ...overrides,
  };
}
const open = (data: ImportPreviewResponse) => render(<MemoryRouter><ImportModal open payPeriodId={9} companyId={7} initialPreview={data} onOpenChange={vi.fn()} onImportComplete={vi.fn()} /></MemoryRouter>);
const apply = () => screen.getByRole('button', { name: /Apply Import/ }) as HTMLButtonElement;
const goToIt = () => screen.getByRole('button', { name: /^Go to it/ });

beforeEach(() => { vi.clearAllMocks(); });
afterEach(cleanup);

it('takes staff to each box that keeps Apply grey, one after the other', () => {
  const data = preview();
  data.preview.matched = [avery];
  data.preview.low_confidence_matches = [{ source: 'Revel hours', source_name: 'Server, Avery', employee_id: 1, employee_name: 'Avery Server', confidence: 0.85 }];
  open(data);
  for (const [words, more] of [
    ['I reviewed these suggestions and they point to the correct employees.', ', and 2 more to do after that'],
    ['Replace existing hours, tips and direct loan deductions', ', and 1 more to do after that'],
    ['Replace the hand-entered hours with the Revel hours above.', ''],
  ]) {
    expect(apply().disabled).toBe(true);
    expect(screen.getByText(`Apply is off: “${words}” isn’t ticked${more}.`)).toBeTruthy();
    fireEvent.click(goToIt());
    const box = document.activeElement as HTMLInputElement;
    expect(box.type).toBe('checkbox');
    expect(box.closest('label')!.textContent).toContain(words);
    fireEvent.click(box);
  }
  expect(apply().disabled).toBe(false);
  expect(screen.queryByRole('button', { name: /^Go to it/ })).toBeNull();
});

it('goes to the client’s change that still needs an answer before the box can be ticked', () => {
  open(preview({ client_change_prefill: { submission_id: 20, revision: 2, rows: [ownerPay] } }));
  expect(screen.getByText('Apply is off: “I checked the pay, hours and vacation from the client’s changes, including any edits above.” isn’t ticked.')).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Pay for Morgan Owner this period'), { target: { value: '' } });
  expect(screen.getByText('Apply is off: the client’s change for Morgan Owner still needs an answer.')).toBeTruthy();
  fireEvent.click(goToIt());
  expect((document.activeElement as HTMLInputElement).value).toBe('');
  expect(document.activeElement?.closest('[data-client-change="0"]')).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Pay for Morgan Owner this period'), { target: { value: '4000.00' } });
  fireEvent.click(goToIt());
  fireEvent.click(document.activeElement!);
  expect(apply().disabled).toBe(false);
});

it('goes to the week buttons when the hours are filled in and only the week is missing', () => {
  const hours = { change_index: 0, kind: 'extra_hours', employee_id: 1, employee_name: 'Avery Server', hours: '6.5', extra_hours_mode: 'workweek', employee_wage_rate_id: 7, wage_rate_label: 'Primary', wage_rate: '20.0',
    workweeks: [{ index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' }, { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' }] } as const;
  open(preview({ client_change_prefill: { submission_id: 20, revision: 2, rows: [{ ...hours, workweeks: [...hours.workweeks] }] } }));
  fireEvent.click(goToIt());
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Week 1 (Jun 14–20)' }));
});

it('says what was decided about each raise, and uses plain words for the client’s files', () => {
  open(preview());
  const list = screen.getByRole('region', { name: 'Portal change checklist' });
  expect(within(list).getByText('Approved, starting Nov 2, 2026')).toBeTruthy();
  expect(within(list).getByText('Declined: Not yet')).toBeTruthy();
  expect(within(list).getByText(/Nothing you do here changes what the client sent\./)).toBeTruthy();
  expect(screen.getByText('1 file saved and checked')).toBeTruthy();
  expect(screen.getByText('· reference abcdef12')).toBeTruthy();
  expect(document.body.textContent).not.toMatch(/retained|submission|evidence|revision/i);
});

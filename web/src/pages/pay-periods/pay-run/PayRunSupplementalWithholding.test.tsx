// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { useState } from 'react';
import { afterEach, expect, it, vi } from 'vitest';
import type { PayPeriod } from '@/types';
import { PayRunSupplementalWithholding } from './PayRunSupplementalWithholding';
import { applySavedPayPeriodMetadata } from './payRunSupport';

const mocks = vi.hoisted(() => ({ setMethod: vi.fn() }));
vi.mock('@/services/api', () => ({ payPeriodsApi: { setSupplementalWithholdingMethod: mocks.setMethod } }));
afterEach(() => { cleanup(); mocks.setMethod.mockReset(); });

function bonusRun(overrides: Partial<PayPeriod> = {}): PayPeriod {
  return {
    id: 9, company_id: 3, status: 'calculated', run_purpose: 'bonus', pay_date: '2026-11-20',
    supplemental_withholding: {
      run_purpose: 'bonus', method_choice: true, flat_rate: '0.22', editable: true,
      resolution: { method: 'flat_rate', source: 'firm', source_label: 'Firm default', since: '2026-01-01' },
      guam_confirmation: { confirmed: false, message: "Guam DRT hasn't confirmed this treatment yet." },
    },
    payroll_items: [
      { id: 1, employee_name: 'Juniper Moss', supplemental_withholding: { method_used: 'flat_rate', requested_method: 'flat_rate',
        withholding: '55.0', mandatory_withholding: '0.0',
        lines: [ 'Flat 22% of $250.00 = $55.00. Eligible: income tax withheld from regular pay on 2026-11-06.' ] } },
      { id: 2, employee_name: 'Rowan Pike', supplemental_withholding: null },
    ],
    ...overrides,
  } as unknown as PayPeriod;
}

// Stands in for PayPeriodDetail: applies the saved run before reloading, and
// lets a test move the run on (say, to approved) the way the workspace would.
let moveRun: (run: PayPeriod) => void = () => {};
function Harness({ initial, reloadResult }: { initial: PayPeriod; reloadResult: () => Promise<string> }) {
  const [run, setRun] = useState<PayPeriod>(initial);
  moveRun = setRun;
  return <PayRunSupplementalWithholding key={run.id} payPeriod={run} canEdit onChanged={(saved) => {
    if (saved) setRun((previous) => applySavedPayPeriodMetadata(previous, saved)!);
    return reloadResult();
  }} />;
}

function saveMethod(value: string, reason: string) {
  fireEvent.click(screen.getByRole('button', { name: 'Change method for this run' }));
  fireEvent.change(screen.getByLabelText('Method for this run'), { target: { value } });
  fireEvent.change(screen.getByLabelText('Reason'), { target: { value: reason } });
  fireEvent.click(screen.getByRole('button', { name: 'Save method' }));
}

it('shows the method, where it came from, the Guam note and each employee line', () => {
  render(<PayRunSupplementalWithholding payPeriod={bonusRun()} canEdit onChanged={() => {}} />);

  expect(screen.getByRole('heading').textContent).toBe('Bonus withholding: Flat rate 22% (firm default since 2026-01-01)');
  expect(screen.getByText("Guam DRT hasn't confirmed this treatment yet.")).toBeTruthy();
  const list = screen.getByRole('list', { name: 'Withholding method by employee' });
  expect(list.textContent).toContain('Juniper Moss');
  expect(list.textContent).toContain('Flat 22% of $250.00 = $55.00.');
  expect(list.textContent).not.toContain('Rowan Pike');
});

it('changes the run method with a required reason and reloads', async () => {
  mocks.setMethod.mockResolvedValue({ pay_period: { id: 9, status: 'draft' } });
  const onChanged = vi.fn();
  render(<PayRunSupplementalWithholding payPeriod={bonusRun()} canEdit onChanged={onChanged} />);

  fireEvent.click(screen.getByRole('button', { name: 'Change method for this run' }));
  expect(screen.getByText('Changing the method returns this run to draft. Calculate it again afterwards.')).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Method for this run'), { target: { value: 'aggregate' } });
  expect((screen.getByRole('button', { name: 'Save method' }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Closer to actual for low-wage staff' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save method' }));

  await waitFor(() => expect(onChanged).toHaveBeenCalled());
  expect(mocks.setMethod).toHaveBeenCalledWith(9, 3, 'aggregate', 'Closer to actual for low-wage staff');
  // The saved run is handed back so the workspace leaves calculated status.
  expect(onChanged).toHaveBeenCalledWith({ id: 9, status: 'draft' });
});

it('shows the saved method, back in draft, and offers a retry when the reload after saving fails', async () => {
  const saved = bonusRun().supplemental_withholding!;
  mocks.setMethod.mockResolvedValue({ pay_period: { id: 9, status: 'draft', supplemental_withholding: { ...saved,
    resolution: { method: 'aggregate', source: 'run', source_label: 'Set on this run', reason: 'Closer', set_by: 'Dafne' } } } });
  const reloadResult = vi.fn().mockResolvedValueOnce('failed').mockResolvedValueOnce('loaded');
  render(<Harness initial={bonusRun()} reloadResult={reloadResult} />);

  saveMethod('aggregate', 'Closer');

  // The method change remounts nothing, so the retry survives a failed reload.
  expect((await screen.findByRole('alert')).textContent).toContain("The method was saved and the run is back in draft, but the pay run didn\u2019t reload.");
  expect(screen.getByRole('heading').textContent).toBe('Bonus withholding: Aggregate with regular pay (set on this run by Dafne: Closer)');
  // The old flat-rate lines are from the last calculation, so a draft hides them.
  expect(screen.queryByRole('list', { name: 'Withholding method by employee' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Reload pay run' }));
  await waitFor(() => expect(screen.queryByRole('alert')).toBeNull());
  expect(reloadResult).toHaveBeenCalledTimes(2);
});

it('drops the failed-reload notice and the change control once the run is approved', async () => {
  const saved = bonusRun().supplemental_withholding!;
  const runOverride = { ...saved, resolution: { method: 'aggregate' as const, source: 'run' as const, source_label: 'Set on this run', reason: 'Closer', set_by: 'Dafne' } };
  mocks.setMethod.mockResolvedValue({ pay_period: { id: 9, status: 'draft', supplemental_withholding: runOverride } });
  render(<Harness initial={bonusRun()} reloadResult={() => Promise.resolve('failed')} />);

  saveMethod('aggregate', 'Closer');
  await screen.findByRole('alert');

  // Calculate and Approve happen elsewhere in the workspace, not through this panel.
  act(() => moveRun(bonusRun({ status: 'approved', supplemental_withholding: { ...runOverride, editable: false } })));
  expect(screen.queryByRole('alert')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Change method for this run' })).toBeNull();
  expect(screen.getByRole('list', { name: 'Withholding method by employee' })).toBeTruthy();
});

it('drops the failed-reload notice when the run reloads some other way, still in draft', async () => {
  const saved = bonusRun().supplemental_withholding!;
  const runOverride = { ...saved, resolution: { method: 'aggregate' as const, source: 'run' as const, source_label: 'Set on this run', reason: 'Closer', set_by: 'Dafne' } };
  mocks.setMethod.mockResolvedValue({ pay_period: { id: 9, status: 'draft', supplemental_withholding: runOverride } });
  render(<Harness initial={bonusRun()} reloadResult={() => Promise.resolve('failed')} />);

  saveMethod('aggregate', 'Closer');
  await screen.findByRole('alert');

  // A refresh elsewhere in the workspace loads the same draft run again.
  act(() => moveRun(bonusRun({ status: 'draft', supplemental_withholding: runOverride })));
  expect(screen.queryByRole('alert')).toBeNull();
  expect(screen.getByRole('button', { name: 'Change method for this run' })).toBeTruthy();
});

it('says only that the reload failed when a save leaves the run calculated', async () => {
  const runOverride = { ...bonusRun().supplemental_withholding!, resolution: { method: 'flat_rate' as const, source: 'run' as const, source_label: 'Set on this run', reason: 'Same', set_by: 'Dafne' } };
  mocks.setMethod.mockResolvedValue({ pay_period: { id: 9, status: 'calculated', supplemental_withholding: runOverride } });
  render(<Harness initial={bonusRun({ supplemental_withholding: runOverride })} reloadResult={() => Promise.resolve('failed')} />);

  saveMethod('flat_rate', 'Same');
  expect((await screen.findByRole('alert')).textContent).toContain("The method was saved, but the pay run didn\u2019t reload.");
});

it('names a run override and hides the control when the run is locked or the user cannot edit', () => {
  const run = bonusRun();
  run.supplemental_withholding = { ...run.supplemental_withholding!, editable: false,
    resolution: { method: 'aggregate', source: 'run', source_label: 'Set on this run', reason: 'Year-end bonus', set_by: 'Dafne' } };
  render(<PayRunSupplementalWithholding payPeriod={run} canEdit onChanged={() => {}} />);

  expect(screen.getByRole('heading').textContent).toBe('Bonus withholding: Aggregate with regular pay (set on this run by Dafne: Year-end bonus)');
  expect(screen.queryByRole('button', { name: 'Change method for this run' })).toBeNull();
});

it('renders nothing for a regular run without a bonus over the limit', () => {
  const run = bonusRun({ supplemental_withholding: null });
  run.payroll_items = run.payroll_items!.map((item) => ({ ...item, supplemental_withholding: null }));
  const { container } = render(<PayRunSupplementalWithholding payPeriod={run} canEdit onChanged={() => {}} />);
  expect(container.innerHTML).toBe('');
});

it('shows only the method lines on a regular run whose bonus crossed the limit', () => {
  render(<PayRunSupplementalWithholding payPeriod={bonusRun({ supplemental_withholding: null })} canEdit onChanged={() => {}} />);
  expect(screen.getByRole('heading').textContent).toBe('Bonus withholding over the $1 million limit');
  expect(screen.getByRole('list', { name: 'Withholding method by employee' }).textContent).toContain('Juniper Moss');
  expect(screen.queryByRole('button')).toBeNull();
});

it('follows the reloaded run after a successful save, so approval hides the change control', async () => {
  const saved = bonusRun().supplemental_withholding!;
  const runOverride = { ...saved, resolution: { method: 'flat_rate' as const, source: 'run' as const, source_label: 'Set on this run', reason: 'Same', set_by: 'Dafne' } };
  mocks.setMethod.mockResolvedValue({ pay_period: { id: 9, status: 'draft', supplemental_withholding: runOverride } });
  const onChanged = vi.fn().mockResolvedValue('loaded');
  const { rerender } = render(<PayRunSupplementalWithholding payPeriod={bonusRun()} canEdit onChanged={onChanged} />);

  fireEvent.click(screen.getByRole('button', { name: 'Change method for this run' }));
  fireEvent.change(screen.getByLabelText('Method for this run'), { target: { value: 'flat_rate' } });
  fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Same' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save method' }));
  await waitFor(() => expect(onChanged).toHaveBeenCalled());

  // The run is approved later in the same view: the server now says it isn't editable.
  rerender(<PayRunSupplementalWithholding payPeriod={bonusRun({ status: 'approved', supplemental_withholding: { ...runOverride, editable: false } })} canEdit onChanged={onChanged} />);
  expect(screen.queryByRole('button', { name: 'Change method for this run' })).toBeNull();
});

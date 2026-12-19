// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { formatMoney } from './format';
import type { W4Copy } from './w4-contracts';
import { W4References } from './w4-worksheets';

// Read at test time: the staging image builds web/ on its own, without api/.
function readIrsCopy(year: number): W4Copy {
  return JSON.parse(readFileSync(join(import.meta.dirname, `../../../api/lib/assets/irs_form_w4_${year}_text.json`), 'utf8')) as W4Copy;
}

afterEach(cleanup);

function deductionsWorksheet(copy: W4Copy) {
  const onUseDeductions = vi.fn();
  render(<W4References copy={copy} active="adjustments" nra={false} disabled={false}
    onUseJobs={vi.fn()} onUseDeductions={onUseDeductions} />);
  const fill = (label: RegExp, value: string) => fireEvent.change(screen.getByLabelText(label), { target: { value } });
  return { fill, onUseDeductions, useAmount: screen.getByRole<HTMLButtonElement>('button', { name: 'Use amount in Step 4(b)' }) };
}

describe.each([2026, 2027])('Form W-4 (%i) worksheets', (year) => {
  const copy = readIrsCopy(year);

  it('waits for Line 11 before applying a positive Line 10 and accepts an explicit zero', () => {
    const { fill, onUseDeductions, useAmount } = deductionsWorksheet(copy);
    fill(/^6c\. Home mortgage interest/, '30000');
    fill(/^8a\. Enter your total income/, '32000');
    fill(/^9\. Enter/, '640600');

    expect(screen.getByRole('status', { name: /^10\./ }).textContent).toBe('$30,000.00');
    expect(screen.queryByRole('status', { name: /^14\./ })).toBeNull();
    expect(screen.queryByRole('status', { name: /^15\./ })).toBeNull();
    expect(useAmount.disabled).toBe(true);
    expect(screen.getByText(/enter the standard deduction on line 11/i)).toBeTruthy();

    fill(/^11\. Standard deduction/, '0');
    expect(useAmount.disabled).toBe(false);
    fireEvent.click(useAmount);
    expect(onUseDeductions).toHaveBeenLastCalledWith('30000.00');
    // Reports what the button filled in; never phrased as an instruction to choose the amount.
    expect(screen.getByText('Step 4(b) is now $30,000.00.')).toBeTruthy();
  });

  it('skips Line 9 and uses zero for Line 10 when Line 4 is greater than Line 8a', () => {
    const { fill, onUseDeductions, useAmount } = deductionsWorksheet(copy);
    fill(/^3a\. Enter/, '6000');
    fill(/^6c\. Home mortgage interest/, '30000');
    fill(/^8a\. Enter your total income/, '6000');
    expect(useAmount.disabled).toBe(true);

    fill(/^8a\. Enter your total income/, '5000');
    expect(screen.getByRole('status', { name: /^10\./ }).textContent).toBe('$0.00');
    expect(useAmount.disabled).toBe(false);
    fireEvent.click(useAmount);
    expect(onUseDeductions).toHaveBeenLastCalledWith('6000.00');
  });

  it('shows the edition’s wage table values and applies the jobs worksheet result', () => {
    const onUseJobs = vi.fn();
    render(<W4References copy={copy} active="jobs" nra={false} disabled={false}
      onUseJobs={onUseJobs} onUseDeductions={vi.fn()} />);
    const [amount] = copy.tables[0].rows[0].values;
    const firstRow = screen.getAllByRole('row')[1];
    expect(firstRow.textContent).toContain(amount === null ? 'Pending IRS amount' : formatMoney(String(amount)));

    fireEvent.change(screen.getByLabelText(/^1\. Two jobs/), { target: { value: '1200' } });
    fireEvent.change(screen.getByLabelText(/^3\. Enter the number/), { target: { value: '12' } });
    fireEvent.click(screen.getByRole('button', { name: 'Use amount in Step 4(c)' }));
    expect(onUseJobs).toHaveBeenCalledWith('100.00');
  });
});

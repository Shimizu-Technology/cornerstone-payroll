// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { formatMoney } from './format';
import { w4CreditsHeading, w4PageLayout, type W4Copy } from './w4-contracts';
import { IrsText, W4References } from './w4-worksheets';

// Read at test time: the staging image builds web/ on its own, without api/.
function readIrsCopy(year: number): W4Copy {
  return JSON.parse(readFileSync(join(import.meta.dirname, `../../../api/lib/assets/irs_form_w4_${year}_text.json`), 'utf8')) as W4Copy;
}

afterEach(cleanup);

function deductionsWorksheet(copy: W4Copy) {
  const onUseDeductions = vi.fn();
  render(<W4References copy={copy} year={copy.credits_worksheet ? 2027 : 2026} active="adjustments" nra={false} disabled={false}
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
    render(<W4References copy={copy} year={year} active="jobs" nra={false} disabled={false}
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

const copy = readIrsCopy(2026);
const copy2027 = readIrsCopy(2027);

it('keeps the 2026 form’s Step 3 wording, $2,200 multiplier and page anchors', () => {
  expect(w4CreditsHeading(2026)).toBe('Step 3 · Claim dependent and other credits');
  expect(copy.credits.step3_children_credit).toBe('(a) Multiply the number of qualifying children under age 17 by $2,200');
  expect(copy.credits.w4_dependent_credit).toBe('Add the amounts from Steps 3(a) and 3(b), plus the amount for other credits. Enter the total here');
  expect(copy.credits_worksheet).toBeUndefined();
  render(<W4References copy={copy} year={2026} active="credits" nra={false} disabled={false} onUseJobs={vi.fn()} onUseDeductions={vi.fn()} />);
  expect(document.getElementById('w4-irs-page-2')?.textContent).toBe('Form W-4 instructions (page 2)');
  expect(document.getElementById('w4-irs-page-3')?.textContent).toBe('Multiple Jobs Worksheet (page 3)');
  expect(document.getElementById('w4-irs-page-4')?.textContent).toBe('Deductions Worksheet and privacy notice (page 4)');
  expect(document.getElementById('w4-irs-page-5')?.textContent).toBe('Multiple Jobs Worksheet tables (page 5)');
  expect(screen.queryByRole('region', { name: /Credits Worksheet/ })).toBeNull();
});

it('uses the 2027 form’s Credits heading, $2,300 multiplier, Credits Worksheet and shifted pages', () => {
  expect(w4CreditsHeading(2027)).toBe('Step 3 · Credits');
  expect(copy2027.credits.step3_children_credit).toBe('(a) Multiply the number of qualifying children under age 17 by $2,300');
  expect(copy2027.credits.w4_dependent_credit).toContain('Otherwise, use the Credits Worksheet on pages 5 and 6');
  expect(copy2027.credits.w4_dependent_credit).not.toContain('plus the amount for other credits');
  expect(copy2027.adjustments.w4_step4a_other_income).toContain('This may include self-employment, interest, dividends, and retirement income');
  expect(copy2027.exempt).toContain('for 2027');

  render(<W4References copy={copy2027} year={2027} active="credits" nra={false} disabled={false} onUseJobs={vi.fn()} onUseDeductions={vi.fn()} />);
  const credits = screen.getByRole('region', { name: 'Step 3—Credits Worksheet (Keep for your records.)' });
  expect(credits.textContent).toContain('16. Add lines 2, 4, 6, 7, 9, 11, 13, 14, and 15. Enter the result here and in Step 3 of Form W-4');
  expect(document.getElementById('w4-irs-page-3')?.textContent).toBe('Form W-4 instructions (pages 3 and 4)');
  expect(document.getElementById('w4-irs-page-5')?.textContent).toBe('Credits Worksheet (pages 5 and 6)');
  expect(document.getElementById('w4-irs-page-7')?.textContent).toBe('Deductions Worksheet and privacy notice (page 7)');
  expect(document.getElementById('w4-irs-page-8')?.textContent).toBe('Multiple Jobs Worksheet tables (page 8)');
  expect(document.getElementById('w4-irs-page-2')).toBeNull();
});

it('links each edition’s page references to its own sections', () => {
  render(<p><IrsText text={copy2027.credits.w4_dependent_credit} nra={false} pages={w4PageLayout(2027)} /></p>);
  expect(screen.getByRole('link', { name: 'pages 5 and 6' }).getAttribute('href')).toBe('#w4-irs-page-5');
  cleanup();
  render(<p><IrsText text={copy2027.filing.skip} nra={false} pages={w4PageLayout(2027)} /></p>);
  expect(screen.getByRole('link', { name: 'pages 3 and 4' }).getAttribute('href')).toBe('#w4-irs-page-3');
  cleanup();
  render(<p><IrsText text={copy.jobs.b} nra={false} /></p>);
  expect(screen.getByRole('link', { name: 'page 3' }).getAttribute('href')).toBe('#w4-irs-page-3');
});

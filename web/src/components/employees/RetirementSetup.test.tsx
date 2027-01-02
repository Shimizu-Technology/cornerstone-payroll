// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import type { Employee } from '@/types';
import { RetirementSetup } from './RetirementSetup';

vi.mock('./EmployeeRetirementElectionPanel', () => ({ EmployeeRetirementElectionPanel: () => <div id="retirement-plan" tabIndex={-1}>Each paycheck settings</div> }));
vi.mock('./EmployeeRetirementYearPanel', () => ({ EmployeeRetirementYearPanel: () => <div id="retirement-year-evidence" tabIndex={-1}>Yearly check settings</div> }));
afterEach(cleanup);

const show = (employee: Partial<Employee>, hash = '') => render(<MemoryRouter initialEntries={[`/companies/7/employees/30/pay-setup${hash}`]}>
  <RetirementSetup employee={{ id: 30, ...employee } as Employee} onSaved={vi.fn()} />
</MemoryRouter>).container.querySelector('details')!;

it('stays closed, with one answer, for someone with no plan, and still opens', async () => {
  const details = show({ retirement_rate: 0 });
  expect(details.open).toBe(false);
  expect(screen.getByText('Not in a retirement plan')).toBeTruthy();
  await userEvent.click(screen.getByText('Show or set up'));
  expect(details.open).toBe(true);
});

it('is open for someone in a plan', () => {
  expect(show({ retirement_rate: 0.05 }).open).toBe(true);
  expect(screen.getByText('5% of pay before tax each payroll')).toBeTruthy();
});

it('opens at the part a payroll problem links to, even with no plan', () => {
  expect(show({ retirement_rate: 0 }, '#retirement-year-evidence').open).toBe(true);
  expect(document.activeElement?.id).toBe('retirement-year-evidence');
});

// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it } from 'vitest';
import { RaiseNotApplied } from './RaiseNotApplied';

afterEach(cleanup);

it('flags only the person whose raise waits, and links to where it is decided', () => {
  const payPeriod = { client_raises_waiting: [{ employee_id: 4, period_id: 31 }] };
  const { container } = render(<MemoryRouter>
    <RaiseNotApplied payPeriod={payPeriod} companyId={7} employeeId={4} name="Avery Sample" />
    <RaiseNotApplied payPeriod={payPeriod} companyId={7} employeeId={5} name="Blake Sample" />
  </MemoryRouter>);
  const link = screen.getByRole('link', { name: 'Raise asked for, not applied: decide Avery Sample’s raise' });
  expect(link.getAttribute('href')).toBe('/companies/7/payroll-submissions/31#next-step');
  expect(container.querySelectorAll('a')).toHaveLength(1);
});

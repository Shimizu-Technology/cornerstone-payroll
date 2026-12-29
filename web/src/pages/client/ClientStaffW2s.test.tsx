// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { ClientStaffW2s } from './ClientStaffW2s';

const company = vi.hoisted(() => ({ appOn: true, viewOnly: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeOrganizationName: 'Tasa Bookkeeping', activeCompanyId: 7,
  activeCompany: { id: 7, name: 'Harbor Finch Kitchen', employee_portal_enabled: company.appOn, client_view_only: company.viewOnly },
}) }));
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({ ready: true, contact: { firm_name: 'Tasa Bookkeeping', support_phone: '(671) 555-0100', support_email: null } }) }));
afterEach(() => { cleanup(); company.appOn = true; company.viewOnly = false; });

function card(): HTMLElement {
  return screen.getByRole('heading', { name: 'Your staff’s W-2s' }).closest('[id="staff-w2s"]') as HTMLElement;
}

it('says who prepares the W-2s, when they are due, and where staff see theirs in the app', () => {
  render(<MemoryRouter><ClientStaffW2s today="2026-12-29" /></MemoryRouter>);
  const text = card().textContent;
  expect(text).toContain('Tasa Bookkeeping makes your staff’s W-2GU forms (the Guam W-2) from the payroll it runs for you, unless you agreed to file them yourself.');
  expect(text).toMatch(/The 2026 forms are due to your staff by Mon.*Feb.* 1, 2027\./);
  expect(text).toContain('January 31 falls on a weekend this time');
  expect(text).toContain('In the employee app, under Tax forms.');
  expect(screen.getByRole('button', { name: 'Ask Tasa Bookkeeping' })).toBeTruthy();
});

it('says staff don’t see theirs online when the employee app is off, and a viewer gets the firm’s number', () => {
  company.appOn = false;
  company.viewOnly = true;
  render(<MemoryRouter><ClientStaffW2s today="2027-03-01" /></MemoryRouter>);
  const text = card().textContent;
  expect(text).toMatch(/The 2027 forms are due to your staff by Mon.*Jan.* 31, 2028\./);
  expect(text).not.toContain('weekend');
  expect(text).toContain('Your company doesn’t use the employee app');
  expect(screen.queryByRole('button', { name: /Ask/ })).toBeNull();
  expect(text).toContain('(671) 555-0100');
});

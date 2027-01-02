// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { ClientStaffW2s } from './ClientStaffW2s';

const company = vi.hoisted(() => ({ appOn: true, viewOnly: false, loading: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeOrganizationName: 'Tasa Bookkeeping', activeCompanyId: 7,
  activeCompany: company.loading ? null : { id: 7, name: 'Harbor Finch Kitchen', employee_portal_enabled: company.appOn, client_view_only: company.viewOnly },
}) }));
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({ ready: true, contact: { firm_name: 'Tasa Bookkeeping', support_phone: '(671) 555-0100', support_email: null } }) }));
afterEach(() => { cleanup(); company.appOn = true; company.viewOnly = false; company.loading = false; });

function card(): HTMLElement {
  return screen.getByRole('heading', { name: 'Your staff’s W-2s' }).closest('[id="staff-w2s"]') as HTMLElement;
}

it('says who prepares the W-2s, when they are due, and where staff see theirs in the app', () => {
  render(<MemoryRouter><ClientStaffW2s today="2026-12-29" /></MemoryRouter>);
  const text = card().textContent;
  // True whoever files: the firm, another provider, or nobody when no forms are needed.
  expect(text).toContain('Tasa Bookkeeping prepares them from the payroll it runs for you, unless you agreed on something else. W-2s are made only for a year when you had W-2 employees. Contractors get a 1099-NEC instead. Not sure? Ask Tasa Bookkeeping.');
  expect(text).toMatch(/The 2026 forms are due to your staff by Mon.*Feb.* 1, 2027\./);
  expect(text).toContain('January 31 falls on a weekend this time');
  // True whether or not this employer shows tax forms in the app.
  expect(text).toContain('In the employee app, under Tax forms, if your company shows tax forms there. If not, ask Tasa Bookkeeping how they reach your staff.');
  expect(screen.getByRole('button', { name: 'Ask Tasa Bookkeeping' })).toBeTruthy();
});

it('says staff don’t see theirs online when the employee app is off, and a viewer can ask the firm', () => {
  company.appOn = false;
  company.viewOnly = true;
  render(<MemoryRouter><ClientStaffW2s today="2027-08-01" /></MemoryRouter>);
  const text = card().textContent;
  expect(text).toMatch(/The 2027 forms are due to your staff by Mon.*Jan.* 31, 2028\./);
  expect(text).not.toContain('weekend');
  expect(text).toContain('Your company doesn’t use the employee app');
  expect(screen.getByRole('button', { name: 'Ask Tasa Bookkeeping' })).toBeTruthy();
});

it('from February through June still talks about the year just ended', () => {
  render(<MemoryRouter><ClientStaffW2s today="2027-03-01" /></MemoryRouter>);
  const text = card().textContent;
  expect(text).toMatch(/The 2026 forms were due to your staff by Mon.*Feb.* 1, 2027\./);
  expect(text).toContain('January 31 fell on a weekend that year');
});

it('says nothing about the employee app while the company is still loading', () => {
  company.loading = true;
  render(<MemoryRouter><ClientStaffW2s today="2026-12-29" /></MemoryRouter>);
  expect(card().textContent).not.toContain('employee app');
});

it('takes keyboard focus when search opens Reports at it', () => {
  render(<MemoryRouter initialEntries={['/reports#staff-w2s']}><ClientStaffW2s today="2026-12-29" /></MemoryRouter>);
  expect(document.activeElement).toBe(card());
  expect(card().getAttribute('aria-labelledby')).toBeTruthy();
});

// Round 3 testers: search opened Reports part-way down, because the totals above
// this card loaded after it was brought into view and pushed it a screen down.
it('comes back into view once the cards above it have loaded, unless the person has moved on', () => {
  const scroll = vi.fn();
  Element.prototype.scrollIntoView = scroll;
  const page = (settled: boolean) => <MemoryRouter initialEntries={['/reports#staff-w2s']}><ClientStaffW2s today="2026-12-29" settled={settled} /></MemoryRouter>;
  const { rerender } = render(page(false));
  expect(scroll).toHaveBeenCalledTimes(1);
  rerender(page(true));
  expect(scroll).toHaveBeenCalledTimes(2);
  expect(document.activeElement).toBe(card());
  // A later reload of the totals, as when they pick another year, leaves the page where it is.
  rerender(page(false));
  rerender(page(true));
  expect(scroll).toHaveBeenCalledTimes(2);
  cleanup();

  scroll.mockClear();
  const moved = render(page(false));
  fireEvent.wheel(window);
  moved.rerender(page(true));
  expect(scroll).toHaveBeenCalledTimes(1);
});

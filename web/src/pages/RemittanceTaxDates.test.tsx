// @vitest-environment jsdom

import { readFileSync } from 'node:fs';
import path from 'node:path';
import { act, cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ChecksPayments } from './ChecksPayments';
import { RemittanceQueue } from './RemittanceQueue';
import type { RemittanceEstimates } from '@/services/remittance-estimates';
import type { RemittanceQueuePage } from '@/services/remittance-queue';

const { remittance_estimates: estimates } = JSON.parse(
  readFileSync(path.resolve(__dirname, '../../../docs/contracts/fixtures/remittance_estimate.v1.json'), 'utf8'),
) as { remittance_estimates: RemittanceEstimates };
const [draft, federal] = estimates.rows.filter(row => row.tax_deposit_date);
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
let activeCompanyId: number;

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId, activeOrganizationId: 1 }),
}));
vi.mock('@/contexts/AuthContext', () => ({
  useOptionalAuth: () => ({ hasCapability: (capability: string) => capability === 'use_printer_profiles' }),
}));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));

const json = (data: unknown) => new Response(JSON.stringify(data), { headers: { 'Content-Type': 'application/json' } });
const centerBody = (companyId: number) => ({
  payroll_liability_center: {
    company_id: companyId, remittance_estimates_enabled: true, obligations: [], payments: [],
    totals: { calculated_amount: companyId, prepared_amount: 0, paid_amount: 0, outstanding_amount: companyId, overdue_count: 0 },
  },
});
const cutoff = 'Submit in EFTPS by 8 p.m. ET Jan 14, 2027 (11 a.m. ChST Jan 15, 2027)';

function checksResponse(url: string) {
  if (url.endsWith('/admin/payroll_liability_center')) return json(centerBody(activeCompanyId));
  if (url.includes('/admin/payroll_liability_center/estimates')) return json({ remittance_estimates: estimates });
  if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [] });
  return new Response(null, { status: 404 });
}

beforeEach(() => {
  activeCompanyId = 7;
  fetchMock.mockReset();
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

it('labels draft dates, hides acceptance when a firm date exists, and scopes the save request', async () => {
  fetchMock.mockImplementation(async url => {
    if (url.includes('/estimates')) return json({ remittance_estimates: {
      ...estimates, rows: [draft, { ...federal, typed_due_on: '2027-01-12' }],
    } });
    if (url.endsWith('/due_date')) return json(centerBody(7));
    return checksResponse(url);
  });
  render(<MemoryRouter initialEntries={['/checks-payments?tab=taxes-owed']}><ChecksPayments /></MemoryRouter>);
  // Bookkeepers look for printer alignment on this page, so it links to their own printer settings.
  expect(screen.getByRole('link', { name: 'Check printing setup' }).getAttribute('href')).toBe('/check-settings');
  const user = userEvent.setup();
  await user.click(await screen.findByText('Due-date estimates'));
  expect(screen.getByText('Guam DRT hasn’t confirmed the draft rule yet.')).toBeTruthy();
  expect(screen.getByText('Firm due date Jan 12, 2027')).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Use statutory date' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Use firm target' })).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Use draft as firm date' }));
  const request = fetchMock.mock.calls.find(([url]) => url.endsWith('/due_date'))?.[1];
  expect(new Headers(request?.headers).get('X-Company-Id')).toBe('7');
  expect(JSON.parse(String(request?.body))).toEqual({
    payroll_liability_obligation: {
      pay_period_id: 42, authority: draft.authority, due_date: '2027-01-15', tax_date_activation_id: 92,
    },
  });
  expect(screen.getByText(cutoff)).toBeTruthy();
});

it('offers the earlier firm target as the primary federal choice and still offers the statutory date', async () => {
  fetchMock.mockImplementation(async url => url.endsWith('/due_date') ? json(centerBody(7)) : checksResponse(url));
  render(<MemoryRouter initialEntries={['/checks-payments?tab=taxes-owed']}><ChecksPayments /></MemoryRouter>);
  const user = userEvent.setup();
  await user.click(await screen.findByText('Due-date estimates'));
  expect(screen.getByRole('button', { name: 'Use statutory date' })).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Use firm target' }));
  const request = fetchMock.mock.calls.find(([url]) => url.endsWith('/due_date'))?.[1];
  expect(JSON.parse(String(request?.body)).payroll_liability_obligation).toMatchObject({
    due_date: '2027-01-14', authority: federal.authority,
  });
});

it('keeps the new company’s liabilities when date acceptance finishes after switching', async () => {
  let finish!: (response: Response) => void;
  const saved = new Promise<Response>(resolve => { finish = resolve; });
  fetchMock.mockImplementation(async url => url.endsWith('/due_date') ? saved : checksResponse(url));
  const view = render(<MemoryRouter initialEntries={['/checks-payments?tab=taxes-owed']}><ChecksPayments /></MemoryRouter>);
  const user = userEvent.setup();
  await user.click(await screen.findByText('Due-date estimates'));
  await user.click(screen.getByRole('button', { name: 'Use draft as firm date' }));
  expect(fetchMock.mock.calls.some(([url]) => url.endsWith('/due_date'))).toBe(true);

  activeCompanyId = 19;
  view.rerender(<MemoryRouter initialEntries={['/checks-payments?tab=taxes-owed']}><ChecksPayments /></MemoryRouter>);
  await screen.findAllByText('$19.00');
  await act(async () => finish(json(centerBody(7))));
  // Still owed, from the server's totals for company 19.
  expect(screen.getAllByText('$19.00')).toHaveLength(1);
  expect(screen.queryByText('$7.00')).toBeNull();
});

it('shows the EFTPS target, marks accepted draft DRT dates, and keeps queue rows after an enrichment timeout', async () => {
  const queue: RemittanceQueuePage = {
    coverage: [], counts: { confirmed_overdue: 0 }, meta: { next_cursor: null, per_page: 25 },
    data: [federal, { ...draft, typed_due_on: '2027-01-15', firm_date_from_draft_drt: true }].map(row => ({
      ...row, company_id: 7, company_name: 'Synthetic company', status: row.typed_due_on ? 'overdue' : 'unpaid',
      paid_amount: 0, outstanding_amount: 3000,
    })),
  };
  fetchMock.mockResolvedValueOnce(json(queue)).mockResolvedValueOnce(json({
    ...queue, meta: { ...queue.meta, tax_dates_timed_out: true },
    data: queue.data.map(row => ({ ...row, tax_deposit_date: undefined })),
  }));
  render(<MemoryRouter><RemittanceQueue /></MemoryRouter>);
  expect(await screen.findByText(cutoff)).toBeTruthy();
  expect(screen.getByText('Firm target Jan 14, 2027')).toBeTruthy();
  const draftRow = screen.getByRole('heading', { name: draft.authority }).closest('li')!;
  expect(within(draftRow).getByText('From draft DRT rule')).toBeTruthy();
  expect(within(draftRow).queryByText('Confirmed overdue')).toBeNull();
  await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
  expect(await screen.findByText(/Tax deposit dates took too long to load/)).toBeTruthy();
  expect(screen.getByRole('heading', { name: draft.authority })).toBeTruthy();
  expect(screen.getByText('From draft DRT rule')).toBeTruthy();
});

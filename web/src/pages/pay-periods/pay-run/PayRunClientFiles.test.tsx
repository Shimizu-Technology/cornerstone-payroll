// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import type { PayPeriod } from '@/types';
import { PayRunClientFiles } from './PayRunBlockers';

const mocks = vi.hoisted(() => ({ get: vi.fn(), portal: vi.fn() }));
vi.mock('@/services/payrollSubmissions', async original => ({ ...await original<typeof import('@/services/payrollSubmissions')>(), adminPayrollSubmissionsApi: { get: mocks.get } }));
vi.mock('@/components/payroll-submissions/PortalImportAction', () => ({
  PortalImportAction: (props: { period: { pay_period_id: number }; autoOpen?: boolean; onReviewClosed?: () => void }) => {
    mocks.portal(props);
    return <button type="button" onClick={props.onReviewClosed}>Close review</button>;
  },
}));
afterEach(() => { cleanup(); vi.clearAllMocks(); });

const files = { period_id: 9, revision: 2, submission_id: 22, submitted_at: '2024-01-15T00:00:00Z', status: 'waiting', blocks_calculation: false };
const run = { id: 4, company_id: 2, status: 'draft', client_files: files } as unknown as PayPeriod;
const show = (payPeriod: PayPeriod, canEdit = true) => render(<MemoryRouter><PayRunClientFiles payPeriod={payPeriod} canEdit={canEdit} onApplied={vi.fn()} /></MemoryRouter>);

it('opens the client’s files on this run without picking them again', async () => {
  mocks.get.mockResolvedValue({ data: { id: 9, ref: '9', pay_period_id: 4, submissions: [{ id: 22, current: true }] } });
  show(run);
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect(await screen.findByRole('button', { name: 'Close review' })).toBeTruthy();
  expect(mocks.get).toHaveBeenCalledWith('9');
  expect(mocks.portal).toHaveBeenCalledWith(expect.objectContaining({ autoOpen: true, period: expect.objectContaining({ pay_period_id: 4 }) }));
  fireEvent.click(screen.getByRole('button', { name: 'Close review' }));
  expect(screen.getByRole('button', { name: 'Use the client’s files' })).toBeTruthy();
});

it('offers the files only while they wait and the run can still change', () => {
  const view = show({ ...run, client_files: { ...files, status: 'imported' } } as PayPeriod);
  expect(screen.queryByRole('button', { name: 'Use the client’s files' })).toBeNull();
  view.unmount();
  show({ ...run, status: 'approved' } as PayPeriod);
  expect(screen.queryByRole('button', { name: 'Use the client’s files' })).toBeNull();
  cleanup();
  show(run, false);
  expect(screen.queryByRole('button', { name: 'Use the client’s files' })).toBeNull();
  expect(screen.getByRole('link', { name: 'Open pay period files' })).toBeTruthy();
});

it('says why when the files cannot be opened', async () => {
  mocks.get.mockRejectedValue(new Error('You don’t have access to this company.'));
  show(run);
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect((await screen.findByRole('alert')).textContent).toContain('access');
});

it('never opens another payroll’s review: it says the files belong to that payroll and links to it', async () => {
  mocks.get.mockResolvedValue({ data: { id: 9, ref: '9', pay_period_id: 3, submissions: [{ id: 22, current: true }] } });
  show(run);
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect((await screen.findByText(/These files belong to payroll #3/)).textContent).toContain('Use them there');
  expect(screen.getByRole('link', { name: 'Open payroll #3' }).getAttribute('href')).toBe('/companies/2/pay-runs/3');
  expect(mocks.portal).not.toHaveBeenCalled();
});

it('says why the files can’t be used instead of opening a review that can’t work', async () => {
  const warning = 'Payroll #3 for these dates was voided and has no replacement yet.';
  mocks.get.mockResolvedValue({ data: { id: 9, ref: '9', pay_period_id: null, pay_period_link_error: warning, submissions: [{ id: 22, current: true }] } });
  show(run);
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect((await screen.findByRole('alert')).textContent).toBe(warning);
  expect(mocks.portal).not.toHaveBeenCalled();
});

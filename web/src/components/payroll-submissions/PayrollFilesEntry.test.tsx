// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: {
  id: 6,
  payroll_intake_source_types: mocks.enabled ? mocks.sourceTypes : [],
  payroll_intake_primary_portal_source: mocks.primaryFormat,
  portal_payroll_files_enabled: mocks.portalEnabled,
} }) }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => mocks.viewOnly }));
import { MemoryRouter } from 'react-router';
import { PayrollFilesEntry } from './PayrollFilesEntry';
import { currentSubmissionPeriod } from '@/lib/payrollSubmissionFormat';
import type { PeriodSummary } from '@/services/payrollSubmissions';

const mocks = vi.hoisted(() => ({
  list: vi.fn(),
  enabled: true,
  portalEnabled: undefined as boolean | undefined,
  sourceTypes: ['mosa_revel'] as string[],
  primaryFormat: undefined as string | undefined,
  viewOnly: false,
}));
vi.mock('@/services/payrollSubmissions', async original => ({
  ...await original<typeof import('@/services/payrollSubmissions')>(),
  clientPayrollSubmissionsApi: { list: mocks.list },
}));
afterEach(() => { cleanup(); vi.clearAllMocks(); mocks.enabled = true; mocks.portalEnabled = undefined; mocks.sourceTypes = ['mosa_revel']; mocks.primaryFormat = undefined; mocks.viewOnly = false; });

const period = (overrides: Partial<PeriodSummary>): PeriodSummary => ({
  ref: '2026-10-19_2026-11-01', id: null, start_date: '2026-10-19', end_date: '2026-11-01', label: 'Oct 19 – Nov 1, 2026', pay_date: '2026-11-05',
  status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-11-01',
  current_revision: null, last_submitted_at: null, status_changed_at: null, ...overrides,
});
const renderEntry = () => render(<MemoryRouter><PayrollFilesEntry /></MemoryRouter>);

it('leads the client Home to the current period with its status and one button', async () => {
  mocks.list.mockResolvedValue({ data: [
    period({ ref: '2026-11-16_2026-11-29', label: 'Nov 16 – Nov 29, 2026', open_for_files: false, opens_on: '2026-11-29', pay_date: '2026-12-03' }),
    period({}),
  ], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByText('Payroll Oct 19 – Nov 1, 2026')).toBeTruthy();
  expect(screen.getByText('Waiting for files')).toBeTruthy();
  expect(screen.getByText(/Pay date Nov 5, 2026/)).toBeTruthy();
  const send = screen.getByRole('link', { name: 'Send payroll files' });
  expect(send.getAttribute('href')).toBe('/payroll-files/2026-10-19_2026-11-01');
  // No lesson about two menu names: one line says what this card is for.
  expect(screen.getByText('Send your payroll firm the Revel payroll and report changes for a pay period here.')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'See all pay periods for files' }).getAttribute('href')).toBe('/payroll-files');
});

it('shows the status after files are sent and names the next step when a draft is ready', async () => {
  mocks.list.mockResolvedValue({ data: [period({ status: 'draft_ready', status_label: 'Draft ready to review', current_revision: 2 })], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByText('Draft ready to review')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Review the draft' })).toBeTruthy();
});

it('says when a period has not opened yet instead of offering to send', async () => {
  mocks.list.mockResolvedValue({ data: [period({ open_for_files: false, opens_on: '2026-11-29', end_date: '2026-11-29' })], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByText(/Opens for files Nov 29, 2026/)).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Open pay period files' })).toBeTruthy();
});

it('still links to Pay Period Files and offers a retry when the status cannot load', async () => {
  mocks.list.mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce({ data: [period({})], meta: { derives_from_schedule: true } });
  renderEntry();
  expect((await screen.findByRole('alert')).textContent).toMatch(/could not load your current pay period/);
  expect(screen.getByRole('link', { name: 'Open pay period files' }).getAttribute('href')).toBe('/payroll-files');
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  await waitFor(() => expect(screen.getByRole('link', { name: 'Send payroll files' })).toBeTruthy());
});

it('explains an empty list', async () => {
  mocks.list.mockResolvedValue({ data: [], meta: { derives_from_schedule: false } });
  renderEntry();
  expect(await screen.findByText(/No pay period is open for files yet/)).toBeTruthy();
});

it('picks the period that waits on the client before newer or paid ones', () => {
  const rows = [
    period({ ref: 'c', status: 'paid', status_label: 'Paid' }),
    period({ ref: 'b', status: 'submitted', status_label: 'Sent' }),
    period({ ref: 'a', status: 'waiting_for_files' }),
  ];
  expect(currentSubmissionPeriod(rows)?.ref).toBe('a');
  expect(currentSubmissionPeriod([rows[0], rows[1]])?.ref).toBe('b');
  expect(currentSubmissionPeriod([rows[0]])?.ref).toBe('c');
  expect(currentSubmissionPeriod([])).toBeNull();
});

it('picks the earliest unopened unpaid period when none is open yet', () => {
  const rows = [
    period({ ref: 'later', open_for_files: false, status: 'waiting_for_files' }),
    period({ ref: 'earlier', open_for_files: false, status: 'waiting_for_files' }),
  ];
  expect(currentSubmissionPeriod(rows)?.ref).toBe('earlier');
});

it('hides the card and makes no intake request for a fixed-pay client', () => {
  mocks.enabled = false;
  renderEntry();
  expect(screen.queryByRole('region')).toBeNull();
  expect(mocks.list).not.toHaveBeenCalled();
});

it('shows the card when a non-MoSa descriptor enables portal payroll files', async () => {
  mocks.enabled = false;
  mocks.portalEnabled = true;
  mocks.list.mockResolvedValue({ data: [period({})], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByRole('link', { name: 'Send payroll files' })).toBeTruthy();
});

it('uses intake-profile wording instead of Revel for workbook clients', async () => {
  mocks.sourceTypes = ['cornerstone_workbook'];
  mocks.list.mockResolvedValue({ data: [period({})], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByText(/your hours workbook and report changes/)).toBeTruthy();
  expect(screen.queryByText(/Revel/)).toBeNull();
});

it('uses the primary portal format in the Home card when both formats are enabled', async () => {
  mocks.sourceTypes = ['mosa_revel', 'cornerstone_workbook'];
  mocks.primaryFormat = 'cornerstone_workbook';
  mocks.portalEnabled = true;
  mocks.list.mockResolvedValue({ data: [period({})], meta: { derives_from_schedule: true } });
  renderEntry();

  expect(await screen.findByText(/your hours workbook and report changes/)).toBeTruthy();
  expect(screen.queryByText(/Revel/)).toBeNull();
});

it('gives view-only users a neutral View pay period files card with no Send button', async () => {
  mocks.viewOnly = true;
  mocks.sourceTypes = ['cornerstone_workbook'];
  mocks.list.mockResolvedValue({ data: [period({})], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByRole('heading', { name: 'View pay period files' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'View pay period files' }).getAttribute('href')).toBe('/payroll-files/2026-10-19_2026-11-01');
  expect(screen.queryByRole('link', { name: /Send payroll files/ })).toBeNull();
});

it.each([true, false])('shows where the files stand, and calls the pay date expected only while it is (%s)', async expected => {
  mocks.list.mockResolvedValue({ data: [period({ client_payroll_status: 'preparing', client_state: 'waiting_for_files', pay_date_expected: expected })], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByText('Waiting for files')).toBeTruthy();
  expect(screen.queryByText(/Being prepared|Not started yet/)).toBeNull();
  expect(screen.getByText(expected ? /^Expected pay date Nov 5, 2026/ : /^Pay date Nov 5, 2026/)).toBeTruthy();
});

it('never asks for files again after the client asks for a change', async () => {
  mocks.list.mockResolvedValue({ data: [period({ status: 'changes_requested', status_label: 'Changes requested', current_revision: 2, client_state: 'changes_requested' })], meta: { derives_from_schedule: true } });
  renderEntry();
  expect(await screen.findByText('You asked for a change. Your payroll firm is working on it. This payroll isn’t approved yet.')).toBeTruthy();
  expect(screen.getByRole('heading', { name: 'View pay period files' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Open pay period files' })).toBeTruthy();
  expect(screen.queryByText(/send (updated )?payroll files/i)).toBeNull();
});

it('names what the client said they’d send later', async () => {
  mocks.list.mockResolvedValue({ data: [period({ status: 'submitted', current_revision: 1, still_needed: [{ standing_change_id: 5, kind: 'extra_hours', employee_name: 'Avery Sample', text: 'hours for Avery Sample' }] })] });
  renderEntry();
  expect(await screen.findByText('Still needed: hours for Avery Sample')).toBeTruthy();
});

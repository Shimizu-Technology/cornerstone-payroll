// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import OverridesReport from './OverridesReport';

const mocks = vi.hoisted(() => ({ list: vi.fn() }));
vi.mock('@/services/api', () => ({ overridesReportApi: { list: mocks.list, export: vi.fn() } }));

const page = (rows: object[]) => ({
  rows, total: rows.length, page: 1, per_page: 25, from: '2026-12-01', through: '2026-12-31',
  clients: [{ id: 1, name: 'Harbor Finch Kitchen' }], types: { payroll_intake: 'Imported payroll' }, statuses: { recorded: 'Recorded' },
});

afterEach(cleanup);

it('says what to do when nothing matches, and calls practice clients that', async () => {
  mocks.list.mockResolvedValue(page([]));
  render(<MemoryRouter><OverridesReport /></MemoryRouter>);
  expect(await screen.findByText('Nothing was skipped in these dates.')).toBeTruthy();
  expect(screen.getByText('To see more, pick earlier dates, or choose All clients and All types.')).toBeTruthy();
  expect(screen.getByLabelText('Include practice clients')).toBeTruthy();
});

it('says who allowed it, or that nobody was recorded', async () => {
  const row = { client: 'Harbor Finch Kitchen', type: 'payroll_intake', occurred_at: '2026-12-10T00:00:00Z', status: 'recorded', reason: null, path: null };
  mocks.list.mockResolvedValue(page([
    { ...row, id: 'a', description: 'Ana Reyes · imported payroll, set bonus to 100', actor: 'Lani Cruz' },
    { ...row, id: 'b', description: 'Ben Cruz · imported payroll, warnings accepted', actor: null },
  ]));
  render(<MemoryRouter><OverridesReport /></MemoryRouter>);
  expect(await screen.findByText('Allowed by Lani Cruz')).toBeTruthy();
  expect(screen.getByText('Who allowed it wasn’t recorded')).toBeTruthy();
  expect(screen.getAllByText('No reason was written down').length).toBe(2);
});

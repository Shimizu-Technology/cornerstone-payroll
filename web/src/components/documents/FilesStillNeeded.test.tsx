// @vitest-environment jsdom
import { MemoryRouter } from 'react-router';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FilesStillNeeded } from './FilesStillNeeded';
import type { PortalFileRequest } from '@/services/api';

const mocks = vi.hoisted(() => ({ list: vi.fn() }));
vi.mock('@/services/api', () => ({ adminPortalFileRequestsApi: { list: mocks.list } }));
vi.mock('@/components/client-portal/RequestFileDialog', () => ({ RequestFileDialog: () => <div role="dialog" aria-label="Request a file" /> }));

const request = (overrides: Partial<PortalFileRequest>): PortalFileRequest => ({
  id: 1, thread_id: 9, title: 'Riley’s timesheet', category: 'payroll_source', status: 'requested', status_label: 'Waiting for the file',
  requested_by_name: 'Example Staff', created_at: '2026-12-10T01:00:00Z', lock_version: 0, ...overrides,
});
const show = () => render(<MemoryRouter><FilesStillNeeded companyId={3} /></MemoryRouter>);
const rows = async () => within(await screen.findByRole('list')).getAllByRole('listitem');

beforeEach(() => {
  vi.resetAllMocks();
  vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-20T02:00:00Z') });
});
afterEach(() => { cleanup(); vi.useRealTimers(); });

it('says what each request is waiting on and links to its conversation', async () => {
  mocks.list.mockResolvedValue({ meta: { total_count: 3 }, data: [
    request({ id: 3, title: 'Signed W-4', status: 'responded', employee_name: 'Riley Cook' }),
    request({ id: 2, title: 'December hours', due_on: '2026-12-18' }),
    request({ id: 1, due_on: '2026-12-20' }),
  ] });
  show();
  const [sent, late, waiting] = await rows();
  expect(screen.getByRole('heading', { name: 'What we still need (3)' })).toBeTruthy();
  expect(within(sent).getByText('They sent it')).toBeTruthy();
  expect(within(sent).getByRole('link', { name: 'Check the file: Signed W-4' }).getAttribute('href')).toBe('/companies/3/client-messages?thread_id=9&request=3');
  expect(within(sent).getByText('Asked Dec 10, 2026 by Example Staff · For Riley Cook')).toBeTruthy();
  expect(within(late).getByText('Late')).toBeTruthy();
  // Due today isn't late yet.
  expect(within(waiting).getByText('Waiting for the client')).toBeTruthy();
  expect(within(waiting).getByText(/Needed by Dec 20, 2026/)).toBeTruthy();
});

it('says when nothing is owed, and lets staff ask for a file', async () => {
  mocks.list.mockResolvedValue({ data: [], meta: { total_count: 0 } });
  show();
  expect(await screen.findByText('Nothing. There is no open request for a file.')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Ask for a file' }));
  expect(screen.getByRole('dialog', { name: 'Request a file' })).toBeTruthy();
});

it('never says nothing is owed when the check failed', async () => {
  mocks.list.mockRejectedValueOnce(new Error('offline')).mockResolvedValue({ data: [request({})], meta: { total_count: 1 } });
  show();
  expect((await screen.findByRole('alert')).textContent).toContain('Couldn’t check what the client still owes you.');
  expect(screen.queryByText(/^Nothing/)).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  expect(await rows()).toHaveLength(1);
});

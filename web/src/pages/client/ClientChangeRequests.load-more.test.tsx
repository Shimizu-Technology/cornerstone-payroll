// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { EmployeeChangeRequest } from '@/services/api';
import { ClientChangeRequests } from './ClientChangeRequests';

const mocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn(), company: null as Record<string, unknown> | null, portals: true }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: mocks.company, activeOrganizationName: 'Tasa Bookkeeping' }) }));
vi.mock('@/hooks/useEntitlements', () => ({ useOptionalEntitlements: () => ({ permitsCompanyModule: () => mocks.portals }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/services/api', () => ({ clientEmployeeChangeRequestsApi: { list: mocks.list, get: mocks.get } }));

const request = (id: number): EmployeeChangeRequest => ({
  id, status: 'approved', request_kind: 'update', employee_id: id, employee_name: `Worker ${id}`,
  requested_by_id: 4, requested_by_name: 'Synthetic Client', created_at: '2026-11-01T09:00:00Z', updated_at: '2026-11-01T09:00:00Z',
} as EmployeeChangeRequest);
const meta = (page: number) => ({ current_page: page, total_pages: 2, total_count: 3, per_page: 2 });

beforeEach(() => {
  vi.clearAllMocks();
  mocks.company = null;
  mocks.portals = true;
  mocks.get.mockImplementation((id: number) => Promise.resolve({ data: request(id) }));
  mocks.list.mockImplementation((params?: { page?: number }) => Promise.resolve(
    params?.page === 2 ? { data: [request(1)], meta: meta(2) } : { data: [request(3), request(2)], meta: meta(1) },
  ));
});
afterEach(cleanup);

it('shows the total and loads the next page with the same filters', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter><ClientChangeRequests /></MemoryRouter>);

  expect((await screen.findByText(/Showing/)).textContent).toBe('Showing 2 of 3 change requests');
  await user.click(screen.getByRole('button', { name: 'Load more change requests' }));

  expect((await screen.findAllByText('Worker 1')).length).toBeGreaterThan(0);
  expect(mocks.list).toHaveBeenLastCalledWith({ search: undefined, status: undefined, page: 2 });
  expect(screen.queryByText(/Showing/)).toBeNull();
});

it('says a new hire’s hours still need sending, once, with the one link this person can use', async () => {
  const text = 'Paul Sample was saved for Tasa Bookkeeping to review. If they already worked, their hours still need to be sent.';
  const open = () => render(<MemoryRouter initialEntries={[{ pathname: '/change-requests', state: { portalNotice: text, noticeInPage: true } }]}><ClientChangeRequests /></MemoryRouter>);
  const saved = async () => (await screen.findByText(/Paul Sample was saved/)).closest('[data-new-hire-saved]') as HTMLElement;

  // Sends files here: Pay period files.
  mocks.company = { id: 97, portal_payroll_files_enabled: true };
  let view = open();
  let box = await saved();
  expect(Array.from(box.querySelectorAll('a')).map(link => [link.textContent, link.getAttribute('href')])).toEqual([['Open Pay period files', '/payroll-files']]);
  expect(screen.getAllByText(/Paul Sample was saved/)).toHaveLength(1);
  // Still there once the list has loaded and the route state is cleared.
  expect((await screen.findByText(/Showing/)).textContent).toBe('Showing 2 of 3 change requests');
  expect(screen.getByText(text)).toBeTruthy();
  view.unmount();

  // Doesn't send files here, but can message: Messages.
  mocks.company = { id: 97, portal_payroll_files_enabled: false };
  view = open();
  box = await saved();
  expect(Array.from(box.querySelectorAll('a')).map(link => [link.textContent, link.getAttribute('href')])).toEqual([['Open Messages', '/messages']]);
  view.unmount();

  // Neither: no link, and who to ask.
  mocks.portals = false;
  view = open();
  box = await saved();
  expect(box.querySelector('a')).toBeNull();
  expect(box.textContent).toBe(`${text} Ask Tasa Bookkeeping how to send them.`);
  view.unmount();

  render(<MemoryRouter initialEntries={[{ pathname: '/change-requests', state: { portalNotice: 'Saved.' } }]}><ClientChangeRequests /></MemoryRouter>);
  expect((await screen.findByText(/Showing/)).textContent).toBe('Showing 2 of 3 change requests');
  expect(document.querySelector('[data-new-hire-saved]')).toBeNull();
});

// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { EmployeeChangeRequest } from '@/services/api';
import { ClientChangeRequests } from './ClientChangeRequests';

const mocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn() }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/services/api', () => ({ clientEmployeeChangeRequestsApi: { list: mocks.list, get: mocks.get } }));
vi.mock('@/components/client-portal/NewHireHoursNextStep', () => ({ NewHireHoursNextStep: ({ link }: { link: { name: string } }) => <p data-step>Next step for {link.name}</p> }));

const request = (id: number): EmployeeChangeRequest => ({
  id, status: 'approved', request_kind: 'update', employee_id: id, employee_name: `Worker ${id}`,
  requested_by_id: 4, requested_by_name: 'Synthetic Client', created_at: '2026-11-01T09:00:00Z', updated_at: '2026-11-01T09:00:00Z',
} as EmployeeChangeRequest);
const meta = (page: number) => ({ current_page: page, total_pages: 2, total_count: 3, per_page: 2 });

beforeEach(() => {
  vi.clearAllMocks();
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

it('keeps asking about a new hire’s hours after the page clears what the form passed it', async () => {
  render(<MemoryRouter initialEntries={[{ pathname: '/change-requests', state: { portalNotice: 'Paul Sample is saved and waiting for approval.', newHire: { name: 'Paul Sample', hireDate: '2026-12-20' }, selectedRequestId: null } }]}><ClientChangeRequests /></MemoryRouter>);
  expect(await screen.findByText('Next step for Paul Sample')).toBeTruthy();
  expect((await screen.findByText(/Showing/)).textContent).toBe('Showing 2 of 3 change requests');
  expect(screen.getByText('Next step for Paul Sample')).toBeTruthy();
});

it('puts the saved notice in the page beside the hours step, so no floating notice covers it', async () => {
  render(<MemoryRouter initialEntries={[{ pathname: '/change-requests', state: { portalNotice: 'Paul Sample is saved and waiting for approval.', newHire: { name: 'Paul Sample' } } }]}><ClientChangeRequests /></MemoryRouter>);
  const step = await screen.findByText('Next step for Paul Sample');
  const saved = screen.getByText('Paul Sample is saved and waiting for approval.');
  expect(saved.closest('[data-new-hire-saved]')).toBeTruthy();
  expect(saved.compareDocumentPosition(step) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  // No floating notice region carries the message.
  expect(document.querySelector('[data-feedback-portal]')?.textContent ?? '').not.toContain('Paul Sample is saved');
});

it('asks nothing about hours after an edit or any request that isn’t a new hire waiting for approval', async () => {
  render(<MemoryRouter initialEntries={[{ pathname: '/change-requests', state: { portalNotice: 'Saved.' } }]}><ClientChangeRequests /></MemoryRouter>);
  expect((await screen.findByText(/Showing/)).textContent).toBe('Showing 2 of 3 change requests');
  expect(screen.queryByText(/Next step for/)).toBeNull();
});

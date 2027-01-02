// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { ClientDocument, ClientDocumentListMeta } from '@/services/api';
import { ClientDocuments } from './ClientDocuments';
import { MemoryRouter } from 'react-router';

const mocks = vi.hoisted(() => ({ list: vi.fn(), employees: vi.fn(), upload: vi.fn(), delete: vi.fn() }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title, description }: { title: string; description?: string }) => <header><h1>{title}</h1><p>{description}</p></header> }));
vi.mock('@/components/documents/DocumentPreviewModal', () => ({ DocumentPreviewModal: () => null }));
vi.mock('@/services/api', () => ({
  getActiveCompanyId: () => 1,
  clientDocumentsApi: { list: mocks.list, upload: mocks.upload, delete: mocks.delete },
  clientEmployeesApi: { list: mocks.employees },
}));

const doc = (id: number, employeeId: number | null = 7): ClientDocument => ({
  id, company_id: 1, employee_id: employeeId, employee_name: employeeId ? 'Synthetic Worker' : null,
  title: `Onboarding ${id}`, category: 'employee_onboarding', file_name: `w4-${id}.pdf`, file_size: 2048,
  content_type: 'application/pdf', created_at: '2026-11-01T09:00:00Z', updated_at: '2026-11-01T09:00:00Z',
  uploaded_by_id: 4, visible_to_client: true, shared_by_staff: false, preview_status: 'ready', preview_available: true,
} as ClientDocument);
const meta = (page: number): ClientDocumentListMeta => ({ current_page: page, total_pages: 2, total_count: 3, per_page: 2, employee_linked_count: 3 });

beforeEach(() => {
  vi.clearAllMocks();
  mocks.employees.mockResolvedValue({ data: [] });
  mocks.list.mockImplementation((params?: { page?: number }) => Promise.resolve(
    params?.page === 2 ? { data: [doc(1)], meta: meta(2) } : { data: [doc(3), doc(2)], meta: meta(1) },
  ));
});
afterEach(cleanup);

it('shows server totals and appends the next page when Load more is pressed', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);

  expect(await screen.findByText(/Showing/)).toHaveProperty('textContent', 'Showing 2 of 3 documents');
  const stored = screen.getByText('Stored in portal').closest('div')?.parentElement as HTMLElement;
  expect(within(stored).getByText('3')).toBeTruthy();
  const linked = screen.getByText('Employee-linked').closest('div')?.parentElement as HTMLElement;
  expect(within(linked).getByText('3')).toBeTruthy();
  expect(screen.queryAllByText('Onboarding 1')).toHaveLength(0);

  await user.click(screen.getByRole('button', { name: 'Load more documents' }));

  expect((await screen.findAllByText('Onboarding 1')).length).toBeGreaterThan(0);
  expect(mocks.list).toHaveBeenLastCalledWith({ page: 2 });
  expect(screen.queryByRole('button', { name: 'Load more documents' })).toBeNull();
  expect(screen.queryByText(/Showing/)).toBeNull();
});

it('keeps loaded rows and offers a retry when the next page fails', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  await screen.findByText(/Showing/);
  mocks.list.mockRejectedValueOnce(new Error('Network down'));

  await user.click(screen.getByRole('button', { name: 'Load more documents' }));

  expect(await screen.findByRole('alert')).toHaveProperty('textContent', 'Network down');
  expect(screen.getAllByText('Onboarding 3').length).toBeGreaterThan(0);
  await user.click(screen.getByRole('button', { name: 'Try again' }));
  expect((await screen.findAllByText('Onboarding 1')).length).toBeGreaterThan(0);
});

it('hides the footer when every document fits on one page', async () => {
  mocks.list.mockResolvedValue({ data: [doc(1, null)], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 200, employee_linked_count: 0 } });
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);

  expect((await screen.findAllByText('Onboarding 1')).length).toBeGreaterThan(0);
  expect(screen.queryByText(/Showing/)).toBeNull();
});

it('shows the server upload rejection and preserves selected files for correction', async () => {
  const user = userEvent.setup();
  mocks.upload.mockRejectedValue(new Error('File notice.pdf does not match its file extension. Please export it again in the correct format.'));
  const { container } = render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  await screen.findAllByText('Onboarding 3');
  const file = new File(['synthetic spoof'], 'notice.pdf', { type: 'application/pdf' });
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement, file);
  await user.click(screen.getByRole('button', { name: 'Upload Document' }));
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('does not match its file extension'));
  expect(screen.getAllByText('notice.pdf').length).toBeGreaterThan(0);
});

it('shows archive feedback and disables actions for retained files after refresh', async () => {
  const user = userEvent.setup();
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  mocks.delete.mockResolvedValue({ message: 'File archived. It is kept with the messages or evidence that reference it.', data: { ...doc(3), archived_at: '2026-11-11T00:00:00Z' } });
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  await screen.findAllByText('Onboarding 3');
  mocks.list.mockResolvedValue({ data: [{ ...doc(3), archived_at: '2026-11-11T00:00:00Z' }], meta: { ...meta(1), total_pages: 1, total_count: 1 } });
  await user.click(screen.getAllByRole('button', { name: 'Delete' })[0]);
  await screen.findByText('File archived. It is kept with the messages or evidence that reference it.');
  expect(screen.getAllByText('File archived · kept as evidence')).toHaveLength(2);
  for (const button of screen.getAllByRole('button', { name: /^(Preview|Download|Delete)$/ })) {
    expect((button as HTMLButtonElement).disabled).toBe(true);
  }
  vi.restoreAllMocks();
});

it('uploads 30 selected images in bounded batches', async () => {
  const user = userEvent.setup();
  mocks.upload.mockResolvedValue({ data: [] });
  const { container } = render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  await screen.findAllByText('Onboarding 3');
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement,
    Array.from({ length: 30 }, (_, i) => new File(['image'], `timesheet-${i}.jpg`, { type: 'image/jpeg' })));
  await user.click(screen.getByRole('button', { name: 'Upload Document' }));
  expect(await screen.findByText('30 documents uploaded successfully')).toBeTruthy();
  expect(mocks.upload).toHaveBeenCalledTimes(3);
  for (const [payload] of mocks.upload.mock.calls) expect(payload.getAll('files[]')).toHaveLength(10);
});

it.each([false, true])('resets metadata only after complete success (failure: %s)', async (fails) => {
  const user = userEvent.setup();
  mocks.employees.mockResolvedValue({ data: [{ id: 7, first_name: 'Synthetic', last_name: 'Worker' }] });
  mocks.upload.mockImplementation(async () => {
    if (fails) throw new Error('Please retry');
    return { data: [] };
  });
  const { container } = render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  await screen.findAllByText('Onboarding 3');
  const title = screen.getByPlaceholderText('Optional document title') as HTMLInputElement;
  const notes = screen.getByPlaceholderText('Optional notes for payroll team') as HTMLTextAreaElement;
  const form = title.closest('form')!;
  const selects = form.querySelectorAll('select');
  fireEvent.change(title, { target: { value: 'Previous title' } });
  fireEvent.change(notes, { target: { value: 'Previous notes' } });
  fireEvent.change(selects[0], { target: { value: 'payroll_source' } });
  fireEvent.change(selects[1], { target: { value: '7' } });
  const visibility = form.querySelector('input[type="checkbox"]') as HTMLInputElement | null;
  if (visibility) fireEvent.click(visibility);
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement, new File(['synthetic'], 'test.pdf', { type: 'application/pdf' }));
  await user.click(screen.getByRole('button', { name: 'Upload Document' }));
  if (fails) await screen.findByRole('alert');
  else await screen.findByText('Document uploaded successfully');
  expect(title.value).toBe(fails ? 'Previous title' : '');
  expect(notes.value).toBe(fails ? 'Previous notes' : '');
  expect(selects[0].value).toBe(fails ? 'payroll_source' : 'misc');
  expect(selects[1].value).toBe(fails ? '7' : '');
  if (visibility) expect(visibility.checked).toBe(!fails);
  expect(screen.queryByText('test.pdf') !== null).toBe(fails);
});

it('keeps a revision grouped across loaded pages', async () => {
  const group = { id: 42, label: 'Pay period files · Oct 19 – Nov 1 · revision 2' };
  mocks.list.mockImplementation((params?: { page?: number }) => Promise.resolve({
    data: [{ ...doc(params?.page === 2 ? 1 : 2), submission_groups: [group] }], meta: meta(params?.page || 1),
  }));
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  fireEvent.click(await screen.findByText(group.label));
  fireEvent.click(screen.getByRole('button', { name: 'Load more documents' }));
  await screen.findByText('w4-1.pdf');
  expect(screen.getAllByText(group.label)).toHaveLength(1);
  expect(screen.getByRole('button', { name: 'Preview w4-1.pdf' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Download w4-2.pdf' })).toBeTruthy();
});

it('focuses on files only without rendering a message composer', async () => {
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  await screen.findAllByText('Onboarding 3');
  expect(screen.getByText(/Upload and store company or employee files/)).toBeTruthy();
  expect(screen.queryByText('Portal Messages')).toBeNull();
  expect(screen.queryByRole('button', { name: /^Send$/i })).toBeNull();
});


it('uses the Guam upload date in the mobile and desktop layouts', async () => {
  mocks.list.mockResolvedValueOnce({
    data: [{ ...doc(3), created_at: '2026-11-17T18:30:00Z' }],
    meta: meta(1),
  });
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);

  expect((await screen.findByText('Nov 18, 2026')).closest('table')).toBeNull();
  const row = screen.getByRole('row', { name: /Onboarding 3/ });
  expect(within(row).getByRole('cell', { name: 'Nov 18, 2026, 4:30:00 AM Guam time' })).toBeTruthy();
});

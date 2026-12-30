// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { ClientDocument } from '@/services/api';
import { ClientDocuments } from './ClientDocuments';
import { MemoryRouter } from 'react-router';

const mocks = vi.hoisted(() => ({ list: vi.fn(), employees: vi.fn(), upload: vi.fn(), delete: vi.fn() }));
const auth = vi.hoisted(() => ({ isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <header><h1>{title}</h1></header> }));
vi.mock('@/components/documents/DocumentPreviewModal', () => ({ DocumentPreviewModal: () => null }));
vi.mock('@/services/api', () => ({
  getActiveCompanyId: () => 1,
  clientDocumentsApi: { list: mocks.list, upload: mocks.upload, delete: mocks.delete },
  clientEmployeesApi: { list: mocks.employees },
}));

const doc = {
  id: 3, company_id: 1, employee_id: null, employee_name: null, title: 'Tax notice', category: 'tax_notice',
  file_name: 'notice.pdf', file_size: 2048, content_type: 'application/pdf', created_at: '2026-11-01T09:00:00Z',
  updated_at: '2026-11-01T09:00:00Z', uploaded_by_id: 4, visible_to_client: true, shared_by_staff: false,
  preview_status: 'ready', preview_available: true,
} as ClientDocument;

beforeEach(() => {
  vi.clearAllMocks();
  mocks.employees.mockResolvedValue({ data: [] });
  mocks.list.mockResolvedValue({ data: [doc], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 } });
});
afterEach(() => { cleanup(); auth.isClientViewer = false; });

it('lets a client viewer open and download documents but not upload or delete them', async () => {
  auth.isClientViewer = true;
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);

  expect((await screen.findAllByText('Tax notice')).length).toBeGreaterThan(0);
  expect(screen.getByText('A manager at your company can do this.')).toBeTruthy();
  expect(screen.getAllByRole('button', { name: /Download/ }).length).toBeGreaterThan(0);
  expect(screen.queryByRole('button', { name: /Upload Document/ })).toBeNull();
  expect(screen.queryByRole('button', { name: /Delete/ })).toBeNull();
});

it('keeps upload and delete for a client manager', async () => {
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);

  expect((await screen.findAllByText('Tax notice')).length).toBeGreaterThan(0);
  expect(screen.getByRole('button', { name: /Upload Document/ })).toBeTruthy();
  expect(screen.getAllByRole('button', { name: /Delete/ }).length).toBeGreaterThan(0);
});

it('names every upload field by its label', async () => {
  mocks.employees.mockResolvedValue({ data: [{ id: 7, first_name: 'Robin', last_name: 'Lantern' }] });
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);

  expect((await screen.findAllByText('Tax notice')).length).toBeGreaterThan(0);
  expect((screen.getByLabelText('Title') as HTMLInputElement).tagName).toBe('INPUT');
  expect(screen.getByRole('combobox', { name: 'Category' })).toBeTruthy();
  expect(await screen.findByRole('option', { name: 'Robin Lantern' })).toBeTruthy();
  expect(screen.getByRole('combobox', { name: 'Employee' })).toBeTruthy();
  expect(screen.getByRole('textbox', { name: 'Notes' })).toBeTruthy();
  const dropZone = screen.getByRole('button', { name: 'File Drag and drop files here, or click to browse' });
  const note = document.getElementById(dropZone.getAttribute('aria-describedby') ?? '');
  expect(note?.textContent).toMatch(/^Accepted: PDF.*25 MB each/);
});

it('brings Upload into view once files are picked, so it is never left below the screen', async () => {
  const scrolled: Element[] = [];
  const original = Element.prototype.scrollIntoView;
  Element.prototype.scrollIntoView = function scrollIntoView(this: Element) { scrolled.push(this); };
  try {
    const { container } = render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
    expect((await screen.findAllByText('Tax notice')).length).toBeGreaterThan(0);
    expect(scrolled).toEqual([]);

    const input = container.querySelector('input[type="file"]') as HTMLInputElement;
    fireEvent.change(input, { target: { files: [new File(['x'], 'w4-signed.pdf', { type: 'application/pdf' })] } });
    expect(await screen.findByText('w4-signed.pdf')).toBeTruthy();
    expect(scrolled).toHaveLength(1);
    expect(scrolled[0].contains(screen.getByRole('button', { name: /Upload Document/ }))).toBe(true);

    // Removing the file doesn't move the page.
    fireEvent.click(screen.getByRole('button', { name: 'Remove w4-signed.pdf' }));
    expect(scrolled).toHaveLength(1);
  } finally {
    Element.prototype.scrollIntoView = original;
  }
});

it('points someone looking for W-2s to the W-2 card on Reports', async () => {
  mocks.list.mockResolvedValue({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 25 } });
  render(<MemoryRouter><ClientDocuments /></MemoryRouter>);
  expect(await screen.findByText('No uploaded documents yet')).toBeTruthy();
  const link = screen.getByRole('link', { name: 'Your staff’s W-2s on Reports' });
  expect(link.getAttribute('href')).toBe('/reports#staff-w2s');
  expect(link.parentElement?.textContent).toContain('Looking for your staff’s W-2s?');
});

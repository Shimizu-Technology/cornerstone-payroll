// @vitest-environment jsdom

import { cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { RequestFileDialog } from './RequestFileDialog';
import * as services from '@/services/api';
import { adminPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

afterEach(() => { cleanup(); vi.restoreAllMocks(); });

it('cannot be dismissed while the request is being created, so a resend keeps its retry key', async () => {
  vi.spyOn(adminPayrollSubmissionsApi, 'employees').mockResolvedValue([]);
  vi.spyOn(adminPayrollSubmissionsApi, 'list').mockResolvedValue({ data: [], meta: { derives_from_schedule: false } });
  let fail!: (error: Error) => void;
  const create = vi.spyOn(services.adminPortalFileRequestsApi, 'create')
    .mockImplementationOnce(() => new Promise((_, reject) => { fail = reject; }))
    .mockResolvedValueOnce({ data: {} as services.PortalFileRequest, thread: { id: 4 } as services.ClientPortalThread });
  const onOpenChange = vi.fn();
  render(<RequestFileDialog open onOpenChange={onOpenChange} threadId={4} onCreated={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('File needed'), { target: { value: 'Timesheet' } });
  fireEvent.change(screen.getByLabelText('Type of file'), { target: { value: 'payroll_source' } });
  fireEvent.click(screen.getByRole('button', { name: 'Send request' }));
  await waitFor(() => expect(create).toHaveBeenCalledOnce());
  expect((screen.getByRole('button', { name: 'Cancel' }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.keyDown(document.activeElement || document.body, { key: 'Escape' });
  expect(onOpenChange).not.toHaveBeenCalled();
  fail(new Error('Response lost'));
  expect(await screen.findByText(/Response lost/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Send request' }));
  await waitFor(() => expect(create).toHaveBeenCalledTimes(2));
  expect(create.mock.calls[1][0].idempotency_key).toBe(create.mock.calls[0][0].idempotency_key);
});

it('chooses no file type for staff, asks for one, and never sends on Enter', async () => {
  vi.spyOn(adminPayrollSubmissionsApi, 'employees').mockResolvedValue([]);
  vi.spyOn(adminPayrollSubmissionsApi, 'list').mockResolvedValue({ data: [], meta: { derives_from_schedule: false } });
  const create = vi.spyOn(services.adminPortalFileRequestsApi, 'create')
    .mockResolvedValue({ data: {} as services.PortalFileRequest, thread: { id: 4 } as services.ClientPortalThread });
  render(<RequestFileDialog open onOpenChange={vi.fn()} threadId={4} onCreated={vi.fn()} />);
  const type = screen.getByLabelText('Type of file') as HTMLSelectElement;
  expect(type.value).toBe('');
  expect(type.getAttribute('aria-required')).toBe('true');
  const title = screen.getByLabelText('File needed');
  fireEvent.change(title, { target: { value: 'Timesheet' } });

  // Enter in a one-line field is held back; only the button sends.
  const enter = new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true });
  title.dispatchEvent(enter);
  expect(enter.defaultPrevented).toBe(true);

  fireEvent.click(screen.getByRole('button', { name: 'Send request' }));
  expect(await screen.findByText('Choose a file type.')).toBeTruthy();
  expect(create).not.toHaveBeenCalled();

  fireEvent.change(type, { target: { value: 'identity' } });
  expect(screen.queryByText('Choose a file type.')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Send request' }));
  await waitFor(() => expect(create).toHaveBeenCalledOnce());
  expect(create.mock.calls[0][0]).toEqual(expect.objectContaining({ title: 'Timesheet', category: 'identity' }));
});

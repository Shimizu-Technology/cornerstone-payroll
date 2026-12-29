// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { PortalFileRequest } from '@/services/api';
import { clientPortalFileRequestsApi } from '@/services/api';
import { FileRequestAnswer, FileRequestCard } from './FileRequestCard';
import type { PortalDocumentsApi } from './portalFiles';

const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });
vi.mock('@/services/api', () => ({
  clientPortalFileRequestsApi: { respond: vi.fn(), markWrongFile: vi.fn() },
  adminPortalFileRequestsApi: { accept: vi.fn(), askAgain: vi.fn(), withdraw: vi.fn() },
}));
const auth = vi.hoisted(() => ({ isClientViewer: false }));
const support = vi.hoisted(() => ({ on: false }));
vi.mock('@/lib/support-session', async (importOriginal) => ({ ...(await importOriginal<object>()), useSupportSession: () => support.on }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationName: 'Example Bookkeeping' }) }));

const sent: PortalFileRequest = {
  id: 7, thread_id: 3, title: 'Signed tip agreement', category: 'misc', status: 'responded', status_label: 'File sent, waiting for Cornerstone',
  last_response_message_id: 41, responded_at: '2026-12-28T01:36:00Z', responded_by_name: 'Example Manager', created_at: '2026-12-27T00:00:00Z', lock_version: 1,
};
const markedWrong: PortalFileRequest = { ...sent, status: 'requested', status_label: 'Waiting for the file', last_response_set_aside_by: 'client' };
const documentsApi = {} as PortalDocumentsApi;
const answer = (request: PortalFileRequest, onChanged = vi.fn().mockResolvedValue(undefined)) => (
  <FileRequestAnswer request={request} active={false} sending={false} draftScope="test" documentsApi={documentsApi}
    onOpen={vi.fn()} onClose={vi.fn()} onSendingChange={vi.fn()} onSent={vi.fn()} onChanged={onChanged} />
);

beforeEach(() => { vi.clearAllMocks(); });
afterEach(() => { cleanup(); auth.isClientViewer = false; support.on = false; });

it('lets a client say the sent file was wrong without having the right one yet', async () => {
  vi.mocked(clientPortalFileRequestsApi.markWrongFile).mockResolvedValue({ data: markedWrong, message: { id: 42, thread_id: 3, created_at: '' } });
  const onChanged = vi.fn().mockResolvedValue(undefined);
  render(answer(sent, onChanged));
  expect(screen.getByRole('button', { name: 'Wrong file? Send a different one' })).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Wrong file, the right one is coming' }));
  await waitFor(() => expect(clientPortalFileRequestsApi.markWrongFile).toHaveBeenCalledWith(7, expect.objectContaining({ response_message_id: 41 })));
  await waitFor(() => expect(onChanged).toHaveBeenCalled());
});

it('shows a request marked wrong as still needed, to the client and to staff', () => {
  render(answer(markedWrong));
  expect(screen.getByText('Still needed')).toBeTruthy();
  expect(screen.getByText(/You said the file sent .* for “.+” was the wrong one\. Example Bookkeeping still needs the right file\./)).toBeTruthy();
  expect(screen.queryByText(/^Sent /)).toBeNull();
  expect(screen.getByRole('button', { name: 'Send the file' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Wrong file, the right one is coming' })).toBeNull();
  cleanup();

  render(<FileRequestCard request={markedWrong} audience="staff" onChanged={vi.fn()} />);
  expect(screen.getByText('Waiting for the file')).toBeTruthy();
  expect(screen.getByText(/The client said the file sent .* for “.+” was the wrong one\. The right one is coming\./)).toBeTruthy();
  cleanup();

  render(<FileRequestCard request={markedWrong} audience="client" onChanged={vi.fn()} />);
  expect(screen.getByText('Still needed')).toBeTruthy();
});

it('gives a view-only client no new button', () => {
  auth.isClientViewer = true;
  render(<FileRequestCard request={sent} audience="client" onChanged={vi.fn()} />);
  expect(screen.queryByRole('button', { name: /Wrong file/ })).toBeNull();
});

it('never offers the wrong-file choice in a Sign in as or View As session', () => {
  support.on = true;
  render(answer(sent));
  expect(screen.getByRole('button', { name: 'Wrong file? Send a different one' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Wrong file, the right one is coming' })).toBeNull();
});

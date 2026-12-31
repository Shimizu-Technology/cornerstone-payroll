// @vitest-environment jsdom

import { useEffect, useState } from 'react';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { MessageComposer } from './MessageComposer';
import { clearAllDrafts, EMPTY_DRAFT, writeDraft, type MessageDraft } from './messageDrafts';
import type { PortalDocumentsApi } from './portalFiles';

afterEach(() => { cleanup(); clearAllDrafts(); vi.restoreAllMocks(); });

// A file request's answer, as the conversation page shows it: the page keeps
// "sending" while the person looks at another conversation, so the composer
// they come back to opens disabled while the first one's upload runs.
function Answer({ api }: { api: PortalDocumentsApi }) {
  const [open, setOpen] = useState(true);
  const [sending, setSending] = useState(false);
  return (
    <FeedbackProvider>
      <button type="button" onClick={() => setOpen(current => !current)}>{open ? 'Leave' : 'Come back'}</button>
      {open && (
        <MessageComposer draftKey="company:1:request:7" documentsApi={api} label="Note" submitLabel="Send file"
          uploadOnly requireAttachment disabled={sending} onSendingChange={setSending} onSend={vi.fn()} />
      )}
    </FeedbackProvider>
  );
}

it('shows a failed upload once the send that was running ends, and the first Remove takes the file off', async () => {
  let fail!: (error: Error) => void;
  const api = {
    activity: vi.fn(), list: vi.fn(), preview: vi.fn(), download: vi.fn(), opened: vi.fn(),
    upload: vi.fn(() => new Promise<never>((_, reject) => { fail = reject; })),
  } as unknown as PortalDocumentsApi;
  const { container } = render(<Answer api={api} />);

  const file = new File(['hours'], 'timesheet.csv', { type: 'text/csv' });
  fireEvent.change(container.querySelector('input[type="file"]') as HTMLInputElement, { target: { files: [file] } });
  fireEvent.click(screen.getByRole('button', { name: 'Send file' }));
  await waitFor(() => expect(api.upload).toHaveBeenCalledOnce());
  expect(screen.getByText('Uploading…')).toBeTruthy();

  // Leave the conversation while it uploads, then come back.
  fireEvent.click(screen.getByRole('button', { name: 'Leave' }));
  fireEvent.click(screen.getByRole('button', { name: 'Come back' }));
  expect(screen.getByText('Uploading…')).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Remove timesheet.csv' }) as HTMLButtonElement).disabled).toBe(true);

  await act(async () => { fail(new Error('The connection dropped.')); });

  expect(await screen.findByText('Not uploaded: The connection dropped.')).toBeTruthy();
  expect(screen.queryByText('Uploading…')).toBeNull();
  const remove = screen.getByRole('button', { name: 'Remove timesheet.csv' }) as HTMLButtonElement;
  expect(remove.disabled).toBe(false);
  fireEvent.click(remove);
  expect(screen.queryByText('timesheet.csv')).toBeNull();
});

it('keeps "attach the file first" when Send is pressed the moment the box shows', async () => {
  let show!: () => void;
  const loaded = new Promise<void>(resolve => { show = resolve; });
  function Loading() {
    const [ready, setReady] = useState(false);
    useEffect(() => { void loaded.then(() => setReady(true)); }, []);
    return <FeedbackProvider>{ready && <MessageComposer draftKey="company:1:request:8" documentsApi={{} as PortalDocumentsApi}
      label="Note" submitLabel="Send file" uploadOnly requireAttachment onSend={vi.fn()} />}</FeedbackProvider>;
  }
  const observer = new MutationObserver(() => {
    const send = screen.queryByRole('button', { name: 'Send file' });
    if (!send) return;
    observer.disconnect();
    send.click();
  });
  observer.observe(document.body, { childList: true, subtree: true });
  try {
    render(<Loading />);
    show();
    expect(await screen.findByText('Attach the requested file first.')).toBeTruthy();
  } finally {
    observer.disconnect();
  }
});

it('sends words only from a view-only login, even when an old draft holds a file', async () => {
  const documents = { id: 9, title: 'hours.csv' } as unknown as Extract<MessageDraft['attachments'][number], { kind: 'document' }>['document'];
  writeDraft('company:1:new', { ...EMPTY_DRAFT, body: 'When is payday?', attachments: [{ kind: "document", id: "doc-9", document: documents }] as MessageDraft['attachments'] });
  const onSend = vi.fn().mockResolvedValue({});
  const { container } = render(<FeedbackProvider>
    <MessageComposer draftKey="company:1:new" documentsApi={{} as PortalDocumentsApi} label="Message" submitLabel="Send" textOnly onSend={onSend} />
  </FeedbackProvider>);
  expect(container.querySelector('input[type="file"]')).toBeNull();
  expect(screen.queryByText('hours.csv')).toBeNull();
  expect(screen.queryByRole('button', { name: /attach|file/i })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Send' }));
  await waitFor(() => expect(onSend).toHaveBeenCalledOnce());
  expect(onSend.mock.calls[0][0]).toMatchObject({ body: 'When is payday?', document_ids: [] });
});

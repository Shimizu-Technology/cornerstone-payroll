// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { askCategory, guessDocumentCategory } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import type { TaxDocumentRequest, TaxDocumentRequestState } from '@/services/tax-practice';
import { TaxDocumentRequests } from './TaxDocumentRequests';

const api = vi.hoisted(() => ({
  listDocumentRequests: vi.fn(), askForDocuments: vi.fn(), receiveDocumentRequest: vi.fn(), cancelDocumentRequest: vi.fn(),
  askAgainForDocument: vi.fn(), listDocuments: vi.fn(), updateReturn: vi.fn(),
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: api }));

// Every person and firm here is fictional.
const staff = { id: 3, name: 'Example Preparer' };

function request(overrides: Partial<TaxDocumentRequest> = {}): TaxDocumentRequest {
  return {
    id: 301, label: '1099-INT', category: '1099_int', note: null, needed_by: '2099-01-31', status: 'needed', ask_round: 1,
    asked_at: '2026-12-10T00:00:00Z', asked_by: staff, ask_again_reason: null, received_at: null, received_via: null, received_by: null,
    document: null, file_problem: null, cancelled_at: null, cancelled_by: null, ...overrides,
  };
}

function state(requests: TaxDocumentRequest[], overrides: Partial<TaxDocumentRequestState> = {}): TaxDocumentRequestState {
  return {
    document_requests: requests,
    email: { will_email: true, subject: 'Please send us something for your 2026 tax return', skip_reason: null, skip_label: null, hold_minutes: 5 },
    portal: { portal_on: true, return_shown: true, uploads_on: true, client_has_login: true },
    ...overrides,
  };
}

const onClientFile = vi.fn();
function Panel({ papersVersion = 'p1' }: { papersVersion?: string }) {
  const [asking, setAsking] = useState(false);
  return <>
    <button type="button" onClick={() => setAsking(true)}>Ask for papers</button>
    <TaxDocumentRequests returnId={71} asking={asking} onAskingChange={setAsking} onClientFile={onClientFile} papersVersion={papersVersion} />
  </>;
}

beforeEach(() => {
  vi.resetAllMocks();
  api.listDocumentRequests.mockResolvedValue(state([]));
  api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
});
afterEach(cleanup);

describe('Asking', () => {
  it('asks for several at once, from the common ones or typed, and says when the client hears about it', async () => {
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'Ask for papers' }));
    const dialog = screen.getByRole('dialog', { name: 'Ask for papers' });
    expect(within(dialog).getByTestId('ask-email-line').textContent).toContain('The client will be emailed in about 5 minutes, in one email');

    await userEvent.click(within(dialog).getByRole('button', { name: '1099-INT' }));
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: '1099-INT' }).disabled).toBe(true);
    await userEvent.type(within(dialog).getByLabelText('Note to the client (optional)'), 'From Sample Bank');
    await userEvent.type(within(dialog).getByLabelText('Needed by (optional)'), '2099-01-31');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Add another' }));
    // The new row has the cursor, and the same date.
    await userEvent.keyboard('Bank statement for June');

    api.askForDocuments.mockResolvedValue(state([request(), request({ id: 302, label: 'Bank statement for June', category: 'other' })]));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Ask for 2 papers' }));
    await waitFor(() => expect(api.askForDocuments).toHaveBeenCalledWith(71, [
      { label: '1099-INT', category: '1099_int', note: 'From Sample Bank', needed_by: '2099-01-31' },
      { label: 'Bank statement for June', category: 'other', note: undefined, needed_by: '2099-01-31' },
    ]));
    expect(await screen.findByText(/You asked for 2 papers\. The client will be emailed in about 5 minutes, in one email for everything/)).toBeTruthy();
    expect(screen.getByText('Waiting for 2 of 2 papers.')).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it.each([
    ['all set', {}, 'The client sees each one in their portal, with a button to send it.'],
    ['uploads off', { uploads_on: false }, 'The client sees each one in their portal, but can’t send files there, because sending files is off for this return.'],
    ['return hidden', { return_shown: false }, 'It goes on this return’s list. The client can’t see that list in their portal yet.'],
    ['no login', { client_has_login: false }, 'It goes on this return’s list. The client can’t see that list in their portal yet.'],
    ['portal closed', { portal_on: false }, 'It goes on this return’s list. The client can’t see that list in their portal yet.'],
  ])('promises only what the client will really see (%s)', async (_name, portal, words) => {
    api.listDocumentRequests.mockResolvedValue(state([], { portal: { ...state([]).portal, ...portal } }));
    render(<Panel />);
    await waitFor(() => expect(screen.queryByText('Loading what you asked for')).toBeNull());
    await userEvent.click(screen.getByRole('button', { name: 'Ask for papers' }));
    expect(within(screen.getByRole('dialog')).getByText(words)).toBeTruthy();
  });

  it('says how long is left when the email is already on its way', async () => {
    api.listDocumentRequests.mockResolvedValue(state([], { email: { ...state([]).email, hold_minutes: 1 } }));
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'Ask for papers' }));
    expect(screen.getByTestId('ask-email-line').textContent).toContain('The client will be emailed in about 1 minute, in one email');
  });

  it('keeps what was typed when the ask is refused, and never sends an empty one', async () => {
    api.listDocumentRequests.mockResolvedValue(state([], { email: { will_email: false, subject: null, skip_reason: 'no_email_on_file', skip_label: 'The client has no email address on file', hold_minutes: null } }));
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'Ask for papers' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByTestId('ask-email-line').textContent).toBe('The client won’t be emailed: the client has no email address on file. Tell them yourself.');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Ask the client' }));
    expect(within(dialog).getByText(/Say what you need/)).toBeTruthy();
    expect(api.askForDocuments).not.toHaveBeenCalled();

    api.askForDocuments.mockRejectedValue(new ApiError('You’re already waiting for “W-2”', 422, undefined, { code: 'document_request_already_open' }));
    await userEvent.type(within(dialog).getByLabelText('What do you need?'), 'W-2');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Ask the client' }));
    expect(await within(dialog).findByText('You’re already waiting for “W-2”.')).toBeTruthy();
    expect(within(dialog).getByLabelText<HTMLInputElement>('What do you need?').value).toBe('W-2');
  });

  it('works out the document type from what staff typed', () => {
    expect(['W-2', '1099-INT', '1099 div from the credit union', 'Photo ID', '1099-NEC', 'Bank letter', 'Last year’s return'].map(askCategory))
      .toEqual(['w2', '1099_int', '1099_div', 'id', '1099', 'other', 'prior_return']);
    expect(['scan_1099-INT.pdf', '1099div-2026.pdf', '1099_misc.pdf', 'intake.pdf'].map(guessDocumentCategory)).toEqual(['1099_int', '1099_div', '1099', 'other']);
  });
});

describe('The list', () => {
  it('says what is waiting, what came in and how, and what is no longer needed', async () => {
    api.listDocumentRequests.mockResolvedValue(state([
      request({ needed_by: '2020-01-01', ask_again_reason: 'the picture was blurry' }),
      request({ id: 305, label: 'Letter', file_problem: 'infected' }),
      request({ id: 302, label: 'Photo ID', status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'portal', document: { id: 92, filename: 'id.jpg', scan_status: 'clean' } }),
      request({ id: 303, label: 'W-2', status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'paper', received_by: staff }),
      request({ id: 304, label: 'Old bill', status: 'cancelled', cancelled_at: '2026-12-13T00:00:00Z', cancelled_by: staff }),
      request({ id: 306, label: '1099-INT', status: 'cancelled', cancelled_at: '2026-12-14T00:00:00Z', file_problem: 'infected' }),
    ]));
    render(<Panel />);
    const list = await screen.findByRole('list', { name: 'Papers asked for' });
    expect(screen.getByText('Waiting for 2 of 4 papers.')).toBeTruthy();
    const [first, second, third, fourth, fifth, sixth] = within(list).getAllByRole('listitem').map((item) => item.textContent ?? '');
    expect(first).toMatch(/1099-INTWaitingLate.*Asked Dec 10, 2026 by Example Preparer.*Asked again: the picture was blurry/);
    expect(second).toContain('The client sent a file with a virus in it');
    expect(third).toContain('The client sent id.jpg on Dec 12, 2026');
    expect(fourth).toContain('Came in on paper Dec 12, 2026, marked by Example Preparer');
    expect(fifth).toContain('Taken off the list Dec 13, 2026 by Example Preparer');
    // Closed by the virus check, because the same name was already being asked for again.
    expect(sixth).toMatch(/^1099-INTClosed/);
    expect(sixth).toContain('The file that came in had a virus in it. You had already asked for “1099-INT” again, so that one is still waiting.');
  });

  it('marks one received with a file on the return, picking the likely one', async () => {
    api.listDocumentRequests.mockResolvedValue(state([request()]));
    const file = { id: 92, filename: 'interest.pdf', category: '1099_int', scan_status: 'clean', created_at: '2026-12-12T00:00:00Z' };
    api.listDocuments.mockResolvedValue({ documents: [file, { ...file, id: 93, category: 'w2', filename: 'w2.pdf' }, { ...file, id: 94, filename: 'bad.pdf', scan_status: 'infected' }], nextAfterId: null });
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'It’s here: 1099-INT' }));
    const dialog = screen.getByRole('dialog', { name: 'Mark “1099-INT” received' });
    const select = await within(dialog).findByLabelText<HTMLSelectElement>('Which file?');
    expect(select.value).toBe('92');
    expect(within(select).queryByRole('option', { name: /bad\.pdf/ })).toBeNull();
    api.receiveDocumentRequest.mockResolvedValue(state([request({ status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'staff_file', received_by: staff })]));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark received' }));
    await waitFor(() => expect(api.receiveDocumentRequest).toHaveBeenCalledWith(71, expect.objectContaining({ id: 301, status: 'needed', ask_round: 1 }), { document_id: 92 }));
    expect(await screen.findByText('Everything you asked for is in.')).toBeTruthy();
  });

  it('offers every file on the return, the newest first, however many there are', async () => {
    api.listDocumentRequests.mockResolvedValue(state([request()]));
    const file = (id: number) => ({ id, filename: `file-${id}.pdf`, category: '1099_int', scan_status: 'clean', created_at: '2026-12-12T00:00:00Z' });
    api.listDocuments.mockImplementation(async (_returnId: number, params: { after_id?: number }) => (params.after_id
      ? { documents: [file(101)], nextAfterId: null }
      : { documents: Array.from({ length: 100 }, (_, index) => file(index + 1)), nextAfterId: 100 }));
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'It’s here: 1099-INT' }));
    const select = await screen.findByLabelText<HTMLSelectElement>('Which file?');
    expect(select.value).toBe('101');
    expect(select.options).toHaveLength(102);
    expect(select.options[1].textContent).toContain('file-101.pdf');
  });

  it('needs a reason to ask again for something already in', async () => {
    api.listDocumentRequests.mockResolvedValue(state([request({ status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'portal' })]));
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'Ask again: 1099-INT' }));
    const dialog = screen.getByRole('dialog', { name: 'Ask again for “1099-INT”' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Ask again' }));
    expect(within(dialog).getByText('Tell the client why you need it again.')).toBeTruthy();
    api.askAgainForDocument.mockResolvedValue(state([request({ ask_round: 2, ask_again_reason: 'the picture was blurry' })]));
    await userEvent.type(within(dialog).getByLabelText('Why do you need it again?'), 'the picture was blurry');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Ask again' }));
    await waitFor(() => expect(api.askAgainForDocument).toHaveBeenCalledWith(71, expect.objectContaining({ id: 301, status: 'received' }), { reason: 'the picture was blurry', needed_by: '2099-01-31' }));
    expect(await screen.findByText('Asked again: the picture was blurry')).toBeTruthy();
  });

  it.each([
    ['hidden, still waiting', { return_shown: false }, 'needed', 'It’s still on this return’s list. The client can’t see that list in their portal yet.', 'The client can’t see this in their portal yet.'],
    ['hidden, already in', { return_shown: false }, 'received', 'It goes on this return’s list. The client can’t see that list in their portal yet.', 'The client can’t see this in their portal yet.'],
    ['shown', {}, 'needed', 'It’s still on the client’s list. This reminds them.', 'The client sees this.'],
  ] as const)('says who sees the reason when asking again (%s)', async (_name, portal, status, words, helper) => {
    api.listDocumentRequests.mockResolvedValue(state([request({ status })], { portal: { ...state([]).portal, ...portal } }));
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'Ask again: 1099-INT' }));
    const dialog = screen.getByRole('dialog', { name: 'Ask again for “1099-INT”' });
    expect(within(dialog).getByText(words)).toBeTruthy();
    expect(within(dialog).getByText(helper)).toBeTruthy();
  });

  it('shows what is true now when the client got there first', async () => {
    api.listDocumentRequests.mockResolvedValue(state([request()]));
    render(<Panel />);
    await userEvent.click(await screen.findByRole('button', { name: 'Not needed: 1099-INT' }));
    const fresh = state([request({ status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'portal', document: { id: 92, filename: 'interest.pdf', scan_status: 'pending' } })]);
    api.cancelDocumentRequest.mockRejectedValue(new ApiError('“1099-INT” has come in since you opened this page. Nothing was changed.', 409, undefined, { code: 'document_request_changed', ...fresh }));
    await userEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Take it off the list' }));
    expect(await screen.findByText(/has come in since you opened this page/)).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(screen.getByText('The client sent interest.pdf on Dec 12, 2026')).toBeTruthy();
    expect(onClientFile).toHaveBeenCalledTimes(1);
  });
});

describe('Keeping up', () => {
  it('reads the list again when the page says something about the papers changed, and never by itself', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const received = request({ status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'portal', document: { id: 92, filename: 'interest.pdf', scan_status: 'pending' } });
      api.listDocumentRequests.mockResolvedValue(state([received]));
      const { rerender } = render(<Panel />);
      expect(await screen.findByText('Everything you asked for is in.')).toBeTruthy();
      await act(async () => { await vi.advanceTimersByTimeAsync(180_000); });
      expect(api.listDocumentRequests).toHaveBeenCalledTimes(1);

      // The virus check refused the file, so the page's version of the papers changed.
      api.listDocumentRequests.mockResolvedValue(state([request({ file_problem: 'infected' })]));
      rerender(<Panel papersVersion="p2" />);
      expect(await screen.findByText('Waiting for 1 of 1 paper.')).toBeTruthy();
      expect(api.listDocumentRequests).toHaveBeenCalledTimes(2);

      // A list that can't be read again keeps what was there.
      api.listDocumentRequests.mockRejectedValue(new ApiError('Unavailable', 503));
      rerender(<Panel papersVersion="p3" />);
      await waitFor(() => expect(api.listDocumentRequests).toHaveBeenCalledTimes(3));
      expect(screen.getByText('Waiting for 1 of 1 paper.')).toBeTruthy();
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('When the client can’t see the list', () => {
  it('offers to show the return in the portal', async () => {
    const hidden = state([request()], { portal: { portal_on: true, return_shown: false, uploads_on: true, client_has_login: true } });
    api.listDocumentRequests.mockResolvedValueOnce(hidden).mockResolvedValue(state([request()]));
    api.updateReturn.mockResolvedValue({});
    render(<Panel />);
    expect(await screen.findByText('The client can’t see this list yet. Showing this return shows its progress, the documents you ask for and any files marked “Client can see it”. It doesn’t show a bill.')).toBeTruthy();
    await userEvent.click(await screen.findByRole('button', { name: 'Show this return to the client' }));
    expect(api.updateReturn).toHaveBeenCalledWith(71, { portal_visible: true });
    expect(await screen.findByText('The client can now see this return in their portal.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Show this return to the client' })).toBeNull());
  });

  it('says so when showing the return brings its bill along', async () => {
    api.listDocumentRequests.mockResolvedValue(state([request()], { portal: { portal_on: true, return_shown: false, uploads_on: true, client_has_login: true, shows_bill: true } }));
    render(<Panel />);
    expect(await screen.findByText(/any files marked “Client can see it”. It also shows their bill.$/)).toBeTruthy();
  });

  it('says when they have no login', async () => {
    api.listDocumentRequests.mockResolvedValue(state([request()], { portal: { portal_on: true, return_shown: false, uploads_on: true, client_has_login: false } }));
    render(<Panel />);
    expect(await screen.findByText(/This client has no portal login yet/)).toBeTruthy();
  });
});

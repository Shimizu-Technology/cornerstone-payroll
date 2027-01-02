// @vitest-environment jsdom

import { act, cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Link, MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxPracticeContext } from '@/services/tax-practice';
import type { IntakeSubmissionDetail } from '@/services/tax-intake-review';
import { TaxIntakeReview } from './TaxIntakeReview';
import { TaxIntakeSubmissionDetail } from './TaxIntakeSubmissionDetail';

const mocks = vi.hoisted(() => ({
  review: { list: vi.fn(), get: vi.fn(), approveNew: vi.fn(), keepSeparate: vi.fn(), merge: vi.fn(), reject: vi.fn() },
  practice: { getClient: vi.fn(), listClients: vi.fn() },
}));
vi.mock('@/services/tax-intake-review', () => ({ taxIntakeReviewApi: mocks.review }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.practice }));

const ID = '5f0c2a52-8e0f-4a4e-9a51-0d8b1d7f6c11';
const context: TaxPracticeContext = {
  organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee', public_intake_active: true,
};

const submission = (overrides: Partial<IntakeSubmissionDetail> = {}): IntakeSubmissionDetail => ({
  id: ID, status: 'pending_review', source: 'kiosk', first_name: 'Dana', last_name: 'Synthetic', email: 'dana@example.test', tax_year: 2025,
  submitted_at: '2026-12-10T01:00:00Z', matched_tax_client: { id: 11, display_name: 'Dana Synthetic (existing)' }, tax_client_id: null,
  tax_return_id: null, upload_files_count: 2, upload_bytes_total: 2048, upload_open: true, reviewed_at: null, reviewed_by_id: null,
  answers: {
    first_name: 'Dana', last_name: 'Synthetic', email: 'dana@example.test', phone: '671-555-0100', date_of_birth: '****-**-**',
    filing_status: 'single', tax_year: 2025, wants_direct_deposit: true, bank_account_type: 'checking', bank_routing_number: '****1234',
    bank_account_number: '****5678', notification_preference: 'email', dependents: [{ name: 'Kid Synthetic', date_of_birth: '****-**-**' }],
  },
  documents: [
    { id: 1, tax_return_id: null, tax_client_id: null, tax_intake_submission_id: ID, category: 'w2', filename: 'w2-2025.pdf', content_type: 'application/pdf', byte_size: 1024,
      checksum_sha256: 'a'.repeat(64), description: null, client_visible: true, scan_status: 'clean', scanned_at: null, downloadable: false, upload_source: 'public_intake',
      uploaded_by: null, created_at: '2026-12-10T01:00:00Z', updated_at: '2026-12-10T01:00:00Z' },
    { id: 2, tax_return_id: null, tax_client_id: null, tax_intake_submission_id: ID, category: 'id', filename: 'photo-id.jpg', content_type: 'image/jpeg', byte_size: 1024,
      checksum_sha256: 'b'.repeat(64), description: null, client_visible: true, scan_status: 'pending', scanned_at: null, downloadable: false, upload_source: 'public_intake',
      uploaded_by: null, created_at: '2026-12-10T01:00:00Z', updated_at: '2026-12-10T01:00:00Z' },
  ],
  ...overrides,
});

const existingClient = {
  id: 11, client_type: 'individual', display_name: 'Dana Synthetic (existing)', first_name: 'Dana', last_name: 'Synthetic', business_name: null,
  email: 'dana@example.test', phone: '671-555-0199', filing_status: 'single', internal: false, archived: false, date_of_birth: '****-**-**',
  spouse_name: null, spouse_dob: null, mailing_address: null, notification_preference: 'email', has_prior_year_return: true, has_crypto_transactions: false,
  other_income: null, changes_from_prior_year: null, wants_direct_deposit: false, bank_account_type: null, bank_routing_number: '****0026',
  bank_account_number: '****9999', has_bank_details: true, contacts: [], dependents: [], service_types: [],
};

function renderAt(path: string, value: TaxPracticeContext = context) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={value}>
        <Routes>
          <Route path="/tax/intake" element={<TaxIntakeReview />} />
          <Route path="/tax/intake/:submissionId" element={<TaxIntakeSubmissionDetail />} />
        </Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

const reviewed = (status: IntakeSubmissionDetail['status']) => submission({
  status, tax_client_id: status === 'rejected' ? null : 21, tax_return_id: status === 'rejected' ? null : 71, upload_open: false,
  reviewed_at: '2026-12-11T02:00:00Z', reviewed_by_id: 3,
  answers: { ...submission().answers, bank_routing_number: undefined, bank_account_number: undefined, bank_details_scrubbed: true },
});

beforeEach(() => {
  vi.resetAllMocks();
  vi.stubGlobal('scrollTo', vi.fn());
  mocks.review.list.mockResolvedValue({ items: [submission(), submission({ id: 'a'.repeat(8) + '-0000-4000-8000-' + '0'.repeat(12), first_name: 'Lee', matched_tax_client: null, source: 'public_intake' })], page: 1, perPage: 25, hasMore: false });
  mocks.review.get.mockResolvedValue(submission());
  mocks.practice.getClient.mockResolvedValue(existingClient);
  mocks.practice.listClients.mockResolvedValue({ items: [], page: 1, perPage: 8, total: 0 });
});

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

describe('Intake review queue (#991)', () => {
  it('stays dark, with no request, while online tax intake is off', () => {
    renderAt('/tax/intake', { ...context, public_intake_active: false });
    expect(screen.getByRole('heading', { name: 'Online tax intake is off' })).toBeTruthy();
    expect(mocks.review.list).not.toHaveBeenCalled();

    cleanup();
    renderAt(`/tax/intake/${ID}`, { ...context, public_intake_active: undefined });
    expect(screen.getByRole('heading', { name: 'Online tax intake is off' })).toBeTruthy();
    expect(mocks.review.get).not.toHaveBeenCalled();
  });

  it('lists what is waiting with one row of status chips, and flags a matching email for staff', async () => {
    const user = userEvent.setup();
    renderAt('/tax/intake');
    const table = await screen.findByRole('table', { name: 'Intake submissions' });
    expect(mocks.review.list).toHaveBeenCalledWith('pending_review', 1, expect.any(AbortSignal));

    const chips = within(screen.getByRole('group', { name: 'Which submissions' })).getAllByRole('button');
    expect(chips.map((chip) => chip.textContent)).toEqual(['Waiting for review', 'Added as new client', 'Merged', 'Kept separate', 'Rejected']);
    expect(chips[0].getAttribute('aria-pressed')).toBe('true');
    const match = within(table).getByRole('link', { name: 'Dana Synthetic (existing)' });
    expect(match.getAttribute('href')).toBe('/tax/clients/11');
    expect(within(table).getByText('Front desk')).toBeTruthy();
    expect(within(table).getByText('Website')).toBeTruthy();
    expect(screen.queryByText(/pending_review|approve_new|kept_separate/)).toBeNull();

    await user.click(screen.getByRole('button', { name: 'Merged' }));
    expect(mocks.review.list).toHaveBeenLastCalledWith('merged', 1, expect.any(AbortSignal));
  });
});

describe('Intake submission review (#991)', () => {
  it('compares the answers with the matched client using only masked birth dates and bank numbers', async () => {
    renderAt(`/tax/intake/${ID}`);
    expect(await screen.findByRole('heading', { level: 1, name: 'Dana Synthetic' })).toBeTruthy();
    expect(screen.getByText(/The email matches an existing client/)).toBeTruthy();
    const comparison = await screen.findByRole('region', { name: 'Answers beside the client on file' });
    expect(within(comparison).getByText('****5678')).toBeTruthy();
    expect(within(comparison).getByText('****9999')).toBeTruthy();
    expect(within(comparison).getAllByText('Different').length).toBeGreaterThan(0);
    expect(within(comparison).getByText(/Kid Synthetic · birth date given/)).toBeTruthy();
    expect(comparison.textContent).not.toMatch(/\d{9}/);
    const documents = screen.getByRole('region', { name: 'Uploaded documents' });
    expect(within(documents).getByText('Safe to open')).toBeTruthy();
    expect(within(documents).getByText('Checking for viruses')).toBeTruthy();
    expect(mocks.practice.getClient).toHaveBeenCalledWith(11, expect.any(AbortSignal));
  });

  it('merges into the matched client, keeping its bank details unless staff opt in, once per click', async () => {
    const user = userEvent.setup();
    let finish: (value: unknown) => void = () => undefined;
    mocks.review.merge.mockImplementation(() => new Promise((resolve) => { finish = resolve; }));
    renderAt(`/tax/intake/${ID}`);

    await user.click(await screen.findByRole('button', { name: 'Merge into Dana Synthetic (existing)' }));
    const dialog = screen.getByRole('dialog', { name: 'Merge into Dana Synthetic (existing)?' });
    const bank = within(dialog).getByRole('checkbox', { name: /Replace the bank details on file/ }) as HTMLInputElement;
    expect(bank.checked).toBe(false);
    expect(dialog.textContent).toContain('The person’s upload link turns off right away.');
    await user.click(bank);
    const confirm = within(dialog).getByRole('button', { name: 'Merge' });
    await user.click(confirm);
    await user.click(confirm);
    expect(mocks.review.merge).toHaveBeenCalledTimes(1);
    expect(mocks.review.merge).toHaveBeenCalledWith(ID, { tax_client_id: 11, replace_bank_details: true });

    finish({ submission: reviewed('merged') });
    expect(await screen.findByText('Merged into the existing client.')).toBeTruthy();
    expect(screen.getByText(/upload link is turned off/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open the client' }).getAttribute('href')).toBe('/tax/clients/21');
    expect(screen.getByRole('link', { name: 'Open the 2025 return' }).getAttribute('href')).toBe('/tax/returns/71');
    expect(screen.queryByRole('button', { name: /Merge into/ })).toBeNull();
  });

  it('sends replace_bank_details false when the box stays unchecked', async () => {
    const user = userEvent.setup();
    mocks.review.merge.mockResolvedValue({ submission: reviewed('merged') });
    renderAt(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Merge into Dana Synthetic (existing)' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Merge' }));
    expect(mocks.review.merge).toHaveBeenCalledWith(ID, { tax_client_id: 11, replace_bank_details: false });
  });

  it('keeps a matching submission separate as a new client and links to it', async () => {
    const user = userEvent.setup();
    mocks.review.keepSeparate.mockResolvedValue({ submission: reviewed('kept_separate') });
    renderAt(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Keep separate' }));
    const dialog = screen.getByRole('dialog', { name: 'Keep Dana Synthetic separate?' });
    expect(dialog.textContent).toContain('even though the email matches Dana Synthetic (existing)');
    await user.click(within(dialog).getByRole('button', { name: 'Keep separate' }));
    expect(mocks.review.keepSeparate).toHaveBeenCalledWith(ID);
    expect(await screen.findByText(/Kept separate: a new client was added/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open the client' }).getAttribute('href')).toBe('/tax/clients/21');
  });

  it('adds an unmatched submission as a new client', async () => {
    const user = userEvent.setup();
    mocks.review.get.mockResolvedValue(submission({ matched_tax_client: null }));
    mocks.review.approveNew.mockResolvedValue({ submission: reviewed('approved_new') });
    renderAt(`/tax/intake/${ID}`);
    expect(await screen.findByRole('heading', { level: 2, name: 'Answers from the form' })).toBeTruthy();
    expect(screen.queryByText(/The email matches an existing client/)).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Add as new client' }));
    const dialog = screen.getByRole('dialog', { name: 'Add Dana Synthetic as a new client?' });
    expect(dialog.textContent).toContain('a 2025 return');
    await user.click(within(dialog).getByRole('button', { name: 'Add as new client' }));
    expect(mocks.review.approveNew).toHaveBeenCalledWith(ID);
    expect(await screen.findByText('Added as a new client with a return for that tax year.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open the 2025 return' }).getAttribute('href')).toBe('/tax/returns/71');
    expect(mocks.practice.getClient).toHaveBeenLastCalledWith(21, expect.any(AbortSignal));
  });

  it('rejects after a clear warning, and says when the nightly cleanup will finish removing files', async () => {
    const user = userEvent.setup();
    mocks.review.reject.mockResolvedValue({ submission: reviewed('rejected'), storage_purged: false });
    renderAt(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Reject' }));
    const dialog = screen.getByRole('dialog', { name: 'Reject this form?' });
    expect(dialog.textContent).toContain('the 2 uploaded files are deleted');
    expect(dialog.textContent).toContain('This can’t be undone.');
    await user.click(within(dialog).getByRole('button', { name: 'Reject form' }));
    expect(mocks.review.reject).toHaveBeenCalledWith(ID);
    expect(await screen.findByText('Rejected. No client was added.')).toBeTruthy();
    expect(screen.getByText(/upload link is turned off/)).toBeTruthy();
    expect(screen.getByText('Its uploaded files will be removed by the nightly cleanup.')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open the client' })).toBeNull();
  });

  it('explains when someone else already reviewed it, and shows their decision', async () => {
    const user = userEvent.setup();
    mocks.review.approveNew.mockRejectedValue(new ApiError('already', 409, undefined, { code: 'tax_intake_already_reviewed' }));
    mocks.review.get.mockResolvedValueOnce(submission({ matched_tax_client: null })).mockResolvedValueOnce(reviewed('approved_new'));
    renderAt(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Add as new client' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Add as new client' }));
    expect(await screen.findByText('Someone already reviewed this submission. The page now shows what they decided.')).toBeTruthy();
    expect(mocks.review.get).toHaveBeenCalledTimes(2);
  });
});

describe('Intake review fixes (#991 R1)', () => {
  const OTHER_ID = 'a'.repeat(8) + '-0000-4000-8000-' + '1'.repeat(12);
  const clientB = { ...existingClient, id: 12, display_name: 'Bea Sample', first_name: 'Bea', phone: '671-555-7777', bank_account_number: '****7777' };

  function renderWithNext(path: string) {
    return render(
      <MemoryRouter initialEntries={[path]}>
        <TaxPracticeContextProvider value={context}>
          <Routes>
            <Route path="/tax/intake" element={<TaxIntakeReview />} />
            <Route path="/tax/intake/:submissionId" element={<><TaxIntakeSubmissionDetail /><Link to={`/tax/intake/${OTHER_ID}`}>Next form</Link></>} />
          </Routes>
        </TaxPracticeContextProvider>
      </MemoryRouter>,
    );
  }

  it('says only that the queue is unavailable while intake is off', () => {
    renderAt('/tax/intake', { ...context, public_intake_active: false });
    expect(document.body.textContent).toContain('The review queue isn’t available while online tax intake is switched off.');
    expect(document.body.textContent).not.toContain('Nothing is waiting');
  });

  it('keeps a way back when a later page comes back empty', async () => {
    const user = userEvent.setup();
    mocks.review.list.mockResolvedValue({ items: [], page: 2, perPage: 25, hasMore: false });
    renderAt('/tax/intake?page=2');
    expect(await screen.findByRole('heading', { name: 'Nothing more on page 2' })).toBeTruthy();
    expect(screen.queryByText('Nothing waiting for review')).toBeNull();
    await user.click(screen.getByRole('button', { name: /Previous page/ }));
    expect(mocks.review.list).toHaveBeenLastCalledWith('pending_review', 1, expect.any(AbortSignal));
  });

  it('offers only active individual clients to merge into, and never shows one client’s values under another', async () => {
    const user = userEvent.setup();
    let releaseA: (value: unknown) => void = () => undefined;
    let callsForA = 0;
    mocks.practice.getClient.mockImplementation((id: number) => {
      if (id === 12) return Promise.resolve(clientB);
      callsForA += 1;
      return callsForA === 1 ? Promise.resolve(existingClient) : new Promise((resolve) => { releaseA = resolve; });
    });
    mocks.practice.listClients.mockResolvedValue({
      items: [
        { ...clientB },
        { ...existingClient, id: 13, display_name: 'Firm Internal', internal: true },
        { ...existingClient, id: 14, display_name: 'Closed Person', archived: true },
      ],
      page: 1, perPage: 8, total: 3,
    });
    renderAt(`/tax/intake/${ID}`);
    await screen.findByText('****9999');

    await user.click(screen.getByRole('button', { name: 'Merge into Dana Synthetic (existing)' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Merge into a different client' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('combobox', { name: 'Client to merge into' }));
    // Pressing Merge with nobody chosen is said by the box itself, not under the names.
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Merge' }));
    const chooser = within(screen.getByRole('dialog')).getByRole('combobox', { name: 'Client to merge into' });
    expect(document.getElementById(chooser.getAttribute('aria-describedby') ?? '')?.textContent).toBe('Choose the client to merge into.');
    await user.click(chooser);
    const options = await screen.findByRole('listbox', { name: 'Matching clients' });
    expect(within(options).getAllByRole('option').map((option) => option.textContent)).toEqual(['Bea Sample']);
    expect(mocks.practice.listClients).toHaveBeenCalledWith(expect.objectContaining({ client_type: 'individual', archived: 'active' }), expect.any(AbortSignal));

    await user.click(within(options).getByRole('option', { name: 'Bea Sample' }));
    expect(await screen.findByText('****7777')).toBeTruthy();
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Cancel' }));

    await user.click(screen.getByRole('button', { name: 'Merge into Dana Synthetic (existing)' }));
    expect(screen.queryByText('****7777')).toBeNull();
    expect(screen.getByText(/Loading the client on file/)).toBeTruthy();
    await act(async () => { releaseA(existingClient); });
    expect(await screen.findByText('****9999')).toBeTruthy();
  });

  it('says plainly when merging will replace the client’s bank details', async () => {
    const user = userEvent.setup();
    renderAt(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Merge into Dana Synthetic (existing)' }));
    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent).toContain('contact details already on file aren’t overwritten');
    expect(dialog.textContent).toContain('bank details on file are kept');
    expect(dialog.textContent).not.toContain('existing bank details will be replaced');
    await user.click(within(dialog).getByRole('checkbox', { name: /Replace the bank details on file/ }));
    expect(dialog.textContent).toContain('Dana Synthetic (existing)’s existing bank details will be replaced with the ones from this form.');
  });

  it('reloads the client after a review, so details the merge filled in show at once', async () => {
    const user = userEvent.setup();
    mocks.practice.getClient.mockResolvedValueOnce(existingClient).mockResolvedValueOnce({ ...existingClient, mailing_address: '1 Sample Way' });
    mocks.review.merge.mockResolvedValue({ submission: { ...reviewed('merged'), tax_client_id: 11 } });
    renderAt(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Merge into Dana Synthetic (existing)' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: /^Merge$/ }));
    expect(await screen.findByText('1 Sample Way')).toBeTruthy();
    expect(mocks.practice.getClient).toHaveBeenCalledTimes(2);
    expect(mocks.practice.getClient).toHaveBeenLastCalledWith(11, expect.any(AbortSignal));
  });

  it('starts fresh when moving straight to another submission', async () => {
    const user = userEvent.setup();
    mocks.review.get.mockImplementation((id: string) => Promise.resolve(id === ID ? submission() : submission({ id: OTHER_ID, first_name: 'Lee', matched_tax_client: null })));
    mocks.review.keepSeparate.mockResolvedValue({ submission: reviewed('kept_separate') });
    renderWithNext(`/tax/intake/${ID}`);
    await user.click(await screen.findByRole('button', { name: 'Keep separate' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Keep separate' }));
    expect(await screen.findByText(/Kept separate: a new client was added/)).toBeTruthy();

    await user.click(screen.getByRole('link', { name: 'Next form' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Lee Synthetic' })).toBeTruthy();
    expect(screen.queryByText(/Kept separate: a new client was added/)).toBeNull();
    expect(screen.getByRole('button', { name: 'Add as new client' })).toBeTruthy();
  });
});

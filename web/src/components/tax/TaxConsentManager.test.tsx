// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { TaxConsent, TaxDocument } from '@/services/tax-practice';
import { TaxConsentManager } from './TaxConsentManager';

const mocks = vi.hoisted(() => ({
  api: { listConsentsWithForms: vi.fn(), createConsent: vi.fn(), revokeConsent: vi.fn(), listClientReturns: vi.fn(), listDocuments: vi.fn() },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));

const consent = (overrides: Partial<TaxConsent> = {}): TaxConsent => ({
  id: 61, tax_client_id: 5, tax_return_id: null, tax_year: null, consent_kind: 'use', purpose_key: 'payroll_entity_link',
  recipient_name: null, signature_method: 'staff_offline', signer_name: 'Sample Owner', granted_at: '2026-12-01T00:00:00Z',
  expires_at: '2027-12-01T00:00:00Z', status: 'active', active: true, revoked_at: null, revocation_reason: null, ...overrides,
});
const signedCopy = (overrides: Partial<TaxDocument> = {}): TaxDocument => ({
  id: 81, tax_return_id: 71, tax_client_id: 5, category: 'other', filename: 'signed-consent.pdf', content_type: 'application/pdf',
  byte_size: 1000, checksum_sha256: 'b'.repeat(64), description: null, client_visible: false, scan_status: 'clean', scanned_at: null,
  downloadable: true, upload_source: 'staff', uploaded_by: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  ...overrides,
});

beforeEach(() => {
  vi.resetAllMocks();
  mocks.api.listConsentsWithForms.mockResolvedValue({
    consents: [
      consent(),
      consent({ id: 62, consent_kind: 'disclosure', purpose_key: 'third_party_disclosure', recipient_name: 'Example Lender', tax_year: 2026 }),
    ],
    firmForms: [],
  });
  mocks.api.listClientReturns.mockResolvedValue({ returns: [{ id: 71, tax_client_id: 5, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'guam', due_on: null, stage: null, filed_at: null }], meta: { total: 1 } });
  mocks.api.listDocuments.mockResolvedValue({ documents: [signedCopy(), signedCopy({ id: 82, filename: 'still-scanning.pdf', scan_status: 'pending', downloadable: false })], nextAfterId: null });
});
afterEach(cleanup);

async function openRecord() {
  await userEvent.click(await screen.findByRole('button', { name: /Record a signed paper consent/ }));
  return screen.getByRole('dialog', { name: 'Record a signed paper consent' });
}

async function fillCommon(dialog: HTMLElement) {
  await userEvent.type(within(dialog).getByLabelText('Client who signed'), 'Sample Taxpayer');
  await userEvent.type(within(dialog).getByLabelText('Version or date on the form'), '2026-1');
  await userEvent.click(within(dialog).getByLabelText('The wording they signed'));
  await userEvent.paste('I consent to the use of my tax return information.');
  await userEvent.click(within(dialog).getByRole('radio', { name: 'Scanned here' }));
  await userEvent.selectOptions(await within(dialog).findByLabelText('Scan of the signed form'), '81');
}

describe('§7216 consent manager', () => {
  it('keeps Use and Disclosure consents in separate lists', async () => {
    render(<TaxConsentManager clientId={5} />);
    const uses = await screen.findByRole('list', { name: 'Use consents' });
    const disclosures = screen.getByRole('list', { name: 'Disclosure consents' });
    expect(within(uses).getByText('Link this business to its Payroll company')).toBeTruthy();
    expect(within(uses).queryByText(/Example Lender/)).toBeNull();
    expect(within(disclosures).getByText(/shared with Example Lender/)).toBeTruthy();
  });

  it('records one kind per consent, needs a recipient for Disclosure, and offers only clean signed copies', async () => {
    mocks.api.createConsent.mockResolvedValue(consent({ id: 63, consent_kind: 'disclosure', purpose_key: 'third_party_disclosure', recipient_name: 'Example Lender' }));
    render(<TaxConsentManager clientId={5} />);
    const dialog = await openRecord();
    await userEvent.selectOptions(within(dialog).getByLabelText('They agreed to'), 'third_party_disclosure');
    await fillCommon(dialog);
    const evidence = within(dialog).getByLabelText('Scan of the signed form');
    expect(within(evidence).queryByRole('option', { name: /still-scanning/ })).toBeNull();
    await userEvent.click(within(dialog).getByRole('radio', { name: 'One tax year' }));
    await userEvent.type(within(dialog).getByLabelText('Tax year'), '2026');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    expect(await within(dialog).findByText('Name who the information goes to.')).toBeTruthy();
    expect(mocks.api.createConsent).not.toHaveBeenCalled();

    await userEvent.type(within(dialog).getByLabelText('Who receives the information'), 'Example Lender');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    await waitFor(() => expect(mocks.api.createConsent).toHaveBeenCalledTimes(1));
    const [clientId, input] = mocks.api.createConsent.mock.calls[0];
    expect(clientId).toBe(5);
    expect(input).toMatchObject({
      consent_kind: 'disclosure', purpose_key: 'third_party_disclosure', recipient_name: 'Example Lender', tax_year: 2026, tax_return_id: null,
      signer_name: 'Sample Taxpayer', signature_evidence_document_id: 81, disclosure_version: '2026-1', expires_at: null, copy_delivery_channel: 'in_person',
    });
    expect(input.disclosure_text_sha256).toMatch(/^[0-9a-f]{64}$/);
    expect(input.granted_at).toMatch(/T00:00:00\+10:00$/);
    expect(await screen.findByText(/The Disclosure consent is recorded/)).toBeTruthy();
  });

  it('explains a signed copy that already backs the other kind', async () => {
    mocks.api.createConsent.mockRejectedValue(new ApiError('Validation failed', 422, undefined, { code: 'tax_consent_evidence_kind_conflict' }));
    render(<TaxConsentManager clientId={5} />);
    const dialog = await openRecord();
    await fillCommon(dialog);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    expect(await within(dialog).findByText(/already backs a Disclosure consent. Federal rules keep Use and Disclosure consents on separate signed forms/)).toBeTruthy();
    expect(within(dialog).getByText('Choose a different signed copy.')).toBeTruthy();
  });

  it('says a scan isn’t ready yet, and still records paper kept in the file', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [signedCopy({ scan_status: 'pending', downloadable: false })], nextAfterId: null });
    render(<TaxConsentManager clientId={5} />);
    const dialog = await openRecord();
    await userEvent.click(within(dialog).getByRole('radio', { name: 'Scanned here' }));
    const waiting = await within(dialog).findByText(/No scan is ready yet/);
    // The file is for a signed original that's really there, not for a scan still being checked.
    expect(waiting.textContent).not.toMatch(/paper file/);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    expect(mocks.api.createConsent).not.toHaveBeenCalled();
    await userEvent.click(within(dialog).getByRole('radio', { name: 'In our paper file' }));
    expect(within(dialog).queryByText(/No scan is ready yet/)).toBeNull();
  });

  it('takes the wording and version from the firm’s own form', async () => {
    const firmForm = (version: string, from: string | null, until: string | null) => ({
      id: `${version}0`, purpose_key: 'advisory_cross_service', version, title: 'Consent for bookkeeping', expiry_days: 365, builtin: false, in_use_from: from, in_use_until: until,
    });
    mocks.api.listConsentsWithForms.mockResolvedValue({
      consents: [], firmForms: [firmForm('2', '2026-01-01T00:00:00Z', null), firmForm('1', '2024-01-01T00:00:00Z', '2026-01-01T00:00:00Z')],
    });
    mocks.api.createConsent.mockResolvedValue(consent({ id: 66, purpose_key: 'advisory_cross_service', paper_on_file: true }));
    render(<TaxConsentManager clientId={5} />);
    const dialog = await openRecord();
    expect((within(dialog).getByLabelText('Which form?') as HTMLSelectElement).value).toBe('20');
    expect(within(dialog).queryByLabelText('The wording they signed')).toBeNull();
    await userEvent.type(within(dialog).getByLabelText('Client who signed'), 'Sample Taxpayer');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    expect(await within(dialog).findByText('Say where the signed paper is.')).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('radio', { name: 'In our paper file' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    await waitFor(() => expect(mocks.api.createConsent).toHaveBeenCalledTimes(1));
    const input = mocks.api.createConsent.mock.calls[0][1];
    expect(input).toMatchObject({ purpose_key: 'advisory_cross_service', firm_form_id: '20', paper_on_file: true, signer_name: 'Sample Taxpayer' });
    expect(input.disclosure_text_sha256).toBeUndefined();
    expect(input.signature_evidence_document_id).toBeUndefined();

    // A form signed while the older version was in use starts on that version; another form still asks for its wording.
    const again = await openRecord();
    const day = within(again).getByLabelText('Day signed');
    await userEvent.clear(day);
    await userEvent.type(day, '2025-06-02');
    expect((within(again).getByLabelText('Which form?') as HTMLSelectElement).value).toBe('10');
    expect(within(again).queryByRole('option', { name: /version 2/ })).toBeNull();
    await userEvent.selectOptions(within(again).getByLabelText('Which form?'), 'A different form');
    expect(within(again).getByLabelText('The wording they signed')).toBeTruthy();
  });

  it('tells the built-in form from the firm’s own form with the same version, and offers only forms already in use that day', async () => {
    const shared = { purpose_key: 'advisory_cross_service', version: '2026.1', title: 'Consent for bookkeeping', expiry_days: 365 };
    mocks.api.listConsentsWithForms.mockResolvedValue({
      consents: [], firmForms: [
        { ...shared, id: '31', builtin: false, in_use_from: '2026-06-01T01:00:00Z', in_use_until: null },
        { ...shared, id: 'builtin', builtin: true, in_use_from: null, in_use_until: '2026-06-01T01:00:00Z' },
      ],
    });
    mocks.api.createConsent.mockRejectedValue(new ApiError('Refused', 422, undefined, { code: 'tax_consent_form_too_new' }));
    render(<TaxConsentManager clientId={5} />);
    const dialog = await openRecord();
    const which = () => within(dialog).getByLabelText('Which form?') as HTMLSelectElement;
    expect(which().value).toBe('31');
    expect(within(which()).getAllByRole('option').map((option) => option.textContent)).toEqual([
      'Consent for bookkeeping (version 2026.1), in use now', 'Consent for bookkeeping (built-in, version 2026.1), used until Jun 1, 2026', 'A different form',
    ]);
    // A choice made for one day doesn't stick once it's too new for the day they signed.
    await userEvent.selectOptions(which(), '31');
    const day = within(dialog).getByLabelText('Day signed');
    await userEvent.clear(day);
    await userEvent.type(day, '2026-05-20');
    expect(which().value).toBe('builtin');
    expect(within(which()).queryByRole('option', { name: /in use now/ })).toBeNull();

    await userEvent.type(within(dialog).getByLabelText('Client who signed'), 'Sample Taxpayer');
    await userEvent.click(within(dialog).getByRole('radio', { name: 'In our paper file' }));
    expect(within(dialog).getByText(/Choose this only once the signed original is in your file/)).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    await waitFor(() => expect(mocks.api.createConsent.mock.calls[0][1]).toMatchObject({ firm_form_id: 'builtin' }));
    expect(await within(dialog).findByText(/started using that form after the day they signed/)).toBeTruthy();
  });

  it('asks which form was signed when the form changed that day, and records nothing until staff say', async () => {
    const shared = { purpose_key: 'advisory_cross_service', version: '2026.1', title: 'Consent for bookkeeping', expiry_days: 365 };
    mocks.api.listConsentsWithForms.mockResolvedValue({
      consents: [], firmForms: [
        { ...shared, id: '31', builtin: false, in_use_from: '2026-06-01T01:00:00Z', in_use_until: null, body_text: 'New sample wording for [firm name].' },
        { ...shared, id: 'builtin', builtin: true, in_use_from: null, in_use_until: '2026-06-01T01:00:00Z', body_text: 'Old sample wording for [firm name].' },
      ],
    });
    mocks.api.createConsent.mockResolvedValue(consent({ id: 67, purpose_key: 'advisory_cross_service', paper_on_file: true }));
    render(<TaxConsentManager clientId={5} />);
    const dialog = await openRecord();
    const day = within(dialog).getByLabelText('Day signed');
    await userEvent.clear(day);
    await userEvent.type(day, '2026-06-01');
    const which = within(dialog).getByLabelText('Which form did they sign?') as HTMLSelectElement;
    expect(which.value).toBe('');
    expect(within(which).getAllByRole('option').map((option) => option.textContent)).toEqual([
      'Choose the form they signed', 'Consent for bookkeeping (version 2026.1), used from Jun 1, 2026, 11:00 AM Guam time',
      'Consent for bookkeeping (built-in, version 2026.1), used until Jun 1, 2026, 11:00 AM Guam time', 'A different form',
    ]);
    expect(within(dialog).getByText('Old sample wording for [firm name].')).toBeTruthy();
    expect(within(dialog).getByText('New sample wording for [firm name].')).toBeTruthy();

    await userEvent.type(within(dialog).getByLabelText('Client who signed'), 'Sample Taxpayer');
    await userEvent.click(within(dialog).getByRole('radio', { name: 'In our paper file' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    expect(await within(dialog).findByText('Choose the form they signed.')).toBeTruthy();
    expect(mocks.api.createConsent).not.toHaveBeenCalled();

    await userEvent.selectOptions(which, 'builtin');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    await waitFor(() => expect(mocks.api.createConsent.mock.calls[0]?.[1]).toMatchObject({ firm_form_id: 'builtin', firm_form_chosen: true }));
  });

  it('locks the Payroll link to its client-wide Use purpose and tells the panel at once', async () => {
    const onChanged = vi.fn();
    mocks.api.createConsent.mockResolvedValue(consent({ id: 64 }));
    render(<TaxConsentManager clientId={5} purpose="payroll_entity_link" onChanged={onChanged} />);
    expect(screen.queryByRole('list', { name: 'Disclosure consents' })).toBeNull();
    const dialog = await openRecord();
    expect(within(dialog).queryByLabelText('They agreed to')).toBeNull();
    expect(within(dialog).getByText(/covers the whole client/)).toBeTruthy();
    await fillCommon(dialog);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
    expect(mocks.api.createConsent.mock.calls[0][1]).toMatchObject({ consent_kind: 'use', purpose_key: 'payroll_entity_link', tax_year: null, tax_return_id: null });
  });

  it('revokes a consent immediately and reports one already revoked', async () => {
    const onChanged = vi.fn();
    mocks.api.revokeConsent.mockResolvedValueOnce(consent({ status: 'revoked', active: false, revoked_at: '2026-12-08T00:00:00Z' }));
    render(<TaxConsentManager clientId={5} purpose="payroll_entity_link" onChanged={onChanged} />);
    await userEvent.click(await screen.findByRole('button', { name: 'Revoke' }));
    const dialog = screen.getByRole('dialog', { name: 'Revoke this consent?' });
    await userEvent.type(within(dialog).getByLabelText('Reason (optional)'), 'Taxpayer asked');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Revoke consent' }));
    await waitFor(() => expect(mocks.api.revokeConsent).toHaveBeenCalledWith(5, 61, 'Taxpayer asked'));
    expect(onChanged).toHaveBeenCalled();
    expect(await screen.findByText(/is revoked. Anything that relied on it stopped right away/)).toBeTruthy();

    mocks.api.revokeConsent.mockRejectedValueOnce(new ApiError('Already', 409, undefined, { code: 'tax_consent_already_revoked' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Revoke' }));
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Revoke this consent?' })).getByRole('button', { name: 'Revoke consent' }));
    expect(await screen.findByText('This consent was already revoked, so nothing changed.')).toBeTruthy();
  });

  it('on a return, marks consents for another tax year as not covering it', async () => {
    mocks.api.listConsentsWithForms.mockResolvedValue({
      consents: [
        consent({ id: 70, purpose_key: 'advisory_cross_service', tax_year: 2025 }),
        consent({ id: 71, purpose_key: 'advisory_cross_service', tax_year: 2026, signer_name: 'Current Year Signer' }),
      ],
      firmForms: [],
    });
    render(<TaxConsentManager clientId={5} returnId={71} returnYear={2026} />);
    const uses = await screen.findByRole('list', { name: 'Use consents' });
    const items = within(uses).getAllByRole('listitem');
    expect(within(items[0]).getByText('Does not cover this return')).toBeTruthy();
    expect(within(items[1]).queryByText('Does not cover this return')).toBeNull();
  });

  it('on a return, offers “This return” as the scope', async () => {
    mocks.api.createConsent.mockResolvedValue(consent({ id: 65, purpose_key: 'advisory_cross_service', tax_return_id: 71 }));
    render(<TaxConsentManager clientId={5} returnId={71} returnYear={2026} />);
    const dialog = await openRecord();
    expect(within(dialog).getByRole('radio', { name: 'This return' }).getAttribute('aria-checked')).toBe('true');
    await fillCommon(dialog);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record consent' }));
    await waitFor(() => expect(mocks.api.createConsent).toHaveBeenCalled());
    expect(mocks.api.createConsent.mock.calls[0][1]).toMatchObject({ consent_kind: 'use', purpose_key: 'advisory_cross_service', tax_return_id: 71, tax_year: null });
  });
});

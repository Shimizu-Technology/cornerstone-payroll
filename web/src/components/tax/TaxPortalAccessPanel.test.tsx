// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { TaxClientDetail } from '@/services/tax-practice';
import type { StaffPortalLink, TaxPortalEmailHold, TaxPortalShareRequest } from '@/services/tax-portal-access';

// Every person and address here is fictional.

const mocks = vi.hoisted(() => ({
  access: { list: vi.fn(), invite: vi.fn(), revoke: vi.fn(), shareRequests: vi.fn(), dismissShareRequest: vi.fn() },
  practice: { listClientReturns: vi.fn(), listDocuments: vi.fn(), listConsents: vi.fn() },
  invites: { show: vi.fn() },
}));
vi.mock('@/services/tax-portal-access', () => ({ taxPortalAccessApi: mocks.access }));
vi.mock('@/services/tax-portal-invites', () => ({ portalInvitesApi: mocks.invites }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.practice }));

import { ApiError } from '@/services/api';
import { TaxPortalAccessPanel } from './TaxPortalAccessPanel';

const client = {
  id: 5, client_type: 'individual', display_name: 'Sample Taxpayer', filing_status: 'single', archived: false, internal: false,
} as TaxClientDetail;

function link(overrides: Partial<StaffPortalLink> = {}): StaffPortalLink {
  return {
    id: 21, tax_client_id: 5, relationship: 'self', authorization_basis: 'self', status: 'active', invited_email: 'sample.taxpayer@example.test',
    notification_preference: 'email', authority_document_id: null, tax_return_consent_id: null, authorization_notes: null, user_id: 9,
    invited_by_id: 3, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: '2026-12-15T00:00:00Z', invite_expired: false,
    accepted_at: '2026-12-02T00:00:00Z', revoked_at: null, revoked_by_id: null, revocation_reason: null, ...overrides,
  };
}

const RELEASED: TaxPortalEmailHold = { held: false, released: true, reason: 'released' };
const HELD: TaxPortalEmailHold = { held: true, released: false, reason: 'env_unset' };

function access(links: StaffPortalLink[], emailHold: TaxPortalEmailHold = RELEASED) {
  return { links, email_hold: emailHold };
}

function renderPanel(portalActive = true) {
  return render(<MemoryRouter><TaxPortalAccessPanel client={client} portalActive={portalActive} /></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.access.list.mockResolvedValue(access([link()]));
  mocks.access.shareRequests.mockResolvedValue({ share_requests: [], can_invite: true });
  mocks.practice.listClientReturns.mockResolvedValue({ returns: [{ id: 71, tax_year: 2026, return_type: 'individual' }] });
  mocks.practice.listDocuments.mockResolvedValue({ documents: [
    { id: 601, filename: 'signed-form-2848.pdf', category: 'other', downloadable: true },
    { id: 602, filename: 'still-scanning.pdf', category: 'other', downloadable: false },
  ], nextAfterId: null });
  mocks.practice.listConsents.mockResolvedValue([]);
});
afterEach(cleanup);

describe('Staff Portal Access', () => {
  it('lists links with their status and the reason access was allowed', async () => {
    mocks.access.list.mockResolvedValue(access([
      link(),
      link({ id: 22, relationship: 'spouse', authorization_basis: 'form_8821', status: 'invited', invited_email: 'sample.spouse@example.test', accepted_at: null, user_id: null }),
      link({ id: 23, relationship: 'parent', authorization_basis: 'form_2848_poa', status: 'revoked', revoked_at: '2026-12-04T00:00:00Z', revocation_reason: 'No longer needed' }),
    ]));
    renderPanel();
    const spouse = (await screen.findByText('sample.spouse@example.test')).closest('li') as HTMLElement;
    expect(within(spouse).getByText('Invited')).toBeTruthy();
    expect(within(spouse).getByText('Why they’re allowed: Tax information authorization (Form 8821)')).toBeTruthy();
    // The taxpayer's own row has their name.
    const own = screen.getByText('Sample Taxpayer').closest('li') as HTMLElement;
    expect(within(own).getByText('The taxpayer')).toBeTruthy();
    expect(within(spouse).getByRole('button', { name: 'Cancel invitation' })).toBeTruthy();
    const parent = screen.getByText('Parent').closest('li') as HTMLElement;
    expect(within(parent).getByText('Access ended')).toBeTruthy();
    expect(within(parent).queryByRole('button')).toBeNull();
  });

  it('needs a reason and the signed form before inviting someone other than the taxpayer', async () => {
    mocks.access.invite.mockResolvedValue({
      link: link({ id: 24, relationship: 'parent', authorization_basis: 'form_2848_poa', status: 'invited', invited_email: 'sample.parent@example.test', accepted_at: null, user_id: null, authority_document_id: 601 }),
      invite_token: 'e'.repeat(64),
      invite_url: `https://sample-firm.portal.portal-base.example.test/invite#token=${'e'.repeat(64)}`,
      email_hold: RELEASED,
    });
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: 'Invite someone' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.selectOptions(within(dialog).getByLabelText('Who is this?'), 'parent');
    await userEvent.type(within(dialog).getByLabelText('Their email'), 'sample.parent@example.test');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    expect(within(dialog).getByText('Choose why this person is allowed access.')).toBeTruthy();
    expect(mocks.access.invite).not.toHaveBeenCalled();

    // A joint-return basis isn't offered to a parent, and a single filer has no joint spouse.
    const basis = within(dialog).getByLabelText('Why are they allowed access?');
    expect(within(basis).queryByRole('option', { name: 'Spouse on a joint return' })).toBeNull();
    await userEvent.selectOptions(basis, 'form_2848_poa');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    expect(within(dialog).getByText('Choose the signed authority document.')).toBeTruthy();

    const documentSelect = within(dialog).getByLabelText('Signed authority document');
    await waitFor(() => expect(within(documentSelect).getAllByRole('option')).toHaveLength(2));
    expect(within(documentSelect).queryByRole('option', { name: /still-scanning/ })).toBeNull();
    await userEvent.selectOptions(documentSelect, '601');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    await waitFor(() => expect(mocks.access.invite).toHaveBeenCalledWith(5, {
      relationship: 'parent', invited_email: 'sample.parent@example.test', authorization_basis: 'form_2848_poa', authority_document_id: 601,
    }));

    const ready = await screen.findByRole('dialog', { name: 'Invitation ready' });
    expect((within(ready).getByLabelText('Invitation link') as HTMLInputElement).value).toBe(`https://sample-firm.portal.portal-base.example.test/invite#token=${'e'.repeat(64)}`);
    expect(within(ready).getByText(/It won’t be shown again/)).toBeTruthy();
  });

  it('starts the invitation from the client’s signed request, and can turn it down', async () => {
    const request: TaxPortalShareRequest = {
      id: 81, tax_client_id: 5, client_name: 'Sample Taxpayer', person_name: 'Sample Son', email: 'sample.son@example.test', relationship: 'child',
      link_relationship: 'authorized_representative', tax_return_consent_id: 44, tax_year: null, consent_expires_at: '2027-12-03T00:00:00Z', requested_at: '2026-12-03T00:00:00Z',
    };
    mocks.access.shareRequests.mockResolvedValue({ share_requests: [request], can_invite: true });
    mocks.practice.listConsents.mockResolvedValue([{
      id: 44, purpose_key: 'portal_third_party_access', consent_kind: 'disclosure', status: 'active', recipient_name: 'Sample Son', signer_name: 'Sample Taxpayer',
      granted_at: '2026-12-03T00:00:00Z', expires_at: '2027-12-03T00:00:00Z', tax_year: null, tax_return_id: null,
    }]);
    mocks.access.invite.mockResolvedValue({ link: link({ id: 23, relationship: 'authorized_representative', status: 'invited' }), invitation_token: 'e'.repeat(64), invitation_url: null, expires_at: '2026-12-18T00:00:00Z', email: { status: 'not_sent', code: 'held' } });
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: 'Invite Sample' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('sample.son@example.test')).toBeTruthy();
    expect(within(dialog).getByText('All of Sample Taxpayer’s returns')).toBeTruthy();
    expect(within(dialog).getByText(/Filled in from the form Sample Taxpayer signed/)).toBeTruthy();
    await waitFor(() => expect(mocks.practice.listConsents).toHaveBeenCalled());
    expect(mocks.access.invite).not.toHaveBeenCalled();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    await waitFor(() => expect(mocks.access.invite).toHaveBeenCalledWith(5, {
      relationship: 'authorized_representative', invited_email: 'sample.son@example.test', authorization_basis: 'sec_7216_disclosure_consent', tax_return_consent_id: 44,
    }));

    cleanup();
    mocks.access.dismissShareRequest.mockResolvedValue({ share_request: { id: 81, status: 'dismissed' } });
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: 'Don’t invite' }));
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Don’t invite' }));
    await waitFor(() => expect(mocks.access.dismissShareRequest).toHaveBeenCalledWith(81));
    expect(await screen.findByText(/Sample Son won’t be invited/)).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Waiting for you to invite' })).toBeNull();
  });

  it('invites only the address the client named, and says what the person will see', async () => {
    const consents = [
      { id: 44, consent_kind: 'disclosure', purpose_key: 'portal_third_party_access', recipient_name: 'Tomas Sample', tax_year: 2026, tax_return_id: null, status: 'active', granted_at: '2026-12-10T00:00:00Z' },
      { id: 45, consent_kind: 'disclosure', purpose_key: 'portal_third_party_access', recipient_name: 'Ana Sample', tax_year: null, tax_return_id: null, status: 'active', granted_at: '2026-12-10T00:00:00Z' },
      { id: 46, consent_kind: 'disclosure', purpose_key: 'portal_third_party_access', recipient_name: 'Luz Sample', tax_year: null, tax_return_id: 71, status: 'active', granted_at: '2026-12-10T00:00:00Z' },
    ];
    mocks.practice.listConsents.mockResolvedValue(consents);
    mocks.access.shareRequests.mockResolvedValue({ can_invite: true, share_requests: [{
      id: 81, tax_client_id: 5, client_name: 'Sample Taxpayer', person_name: 'Tomas Sample', email: 'tomas@example.test', relationship: 'child',
      link_relationship: 'authorized_representative', tax_return_consent_id: 44, tax_year: 2026, consent_expires_at: '2027-12-10T00:00:00Z', requested_at: '2026-12-10T00:00:00Z',
    }] });
    renderPanel();
    // Even from "Invite someone", choosing the consent brings the address the client gave.
    await screen.findByText('Waiting for you to invite');
    await userEvent.click(screen.getByRole('button', { name: 'Invite someone' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.selectOptions(within(dialog).getByLabelText('Who is this?'), 'authorized_representative');
    await userEvent.type(within(dialog).getByLabelText('Their email'), 'someone.else@example.test');
    await userEvent.selectOptions(within(dialog).getByLabelText('Why are they allowed access?'), 'sec_7216_disclosure_consent');
    const consent = within(dialog).getByLabelText('Client’s signed consent to share access');
    await within(dialog).findByRole('option', { name: /Tomas Sample/ });

    await userEvent.selectOptions(consent, '46');
    expect(within(dialog).getByText('Only the one return this consent names')).toBeTruthy();
    await userEvent.selectOptions(consent, '45');
    expect(within(dialog).getByText('All of Sample Taxpayer’s returns')).toBeTruthy();
    expect(within(dialog).getByLabelText('Their email')).toBeTruthy();
    await userEvent.selectOptions(consent, '44');
    expect(within(dialog).getByText('Only the 2026 return')).toBeTruthy();
    expect(within(dialog).queryByLabelText('Their email')).toBeNull();
    expect(within(dialog).getByText('tomas@example.test')).toBeTruthy();
    // Dismissing the request would not free the address, so it isn't offered as the way.
    expect(within(dialog).getByText(/To invite a different one, take back their consent under Consents/)).toBeTruthy();

    const refusal = 'Sample asked you to invite tomas@example.test. To invite a different address, revoke this consent under Consents, then ask them to sign the form again in their portal with the new address.';
    mocks.access.invite.mockRejectedValue(new ApiError(refusal, 422, undefined, { code: 'share_request_email_mismatch' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    await waitFor(() => expect(mocks.access.invite).toHaveBeenCalledWith(5, expect.objectContaining({ invited_email: 'tomas@example.test', tax_return_consent_id: 44 })));
    expect(await within(dialog).findByText(`${refusal} Nothing was sent.`)).toBeTruthy();
  });

  it('explains a refusal in plain words', async () => {
    mocks.access.invite.mockRejectedValue(new ApiError('exists', 409, undefined, { code: 'portal_self_link_exists', error: 'exists' }));
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: 'Invite someone' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Their email'), 'sample.taxpayer@example.test');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    expect(await within(dialog).findByText(/already has an active taxpayer link/)).toBeTruthy();
  });

  it('ends access right away after confirming', async () => {
    mocks.access.revoke.mockResolvedValue(link({ status: 'revoked', revoked_at: '2026-12-05T00:00:00Z' }));
    renderPanel();
    const row = (await screen.findByText('sample.taxpayer@example.test')).closest('li') as HTMLElement;
    await userEvent.click(within(row).getByRole('button', { name: 'End access' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText(/Reason/), 'Client asked');
    await userEvent.click(within(dialog).getByRole('button', { name: 'End access' }));
    await waitFor(() => expect(mocks.access.revoke).toHaveBeenCalledWith(5, 21, 'Client asked'));
    expect(await screen.findByText(/Access ended for sample.taxpayer@example.test/)).toBeTruthy();
  });

  it('sends no invitations while the portal is off, but still lists and ends access', async () => {
    renderPanel(false);
    expect(await screen.findByText(/The tax portal is off for your firm/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Invite someone' })).toBeNull();
    expect(screen.getByRole('button', { name: 'End access' })).toBeTruthy();
  });

  it('says client emails are on hold for this firm, including on a new invitation', async () => {
    mocks.access.invite.mockResolvedValue({
      link: link({ id: 25, status: 'invited', accepted_at: null, user_id: null }),
      invite_token: 'f'.repeat(64),
      invite_url: `https://sample-firm.portal.portal-base.example.test/invite#token=${'f'.repeat(64)}`,
      email_hold: HELD,
    });
    mocks.access.list.mockResolvedValue(access([], HELD));
    renderPanel();
    expect(await screen.findByText('Client emails are on hold for this firm.')).toBeTruthy();
    expect(screen.getByText(/An invitation you create here is a link you send yourself/)).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Invite someone' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Their email'), 'sample.taxpayer@example.test');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    const ready = await screen.findByRole('dialog', { name: 'Invitation ready' });
    expect(within(ready).getByText(/so the portal didn’t email this invitation/)).toBeTruthy();
  });

  it('emails a new invitation in the background and says once it went out', async () => {
    mocks.access.invite.mockResolvedValue({
      link: link({ id: 26, status: 'invited', accepted_at: null, user_id: null }),
      invite_token: 'e'.repeat(64),
      invite_url: `https://sample-firm.portal.portal-base.example.test/invite#token=${'e'.repeat(64)}`,
      email_hold: RELEASED,
      email: { status: 'queued', batch_id: 44 },
    });
    mocks.invites.show.mockResolvedValue({
      batch: { id: 44, kind: 'single', state: 'finished', total: 1, done: 1, sent: 1, skipped: 0, failed: 0 }, results: [], meta: { page: 1, per_page: 100, total: 1 },
    });
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: 'Invite someone' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Their email'), 'sample.taxpayer@example.test');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create invitation' }));
    const ready = await screen.findByRole('dialog', { name: 'Invitation ready' });
    expect(await within(ready).findByText(/The portal emailed this invitation/)).toBeTruthy();
    expect(mocks.invites.show).toHaveBeenCalledWith(44, {}, expect.any(AbortSignal));
    expect(within(ready).getByRole('button', { name: /Copy link/ })).toBeTruthy();
  });

  it('shows no hold notice once the firm is released', async () => {
    renderPanel();
    expect(await screen.findByText('sample.taxpayer@example.test')).toBeTruthy();
    expect(screen.queryByText(/Client emails are on hold/)).toBeNull();
  });
});

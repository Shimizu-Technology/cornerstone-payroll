// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { TaxConsent } from '@/services/tax-practice';
import { TaxPayrollLinkPanel } from './TaxPayrollLinkPanel';

const mocks = vi.hoisted(() => ({
  api: {
    getPayrollLink: vi.fn(), listConsents: vi.fn(), listConsentsWithForms: vi.fn(), linkPayrollCompany: vi.fn(), unlinkPayrollCompany: vi.fn(), revokeConsent: vi.fn(),
    createConsent: vi.fn(), listClientReturns: vi.fn(), listDocuments: vi.fn(),
  },
  role: 'org_admin',
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 3, role: mocks.role } }) }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ companies: [{ id: 8, name: 'Example Trading Payroll', organization_id: 1 }, { id: 9, name: 'Other Firm Client', organization_id: 2 }] }),
}));

const consent = (overrides: Partial<TaxConsent> = {}): TaxConsent => ({
  id: 61, tax_client_id: 5, tax_return_id: null, tax_year: null, consent_kind: 'use', purpose_key: 'payroll_entity_link',
  recipient_name: null, signature_method: 'staff_offline', signer_name: 'Sample Owner', granted_at: '2026-12-01T00:00:00Z',
  expires_at: '2027-12-01T00:00:00Z', status: 'active', active: true, revoked_at: null, revocation_reason: null, ...overrides,
});

const refusal = (code: string, status: number) => new ApiError('Refused', status, undefined, { code });

/** The panel checks for an active consent; the consents list below it also gets the firm's own forms. */
function withConsents(consents: TaxConsent[]) {
  mocks.api.listConsents.mockResolvedValue(consents);
  mocks.api.listConsentsWithForms.mockResolvedValue({ consents, firmForms: [] });
}

function renderPanel() {
  return render(<TaxPayrollLinkPanel clientId={5} clientName="Example Trading LLC" organizationId={1} />);
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.role = 'org_admin';
});
afterEach(cleanup);

describe('Consented Payroll company link', () => {
  it('shows cross-module reads on while the Use consent is active, with a way to unlink', async () => {
    mocks.api.getPayrollLink.mockResolvedValue({ tax_client_id: 5, linked: true, company: { id: 8, name: 'Example Trading Payroll' }, consent: { id: 61, purpose_key: 'payroll_entity_link', consent_kind: 'use', granted_at: '2026-12-01T00:00:00Z', expires_at: '2027-12-01T00:00:00Z' }, returns: [] });
    withConsents([consent(), consent({ id: 60, purpose_key: 'advisory_cross_service' })]);
    mocks.api.unlinkPayrollCompany.mockResolvedValue({ tax_client_id: 5, linked: false });
    renderPanel();
    expect(await screen.findByText('Linked to Example Trading Payroll.')).toBeTruthy();
    expect((await screen.findAllByText('Active')).length).toBe(1);
    mocks.api.getPayrollLink.mockRejectedValue(refusal('payroll_link_missing', 404));
    await userEvent.click(screen.getByRole('button', { name: /Unlink/ }));
    const dialog = screen.getByRole('dialog', { name: 'Unlink the Payroll company?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Unlink company' }));
    await waitFor(() => expect(mocks.api.unlinkPayrollCompany).toHaveBeenCalledWith(5));
    expect(await screen.findByText(/Ready to link/)).toBeTruthy();
  });

  it('shows a link blocked the moment its consent is revoked, with the next step', async () => {
    mocks.api.getPayrollLink.mockRejectedValue(refusal('tax_consent_required', 403));
    withConsents([consent({ status: 'revoked', active: false, revoked_at: '2026-12-07T00:00:00Z' })]);
    renderPanel();
    expect(await screen.findByText('Linked, but blocked.')).toBeTruthy();
    expect(screen.getByText(/record a new signed consent for linking to Payroll below, or unlink/)).toBeTruthy();
    expect(await screen.findByText('Revoked')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Link company/ })).toBeNull();
  });

  it('asks for a signed consent before linking when none is active', async () => {
    mocks.api.getPayrollLink.mockRejectedValue(refusal('payroll_link_missing', 404));
    withConsents([consent({ status: 'expired', active: false })]);
    renderPanel();
    expect(await screen.findByText('Not linked.')).toBeTruthy();
    expect(screen.getByText(/the taxpayer must sign a consent/)).toBeTruthy();
    expect(await screen.findByText('Expired')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Link company/ })).toBeNull();
  });

  it('links to a Payroll company in the same organization while consent is active', async () => {
    mocks.api.getPayrollLink.mockRejectedValueOnce(refusal('payroll_link_missing', 404));
    withConsents([consent()]);
    mocks.api.linkPayrollCompany.mockResolvedValue({ tax_client_id: 5, linked: true });
    renderPanel();
    const select = await screen.findByLabelText('Payroll company');
    expect(within(select).queryByText('Other Firm Client')).toBeNull();
    await userEvent.selectOptions(select, '8');
    mocks.api.getPayrollLink.mockResolvedValue({ tax_client_id: 5, linked: true, company: { id: 8, name: 'Example Trading Payroll' }, consent: { id: 61, purpose_key: 'payroll_entity_link', consent_kind: 'use', granted_at: '2026-12-01T00:00:00Z', expires_at: '2027-12-01T00:00:00Z' }, returns: [] });
    await userEvent.click(screen.getByRole('button', { name: /Link company/ }));
    expect(mocks.api.linkPayrollCompany).toHaveBeenCalledWith(5, 8);
    expect(await screen.findByText('Linked to Example Trading Payroll.')).toBeTruthy();
  });

  it('asks a Tax-only login for the Payroll client number, since it can’t list Payroll companies', async () => {
    mocks.role = 'tax_only';
    mocks.api.getPayrollLink.mockRejectedValue(refusal('payroll_link_missing', 404));
    withConsents([consent()]);
    mocks.api.linkPayrollCompany.mockRejectedValue(new ApiError('Refused', 422, undefined, { code: 'payroll_company_invalid' }));
    renderPanel();
    await userEvent.type(await screen.findByLabelText('Payroll client number'), '77');
    await userEvent.click(screen.getByRole('button', { name: /Link company/ }));
    expect(await screen.findByText(/isn’t in your organization/)).toBeTruthy();
  });

  it('blocks the link the moment its consent is revoked here', async () => {
    mocks.api.getPayrollLink.mockResolvedValueOnce({ tax_client_id: 5, linked: true, company: { id: 8, name: 'Example Trading Payroll' }, consent: { id: 61, purpose_key: 'payroll_entity_link', consent_kind: 'use', granted_at: '2026-12-01T00:00:00Z', expires_at: '2027-12-01T00:00:00Z' }, returns: [] });
    withConsents([consent()]);
    mocks.api.revokeConsent.mockResolvedValue(consent({ status: 'revoked', active: false, revoked_at: '2026-12-08T00:00:00Z' }));
    renderPanel();
    expect(await screen.findByText('Linked to Example Trading Payroll.')).toBeTruthy();
    // Wait for the consent list to load before the mocks switch to the revoked answers.
    const revoke = await screen.findByRole('button', { name: 'Revoke' });
    mocks.api.getPayrollLink.mockRejectedValue(refusal('tax_consent_required', 403));
    withConsents([consent({ status: 'revoked', active: false, revoked_at: '2026-12-08T00:00:00Z' })]);
    await userEvent.click(revoke);
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Revoke this consent?' })).getByRole('button', { name: 'Revoke consent' }));
    expect(await screen.findByText('Linked, but blocked.')).toBeTruthy();
    expect(mocks.api.revokeConsent).toHaveBeenCalledWith(5, 61, undefined);
  });
});

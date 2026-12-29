// @vitest-environment jsdom
// Dec 29 blind test: approving also sends to the client, the status says whose
// approval is done, and people who can't record a client's yes are told who can.
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import type { ComponentProps } from 'react';
import { PayRunProcessingActions, PayRunStepAction } from './PayRunProcessingActions';
import { PayRunBlockers } from './PayRunBlockers';
import { payRunNextStep } from './payRunWorkflow';
import { setClerkImpersonating } from '@/lib/support-session';

const team = vi.hoisted(() => ({ canRead: false, get: vi.fn() }));
vi.mock('@/hooks/useSelectedCompanyCapability', async importOriginal => ({
  ...await importOriginal<typeof import('@/hooks/useSelectedCompanyCapability')>(),
  useOptionalSelectedCompanyCapability: () => team.canRead,
}));
vi.mock('@/services/portal-notifications-api', () => ({ portalAlertRecipientsApi: { get: team.get } }));

afterEach(() => { cleanup(); setClerkImpersonating(false); team.canRead = false; team.get.mockReset(); });

function actions(payPeriod: Record<string, unknown>, overrides: Record<string, unknown> = {}) {
  return {
    companyId: 1, payRunId: 2, payPeriod: { id: 2, run_purpose: 'regular', ...payPeriod },
    canEditPayPeriod: true, hasManualHours: true, calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [],
    handleRunPayroll: vi.fn(), handleApprove: vi.fn(), setCommitPeriodId: vi.fn(),
    ...overrides,
  } as unknown as ComponentProps<typeof PayRunProcessingActions>;
}

const sent = { id: 91, revision: 2, status: 'pending', published_at: '2026-12-20T00:00:00Z', checksum_short: 'abc' };

it('names the approve button for what it does when the client must approve, and leaves it alone otherwise', () => {
  const view = render(<MemoryRouter><PayRunProcessingActions {...actions({ status: 'calculated', client_payroll_approval_required: true }, { isCalculated: true })} /></MemoryRouter>);
  expect(screen.getByRole('button', { name: 'Approve and send to client' })).toBeTruthy();
  view.unmount();
  render(<MemoryRouter><PayRunProcessingActions {...actions({ status: 'calculated', client_payroll_approval_required: false }, { isCalculated: true })} /></MemoryRouter>);
  expect(screen.getByRole('button', { name: 'Approve' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: /send to client/ })).toBeNull();
});

it('the next step says approve and send only when the client must approve', () => {
  expect(payRunNextStep('calculated', undefined, true).text).toBe('Review employee pay, then approve and send to the client');
  expect(payRunNextStep('calculated').text).toBe('Review employee pay, then approve');
});

it('shows the approval hold beside Commit and links to the review card', () => {
  const props = actions({ status: 'approved', client_payroll_approval_required: true, payroll_review: sent, can_override_client_approval: false }, { isApproved: true });
  render(<MemoryRouter><PayRunStepAction {...props} step="commit" /></MemoryRouter>);
  const reason = screen.getByText(/Waiting for the client to approve before you can commit\. Approved by your firm\./);
  expect(reason.textContent).not.toContain('Ask your firm admin');
  // The link only shows where things stand; it isn't an action.
  expect(screen.getByRole('link', { name: 'See the client approval status' }).getAttribute('href')).toContain('#payroll-client-review');
});

it('does not tell a firm admin to ask a firm admin', () => {
  const props = actions({ status: 'approved', client_payroll_approval_required: true, payroll_review: sent, can_override_client_approval: true }, { isApproved: true });
  render(<MemoryRouter><PayRunStepAction {...props} step="commit" /></MemoryRouter>);
  expect(screen.getByText(/Waiting for the client to approve.*Approved by your firm/)).toBeTruthy();
  expect(screen.queryByText(/Ask your firm admin/)).toBeNull();
});

function banner(extra: Record<string, unknown>) {
  const props = { part: 'approval', reloadClientReview: vi.fn(), openClientApproval: vi.fn(),
    payPeriod: { id: 12, company_id: 3, status: 'approved', client_payroll_approval_required: true, payroll_review: sent, ...extra },
  } as unknown as ComponentProps<typeof PayRunBlockers>;
  return render(<MemoryRouter><PayRunBlockers {...props} /></MemoryRouter>);
}

it('the client review card says the firm approved and the client is awaited', () => {
  banner({});
  expect(screen.getByText(/Waiting for the client to approve · Approved by your firm/)).toBeTruthy();
  expect(screen.getByText('Your firm approved this payroll and sent it to the client. The client approves it in their portal, then you can commit.')).toBeTruthy();
});

it('tells someone who cannot record the client’s yes that a firm admin can, without showing the admin buttons', () => {
  banner({ can_override_client_approval: false, can_record_client_approval: false });
  expect(screen.getByText('Did the client say yes by phone or email? You can’t record it yourself. Ask your firm admin.')).toBeTruthy();
  expect(team.get).not.toHaveBeenCalled();
  expect(screen.queryByRole('button', { name: 'Approve for client' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Record Email Approval' })).toBeNull();
});

it('tells a firm admin when to use each way of recording the client’s yes', () => {
  banner({ can_override_client_approval: true, can_record_client_approval: true });
  expect(screen.getByText('Did the client say yes outside the portal?')).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Record Email Approval' })).toBeTruthy();
  expect(screen.getByText(/Use this when a client manager with a portal login said yes in writing\..*This counts as the client’s approval\./)).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Approve for client' })).toBeTruthy();
  expect(screen.getByText(/Use this when the client said yes by phone or in person\..*The client can see the reason you give\./)).toBeTruthy();
});

it.each([
  { scenario: 'before a preview is published', payroll_review: { ...sent, published_at: null }, impersonating: false, message: /Roll back approval, then use .* to send the payroll first/ },
  { scenario: 'before a preview is published, during Sign in as', payroll_review: { ...sent, published_at: null }, impersonating: true, message: /Roll back approval, then use .* to send the payroll first/ },
  { scenario: 'during Sign in as', payroll_review: sent, impersonating: true, message: /Exit Sign in as first. Ask your firm admin to record the client’s yes if you don’t have access/ },
])('gives the next step $scenario once in the review card', ({ payroll_review, impersonating, message }) => {
  setClerkImpersonating(impersonating);
  const period = { status: 'approved', client_payroll_approval_required: true, payroll_review,
    can_record_client_approval: !impersonating, can_override_client_approval: !impersonating };
  banner(period);
  render(<MemoryRouter><PayRunStepAction {...actions(period, { isApproved: true })} step="commit" /></MemoryRouter>);
  expect(screen.getAllByText(message)).toHaveLength(1);
  expect(screen.queryByText(/You can’t record it yourself/)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Approve for client' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Record Email Approval' })).toBeNull();
});

it('keeps the old wording when client approval is off', () => {
  const props = { part: 'approval', payPeriod: { id: 12, status: 'approved', client_payroll_approval_required: false, payroll_review: sent } } as unknown as ComponentProps<typeof PayRunBlockers>;
  render(<MemoryRouter><PayRunBlockers {...props} /></MemoryRouter>);
  expect(screen.getByText(/Client review revision 2 · Client review disabled/)).toBeTruthy();
  expect(screen.queryByText(/Approved by your firm/)).toBeNull();
  expect(screen.queryByText(/Ask your firm admin/)).toBeNull();
});

it.each([
  ['changes_requested', 'Client asked for changes'],
  ['approved', 'Client approved'],
])('shows the client answer for %s before the firm status', (status, label) => {
  banner({ payroll_review: { ...sent, status } });
  expect(screen.getByText(`${label} · Approved by your firm`)).toBeTruthy();
});

it('names the firm admins this login can see in the client account team', async () => {
  team.canRead = true;
  team.get.mockResolvedValue({ data: { company_id: 3, eligible_users: [
    { name: 'Rin Example', role: 'org_admin' },
    { name: 'Ari Sample', role: 'admin' },
    { name: 'Sage Example', role: 'manager' },
    { role: 'org_admin' },
  ] } });
  banner({ can_override_client_approval: false, can_record_client_approval: false });
  expect(await screen.findByText(/Ask Rin Example or Ari Sample\./)).toBeTruthy();
  expect(screen.queryByText(/Ask your firm admin/)).toBeNull();
  expect(team.get).toHaveBeenCalledExactlyOnceWith(3);
});

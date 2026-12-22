// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SelfApprovalSettings } from '@/components/timekeeping/SelfApprovalSettings';
import { ApiError } from '@/services/api';
import { selfApprovalApi, type SelfApprovalGrant } from '@/services/timekeeping-self-approval';
import { ownTimeLabel } from '@/pages/timekeeping-review/review-formatters';

vi.mock('@/services/timekeeping-self-approval', () => ({
  selfApprovalApi: { workspace: vi.fn(), grant: vi.fn(), revoke: vi.fn() },
}));

const api = vi.mocked(selfApprovalApi);
const grant = (over: Partial<SelfApprovalGrant> = {}): SelfApprovalGrant => ({
  id: '4', status: 'active', in_effect: true, user: { id: '9', name: 'Demo Owner', email: 'owner@example.test' },
  reason: 'Owner rarely clocks in', granted_by: 'Demo Admin', granted_at: '2026-12-22T10:00:00+10:00',
  revoked_by: null, revoked_at: null, revocation_reason: null, ...over,
});

beforeEach(() => {
  api.workspace.mockResolvedValue({ enabled: false, grants: [], candidates: [{ id: '9', name: 'Demo Owner', email: 'owner@example.test' }] });
});
afterEach(() => { cleanup(); vi.resetAllMocks(); });

describe('SelfApprovalSettings', () => {
  it('starts off and explains the trade-off', async () => {
    render(<SelfApprovalSettings />);
    expect(await screen.findByText(/Nobody can approve their own time here/)).toBeTruthy();
    expect(screen.getByText('Off')).toBeTruthy();
    expect(screen.getByText(/nobody else checks that person’s hours before payroll/)).toBeTruthy();
  });

  it('turns it on for one named approver with a reason', async () => {
    api.grant.mockResolvedValue({ grant: grant() });
    render(<SelfApprovalSettings />);
    fireEvent.click(await screen.findByRole('button', { name: 'Add approver' }));
    const dialog = await screen.findByRole('dialog', { name: 'Let an approver approve their own time' });
    const turnOn = within(dialog).getByRole('button', { name: 'Turn on' }) as HTMLButtonElement;
    expect(turnOn.disabled).toBe(true);
    fireEvent.change(within(dialog).getByLabelText('Approver'), { target: { value: '9' } });
    fireEvent.change(within(dialog).getByLabelText(/^Reason/), { target: { value: ' Owner rarely clocks in ' } });
    api.workspace.mockResolvedValue({ enabled: true, grants: [grant()], candidates: [] });
    fireEvent.click(turnOn);

    expect(await screen.findByText('Demo Owner can now approve their own time.')).toBeTruthy();
    expect(api.grant).toHaveBeenCalledWith({ user_id: '9', reason: 'Owner rarely clocks in' }, expect.any(Function));
    expect(await screen.findByText(/Turned on by Demo Admin on Dec 22, 2026 · Owner rarely clocks in/)).toBeTruthy();
    expect(screen.getByText('On for some approvers')).toBeTruthy();
  });

  it('turns it off with a reason and keeps the history', async () => {
    api.workspace.mockResolvedValue({ enabled: true, grants: [grant()], candidates: [] });
    api.revoke.mockResolvedValue({ grant: grant({ status: 'revoked' }) });
    render(<SelfApprovalSettings />);
    fireEvent.click(await screen.findByRole('button', { name: 'Turn off for Demo Owner' }));
    const dialog = await screen.findByRole('dialog', { name: 'Turn off for Demo Owner?' });
    fireEvent.change(within(dialog).getByLabelText(/^Reason/), { target: { value: 'Second approver hired' } });
    api.workspace.mockResolvedValue({
      enabled: false,
      grants: [grant({ status: 'revoked', revoked_by: 'Demo Admin', revoked_at: '2026-12-23T10:00:00+10:00', revocation_reason: 'Second approver hired' })],
      candidates: [],
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Turn off' }));

    expect(await screen.findByText('Demo Owner can no longer approve their own time.')).toBeTruthy();
    expect(api.revoke).toHaveBeenCalledWith('4', 'Second approver hired', expect.any(Function));
    expect(await screen.findByText('History (1)')).toBeTruthy();
  });

  it('hides itself from someone without Client management', async () => {
    api.workspace.mockRejectedValue(new ApiError('Only staff with Client management for this company can change this.', 403));
    const { container } = render(<SelfApprovalSettings />);
    await vi.waitFor(() => expect(container.textContent).toBe(''));
  });
});

describe('ownTimeLabel', () => {
  it('labels only a reviewer’s own decisions and corrections', () => {
    expect(ownTimeLabel({ metadata: { self_review: true }, review_status: 'approved' })).toBe('Approved own time');
    expect(ownTimeLabel({ metadata: { self_review: true }, review_status: 'needs_correction' })).toBe('Sent back own time');
    expect(ownTimeLabel({ metadata: { self_review: true } })).toBe('Fixed own time');
    expect(ownTimeLabel({ metadata: {}, review_status: 'approved' })).toBeNull();
  });
});

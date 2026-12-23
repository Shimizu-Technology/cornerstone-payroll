// @vitest-environment jsdom
// The year-end card for copies in the employee app: the W-2GU employee
// copies and, for a client whose 1099s Cornerstone files, the contractors'
// 1099-NEC Copy B. Fictional people only.
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeW2Copies } from './EmployeeW2Copies';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn(), patch: vi.fn() }));
vi.mock('@/services/api', () => ({ apiClient: mocks }));
vi.mock('@/components/employee-app/EmployeeAppTurnOnStep', () => ({ EmployeeAppTurnOnStep: () => null }));

const necCopy = {
  id: 31, employee_id: 9, employee_name: 'Casey Synthetic', tax_form: 'form_1099_nec', status: 'posted', revision: 1,
  posted_at: '2027-01-20T00:00:00Z', withdrawn_at: null, withdrawn_by: null, withdrawal_note: null,
  inputs_changed_since_posting: true, paper_follow_up: null,
  notice: { status: 'sent', skip_reason: null, delivery_status: 'delivered' },
};

describe('EmployeeW2Copies', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.get.mockResolvedValue({ can_post: true, tax_form: 'form_1099_nec', w2_delivery: null, blocker: null, blocker_message: null, documents: [necCopy] });
    mocks.post.mockResolvedValue({ queued: true });
  });
  afterEach(cleanup);

  it('lists and posts contractors\' 1099-NEC copies, without the paper W-2 delivery choice', async () => {
    render(<EmployeeW2Copies form="form_1099_nec" companyId={7} companyName="Example Studio" year={2026} canWrite checklistLoading={false} />);
    expect(await screen.findByText('Casey Synthetic')).toBeTruthy();
    expect(screen.getByText('Contractor app 1099-NEC copies')).toBeTruthy();
    expect(screen.getByText('1099 figures changed since posting.')).toBeTruthy();
    expect(screen.queryByLabelText('Paper W-2 delivery')).toBeNull();
    expect(mocks.get).toHaveBeenCalledWith('/admin/employee_tax_forms', { year: 2026, form: 'form_1099_nec' }, expect.objectContaining({ companyId: 7 }));

    await userEvent.click(screen.getByRole('button', { name: 'Post 2026 copies' }));
    expect(mocks.post).toHaveBeenCalledWith('/admin/employee_tax_forms/post_copies', { year: 2026, form: 'form_1099_nec' }, { companyId: 7 });
  });

  it('keeps the W-2 card as it was by default', async () => {
    mocks.get.mockResolvedValue({ can_post: false, w2_delivery: 'mailed', blocker: 'not_final', blocker_message: 'Mark them ready first.', documents: [] });
    render(<EmployeeW2Copies companyId={7} companyName="Example Studio" year={2026} canWrite checklistLoading={false} />);
    expect(await screen.findByLabelText('Paper W-2 delivery')).toBeTruthy();
    expect(screen.getByText('Employee app W-2 copies')).toBeTruthy();
    expect(mocks.get).toHaveBeenCalledWith('/admin/employee_tax_forms', { year: 2026 }, expect.objectContaining({ companyId: 7 }));
  });

  it('stays hidden when asked to while no copy has posted, and shows copies posted earlier', async () => {
    mocks.get.mockResolvedValue({ can_post: false, blocker: 'not_filed', blocker_message: 'Not filed.', w2_delivery: null, documents: [] });
    render(<EmployeeW2Copies form="form_1099_nec" hideWhenEmpty companyId={7} companyName="Example Studio" year={2026} canWrite checklistLoading={false} />);
    await waitFor(() => expect(mocks.get).toHaveBeenCalled());
    expect(screen.queryByText('Contractor app 1099-NEC copies')).toBeNull();
    cleanup();

    mocks.get.mockResolvedValue({ can_post: false, blocker: 'not_filed', blocker_message: 'Not filed.', w2_delivery: null, documents: [necCopy] });
    render(<EmployeeW2Copies form="form_1099_nec" hideWhenEmpty companyId={7} companyName="Example Studio" year={2026} canWrite checklistLoading={false} />);
    expect(await screen.findByText('Casey Synthetic')).toBeTruthy();
    expect(screen.getByText('Contractor app 1099-NEC copies')).toBeTruthy();
  });

  it('keeps the hidden card\'s load error and Refresh list when the list fails, and hides it once it loads empty', async () => {
    mocks.get.mockRejectedValueOnce(new Error('Network down'));
    render(<EmployeeW2Copies form="form_1099_nec" hideWhenEmpty companyId={7} companyName="Example Studio" year={2026} canWrite checklistLoading={false} />);
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', 'Could not load the latest 1099-NEC copies. Refresh the list to try again.');
    expect(screen.getByText('Contractor app 1099-NEC copies')).toBeTruthy();

    mocks.get.mockResolvedValueOnce({ can_post: false, blocker: 'not_filed', blocker_message: 'Not filed.', w2_delivery: null, documents: [] });
    await userEvent.click(screen.getByRole('button', { name: 'Refresh list' }));
    await waitFor(() => expect(screen.queryByText('Contractor app 1099-NEC copies')).toBeNull());
    expect(mocks.get).toHaveBeenCalledTimes(2);
  });
});

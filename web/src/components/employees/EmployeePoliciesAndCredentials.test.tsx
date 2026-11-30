// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api from '@/services/api';
import { EmployeeCredentialsCard } from './EmployeeCredentialsCard';
import { EmployeePoliciesCard } from './EmployeePoliciesCard';

vi.mock('@/services/api', async importOriginal => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn() },
}));

describe('EmployeePoliciesCard & EmployeeCredentialsCard', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(cleanup);

  it('renders nothing when hr.policies is off (204/undefined)', async () => {
    vi.mocked(api.get).mockResolvedValue(undefined);
    const { container } = render(<EmployeePoliciesCard companyId={4} employeeId={9} audience="client" />);
    await waitFor(() => expect(api.get).toHaveBeenCalled());
    expect(container.innerHTML).toBe('');
  });

  it('records a paper policy acknowledgment for a client-owned policy and keeps Cornerstone-owned policy status-only', async () => {
    const payload = {
      turned_off_at: null,
      active: true,
      guam_today: '2026-11-30',
      policies: [
        {
          id: 1,
          title: 'Employee Handbook',
          owner_party: 'client',
          status: 'active',
          status_only: false,
          writable: true,
          latest_version: {
            id: 11, version_number: 1, version_label: 'v1', effective_on: '2026-11-01',
            summary: 'Workplace standards', master_copy_location: 'Manager binder',
            published_at: '2026-11-01T00:00:00Z', requires_reacknowledgment: true,
          },
          current_acknowledgment: null,
          acknowledgments: [],
        },
        {
          id: 2,
          title: 'Cornerstone Payroll Policy',
          owner_party: 'cornerstone',
          status: 'active',
          status_only: true,
          writable: false,
          latest_version: {
            id: 22, version_number: 1, version_label: 'v1', effective_on: '2026-11-01',
            summary: 'Internal policy', master_copy_location: 'Cornerstone cabinet',
            published_at: '2026-11-01T00:00:00Z', requires_reacknowledgment: true,
          },
          current_acknowledgment: {
            id: 30, company_policy_version_id: 22, version_label: 'v1', method: 'paper_recorded',
            acknowledged_on: '2026-11-05',
          },
          acknowledgments: [],
        },
      ],
    };
    vi.mocked(api.get).mockResolvedValue(payload);
    vi.mocked(api.post).mockResolvedValue({
      id: 31, company_policy_version_id: 11, version_label: 'v1', method: 'paper_recorded',
      acknowledged_on: '2026-11-30', paper_location: 'Front desk binder',
    });

    const onChanged = vi.fn();
    const user = userEvent.setup();
    render(<EmployeePoliciesCard companyId={4} employeeId={9} audience="client" onChanged={onChanged} />);

    expect(await screen.findByText('Employee Handbook')).toBeTruthy();
    expect(screen.getByText('Cornerstone Payroll Policy')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Cornerstone Payroll Policy/ })).toBeNull();

    await user.click(screen.getByRole('button', { name: 'Record paper sign-off for Employee Handbook' }));
    const form = within(screen.getByRole('form', { name: 'Paper sign-off for Employee Handbook' }));
    await user.type(form.getByLabelText('Where the signed paper is kept'), 'Front desk binder');
    await user.click(form.getByRole('button', { name: 'Save paper acknowledgment' }));

    await waitFor(() => {
      expect(api.post).toHaveBeenCalledWith(
        '/client/employees/9/policy_acknowledgments',
        {
          company_policy_version_id: 11,
          acknowledged_on: '2026-11-30',
          paper_location: 'Front desk binder',
          note: undefined,
        },
        { companyId: 4 },
      );
      expect(onChanged).toHaveBeenCalled();
    });
  });

  it('renews a credential while preserving replaces_credential_id and offers no file upload input', async () => {
    const payload = {
      turned_off_at: null,
      active: true,
      guam_today: '2026-11-30',
      credential_types: [
        { id: 5, name: 'DPHSS Health Certificate', category: 'health_certificate', owner_party: 'client', reminder_days: [30, 7, 0], renewal_note: null, writable: true },
      ],
      linkable_documents: [
        { id: 99, title: 'Scanned Health Cert', file_name: 'cert.pdf', category: 'misc', scan_status: 'clean' },
      ],
      credentials: [
        {
          id: 41, company_credential_type_id: 5, credential_type_name: 'DPHSS Health Certificate',
          category: 'health_certificate', owner_party: 'client', renewal_note: null,
          issued_on: '2025-12-10', expires_on: '2026-12-10', days_until_expiry: 10,
          state: 'active', derived_status: 'expiring_soon', identifier_last4: '4821',
          verified_at: null, verified_by_name: null, recorded_by_name: 'Example Manager',
          replaces_credential_id: null, replaced_by_credential_id: null,
          status_only: false, writable: true, can_waive: false, paper_location: 'Kitchen binder',
        },
      ],
    };
    vi.mocked(api.get).mockResolvedValue(payload);
    vi.mocked(api.post).mockResolvedValue({ ...payload.credentials[0], id: 42, replaces_credential_id: 41 });

    const onChanged = vi.fn();
    const user = userEvent.setup();
    render(<EmployeeCredentialsCard companyId={4} employeeId={9} audience="client" onChanged={onChanged} />);

    expect(await screen.findByText('DPHSS Health Certificate')).toBeTruthy();
    expect(screen.getByText('Expiring soon')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Renew DPHSS Health Certificate' }));
    const formElement = screen.getByRole('form', { name: 'Renew DPHSS Health Certificate' });
    const form = within(formElement);
    // Confirm there is NO file upload input in the renewal form.
    expect(formElement.querySelector('input[type="file"]')).toBeNull();
    await user.type(form.getByLabelText('Printed expiration date (optional)'), '2027-11-30');
    await user.selectOptions(form.getByLabelText(/Link existing document/), '99');
    await user.click(form.getByRole('button', { name: 'Save renewal' }));

    await waitFor(() => {
      expect(api.post).toHaveBeenCalledWith(
        '/client/employees/9/credentials',
        expect.objectContaining({
          company_credential_type_id: 5,
          issued_on: '2026-11-30',
          expires_on: '2027-11-30',
          client_document_id: 99,
          replaces_credential_id: 41,
        }),
        { companyId: 4 },
      );
      expect(onChanged).toHaveBeenCalled();
    });
  });
});

// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { W4ExemptRenewalsPage } from './W4ExemptRenewalsPage';
import { ApiError } from '@/services/api';
import { w4ExemptRenewalsApi } from '@/services/w4-paper-entry';

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 1, company_id: 7, role: 'manager' } }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 7,
    activeCompany: { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true },
  }),
}));

vi.mock('@/services/w4-paper-entry', () => ({
  w4ExemptRenewalsApi: {
    list: vi.fn(),
  },
}));

describe('W4ExemptRenewalsPage', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });
  afterEach(cleanup);

  it('renders expiring exempt elections with edition deadlines and status filtering', async () => {
    vi.mocked(w4ExemptRenewalsApi.list).mockResolvedValue({
      data: {
        as_of: '2027-01-15',
        tax_year: null,
        company: { id: 7, name: 'Harbor Synthetic Co' },
        editions: [
          {
            year: 2026,
            exempt_renewal_deadline: '2027-02-16',
            lapse_effective_on: '2027-02-17',
          },
        ],
        counts: { total: 2, overdue: 0, renewal_required: 1, lapsed: 1, renewed: 0 },
        employees: [
          {
            employee_id: 10,
            employee_name: 'Taylor Synthetic',
            employee_status: 'active',
            department_name: 'Operations',
            exempt_election_id: 101,
            exempt_tax_year: 2026,
            w4_form_version: 2026,
            effective_on: '2026-01-15',
            w4_signed_on: '2026-01-10',
            received_on: '2026-01-12',
            w4_source_reference: 'Client office: HR binder 1',
            renewal_due_on: '2027-02-16',
            lapse_effective_on: '2027-02-17',
            days_until_deadline: 32,
            renewal_status: 'renewal_required',
            replacement_election_id: null,
            replacement_effective_on: null,
            upcoming_replacement_effective_on: null,
          },
          {
            employee_id: 11,
            employee_name: 'Morgan Synthetic',
            employee_status: 'active',
            department_name: 'Kitchen',
            exempt_election_id: 102,
            exempt_tax_year: 2026,
            w4_form_version: 2026,
            effective_on: '2026-01-15',
            w4_signed_on: '2026-01-10',
            received_on: '2026-01-12',
            w4_source_reference: 'Cornerstone file: Folder 2',
            renewal_due_on: '2027-02-16',
            lapse_effective_on: '2027-02-17',
            days_until_deadline: 32,
            renewal_status: 'lapsed',
            replacement_election_id: null,
            replacement_effective_on: null,
            upcoming_replacement_effective_on: null,
          },
        ],
      },
    });

    const user = userEvent.setup();
    render(
      <MemoryRouter>
        <W4ExemptRenewalsPage />
      </MemoryRouter>,
    );

    await waitFor(() => {
      expect(screen.getAllByText('Taylor Synthetic').length).toBeGreaterThan(0);
      expect(screen.getAllByText('Morgan Synthetic').length).toBeGreaterThan(0);
    });

    expect(screen.getByText(/renewal due Feb 16, 2027/i)).toBeTruthy();

    await user.selectOptions(screen.getByLabelText(/Filter by status/i), 'renewal_required');
    expect(screen.getAllByText('Taylor Synthetic').length).toBeGreaterThan(0);
    expect(screen.queryByText('Morgan Synthetic')).toBeNull();
  });

  it('shows a switched-off message when hr.w4_digital is off', async () => {
    vi.mocked(w4ExemptRenewalsApi.list).mockRejectedValue(
      new ApiError('Digital W-4 is not enabled for this company', 404, undefined, { code: 'module_switched_off' }),
    );

    render(
      <MemoryRouter>
        <W4ExemptRenewalsPage />
      </MemoryRouter>,
    );

    await waitFor(() => {
      expect(screen.getByText(/Digital W-4 is turned off for this client/i)).toBeTruthy();
    });
  });
});

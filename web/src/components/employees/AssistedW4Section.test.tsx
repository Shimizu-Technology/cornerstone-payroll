// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { AssistedW4Section } from './AssistedW4Section';
import {
  assistedW4Navigation,
  clearPendingLaunchGrant,
  takePendingLaunchGrant,
  w4AssistedApi,
} from '@/services/w4-assisted';

const mockSignOut = vi.fn();

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ signOut: mockSignOut }),
}));

vi.mock('@/lib/useOptionalStepUpRequest', () => ({
  useOptionalStepUpRequest: <TArgs extends unknown[]>(
    fn: (token: string, ...args: TArgs) => Promise<Response>,
  ) => (...args: TArgs) => fn('tok_step_up', ...args),
}));

vi.mock('@/lib/save-blob', () => ({
  saveBlob: vi.fn(),
}));

const sampleEligibility = {
  eligible: true,
  reasons: [],
  ssn_on_file: true,
  second_reviewer_available: true,
  ceremony_available: true,
  has_open_session: false,
  offered_years: [2026],
  id_types: [
    { value: 'guam_driver_license', label: "Guam Driver's License" },
    { value: 'us_passport', label: 'U.S. Passport' },
  ],
  client_w4_pdf_access_enabled: false,
};

describe('AssistedW4Section', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    clearPendingLaunchGrant();
  });

  afterEach(() => {
    cleanup();
    clearPendingLaunchGrant();
  });

  it('launches assisted signing, signs manager out, hands off grant, and performs a full-document transition to /assisted-w4', async () => {
    const replaceSpy = vi.spyOn(assistedW4Navigation, 'replace').mockImplementation(() => {});
    vi.spyOn(w4AssistedApi, 'eligibility').mockResolvedValue({ data: sampleEligibility });
    vi.spyOn(w4AssistedApi, 'copies').mockResolvedValue({ data: { copies: [], id_types: sampleEligibility.id_types } });
    vi.spyOn(w4AssistedApi, 'launchWithToken').mockResolvedValue(
      new Response(JSON.stringify({
        data: {
          launch_grant: 'grant_token_abc123',
          launch_grant_expires_at: '2026-12-03T00:05:00Z',
          form_year: 2026,
          employee_name: 'Ana Sample',
          company_name: 'Demo Co',
          facilitator_name: 'Facilitator Admin',
          assisted_id_type: 'guam_driver_license',
          assisted_id_type_label: "Guam Driver's License",
        },
      }), { status: 201, headers: { 'Content-Type': 'application/json' } }),
    );
    mockSignOut.mockImplementation(async (options?: { onSignedOut?: () => void }) => {
      options?.onSignedOut?.();
    });

    render(
      <MemoryRouter>
        <AssistedW4Section
          companyId={10}
          employeeId={20}
          employeeName="Ana Sample"
          employeeActive
          audience="admin"
          w4AssistedSigningEnabled
          w4DigitalEnabled
        />
      </MemoryRouter>,
    );

    await screen.findByLabelText(/Government photo ID checked/i);
    fireEvent.change(screen.getByLabelText(/Government photo ID checked/i), { target: { value: 'guam_driver_license' } });
    fireEvent.click(screen.getByRole('checkbox', { name: /verified this person in front of me/i }));
    fireEvent.click(screen.getByRole('button', { name: /Lock device and hand to employee/i }));

    await waitFor(() => expect(replaceSpy).toHaveBeenCalledWith('/assisted-w4'));
    expect(takePendingLaunchGrant()).toBe('grant_token_abc123');
    expect(window.name).toBe('');
    expect(localStorage.length).toBe(0);
    expect(sessionStorage.length).toBe(0);
  });

  it('aborts and revokes the grant when manager sign-out fails, without navigating', async () => {
    const replaceSpy = vi.spyOn(assistedW4Navigation, 'replace').mockImplementation(() => {});
    vi.spyOn(w4AssistedApi, 'eligibility').mockResolvedValue({ data: sampleEligibility });
    vi.spyOn(w4AssistedApi, 'copies').mockResolvedValue({ data: { copies: [], id_types: sampleEligibility.id_types } });
    vi.spyOn(w4AssistedApi, 'launchWithToken').mockResolvedValue(
      new Response(JSON.stringify({ data: { launch_grant: 'grant_fail_signout' } }), {
        status: 201,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    const abortSpy = vi.spyOn(w4AssistedApi, 'abortGrant').mockResolvedValue(undefined);
    mockSignOut.mockRejectedValue(new Error('Clerk signOut failed'));

    render(
      <MemoryRouter>
        <AssistedW4Section
          companyId={10}
          employeeId={20}
          employeeName="Ana Sample"
          employeeActive
          audience="admin"
          w4AssistedSigningEnabled
          w4DigitalEnabled
        />
      </MemoryRouter>,
    );

    await screen.findByLabelText(/Government photo ID checked/i);
    fireEvent.change(screen.getByLabelText(/Government photo ID checked/i), { target: { value: 'us_passport' } });
    fireEvent.click(screen.getByRole('checkbox', { name: /verified this person in front of me/i }));
    fireEvent.click(screen.getByRole('button', { name: /Lock device and hand to employee/i }));

    await screen.findByRole('alert');
    expect(abortSpy).toHaveBeenCalledWith('grant_fail_signout', 'signout_failed');
    expect(replaceSpy).not.toHaveBeenCalled();
    expect(takePendingLaunchGrant()).toBeNull();
    expect(window.name).toBe('');
  });

  it('hides launch and copy cards and makes no API calls when hr.w4_assisted_signing is off even if hr.w4_digital is on', () => {
    const eligibilitySpy = vi.spyOn(w4AssistedApi, 'eligibility');
    const copiesSpy = vi.spyOn(w4AssistedApi, 'copies');

    const { container } = render(
      <MemoryRouter>
        <AssistedW4Section
          companyId={10}
          employeeId={20}
          employeeName="Ana Sample"
          employeeActive
          audience="client"
          w4AssistedSigningEnabled={false}
          w4DigitalEnabled
        />
      </MemoryRouter>,
    );

    expect(container.firstChild).toBeNull();
    expect(eligibilitySpy).not.toHaveBeenCalled();
    expect(copiesSpy).not.toHaveBeenCalled();
  });

  it('shows staff-fulfillment notice when client W-4 PDF access is off and assisted signing is enabled', async () => {
    vi.spyOn(w4AssistedApi, 'copies').mockRejectedValue(
      new ApiError('Client manager W-4 PDF access is disabled.', 403, undefined, { code: 'client_w4_pdf_access_disabled' }),
    );

    render(
      <MemoryRouter>
        <AssistedW4Section
          companyId={10}
          employeeId={20}
          employeeName="Former Worker"
          employeeActive={false}
          audience="client"
          w4AssistedSigningEnabled
          w4DigitalEnabled
        />
      </MemoryRouter>,
    );

    expect(await screen.findByText(/Ask Cornerstone staff to fulfill this worker/i)).toBeTruthy();
  });

  it('ignores malformed non-object copies responses without crashing the employee workspace', async () => {
    vi.spyOn(w4AssistedApi, 'eligibility').mockResolvedValue({ data: sampleEligibility });
    vi.spyOn(w4AssistedApi, 'copies').mockResolvedValue({ data: [] as unknown as { copies: []; id_types: [] } });

    render(
      <MemoryRouter>
        <AssistedW4Section
          companyId={10}
          employeeId={20}
          employeeName="Ana Sample"
          employeeActive={false}
          audience="admin"
          w4AssistedSigningEnabled
          w4DigitalEnabled
        />
      </MemoryRouter>,
    );

    await waitFor(() => {
      expect(screen.queryByText(/Loading signed W-4 copies/i)).toBeNull();
    });
    expect(screen.queryByRole('alert')).toBeNull();
  });
});

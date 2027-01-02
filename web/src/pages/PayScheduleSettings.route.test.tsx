// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CapabilityRoute } from '@/components/routing/CapabilityRoute';
import type { CompanyListItem, PayScheduleSettingsResponse } from '@/services/api';
import { PayScheduleSettings } from './PayScheduleSettings';

const mocks = vi.hoisted(() => ({
  authLoading: false,
  companyLoading: false,
  hasCompany: true,
  role: 'accountant' as 'accountant' | 'admin' | 'super_admin',
  capabilities: ['payroll_operations'] as string[],
  clientCapabilities: [] as string[],
  get: vi.fn<(params?: { effective_on?: string }) => Promise<PayScheduleSettingsResponse>>(),
  paydayCalendar: vi.fn((): Promise<unknown> => Promise.resolve({ payday_calendar: null, reason: 'No automatic pay schedule is set up.' })),
}));

const activeCompany: CompanyListItem = {
  id: 7,
  organization_id: 1,
  name: 'Pacific Dental Clinic',
  active: true,
  active_employees: 14,
  total_employees: 14,
  pay_frequency: 'semimonthly',
  historical_payroll_enabled: false,
  payroll_environment: 'live',
  test_workspace: false,
};

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    isLoading: mocks.authLoading,
    isSuperAdmin: mocks.role === 'super_admin',
    user: { id: 4, role: mocks.role, company_capabilities: { '7': mocks.clientCapabilities } },
    hasCapability: (capability: string) => mocks.capabilities.includes(capability),
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompany: mocks.hasCompany ? { ...activeCompany, client_capabilities: mocks.clientCapabilities } : null,
    activeCompanyId: mocks.hasCompany ? 7 : null,
    loading: mocks.companyLoading,
  }),
}));

vi.mock('@/lib/useStepUpPost', () => ({ useStepUpPut: () => vi.fn() }));
vi.mock('@/services/api', () => ({
  payScheduleSettingsApi: {
    get: mocks.get,
    update: vi.fn(),
    paydayCalendar: mocks.paydayCalendar,
    paydayPreview: vi.fn(() => Promise.resolve({ current_paydays: [], proposed_paydays: [], reason: null })),
    upcomingPaydays: vi.fn(() => Promise.resolve({ upcoming_paydays: [], firm_ops_enabled: false, reason: 'No automatic pay schedule is set up.' })),
  },
}));

const nthWeekdayResponse: PayScheduleSettingsResponse = {
  pay_schedule_settings: {
    pay_schedule: {
      id: 21,
      effective_on: '2026-12-10',
      frequency: 'semimonthly',
      period_rule: 'semimonthly_nth_weekdays',
      period_start_weekday: null,
      period_anchor_date: null,
      semimonthly_weekday: 3,
      semimonthly_first_ordinal: 2,
      semimonthly_second_ordinal: 4,
      pay_date_rule: 'days_after_period_end',
      pay_date_offset_days: 0,
      payroll_cutoff_days_before: 7,
      time_tracking_cutoff_rule: 'before_pay_date',
      time_tracking_cutoff_days: 0,
      payroll_cutoff_at_minutes: 1020,
      timezone: 'Pacific/Guam',
      source: 'operator_confirmed',
      confirmation_status: 'confirmed',
      notes: 'Confirmed by client office manager',
    },
    workweek: {
      id: 22,
      effective_on: '2026-12-10',
      starts_on_weekday: 4,
      starts_at_minutes: 0,
      timezone: 'Pacific/Guam',
      source: 'operator_confirmed',
      confirmation_status: 'confirmed',
      notes: 'Confirmed by client office manager',
    },
    payday_rule: {
      rule: 'next_business_day',
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam',
    },
    operating_profile_lock_version: 3,
    open_calculated_history_runs: [],
  },
};

function renderPayScheduleRoute() {
  return render(
    <MemoryRouter initialEntries={['/pay-schedule-settings']}>
      <Routes>
        <Route path="/app" element={<p>Redirected to dashboard</p>} />
        <Route
          path="/pay-schedule-settings"
          element={<CapabilityRoute capability="payroll_operations" requireCompany><PayScheduleSettings /></CapabilityRoute>}
        />
      </Routes>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.clearAllMocks();
  mocks.authLoading = false;
  mocks.companyLoading = false;
  mocks.hasCompany = true;
  mocks.role = 'accountant';
  mocks.capabilities = ['payroll_operations'];
  mocks.clientCapabilities = [];
  mocks.get.mockResolvedValue(nthWeekdayResponse);
});

afterEach(cleanup);

describe('/pay-schedule-settings route access for accountants', () => {
  it('gates /pay-schedule-settings on payroll_operations with requireCompany in App.tsx so accountants are not redirected', () => {
    const appPath = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'App.tsx');
    const appSource = readFileSync(appPath, 'utf8');
    const routeLine = appSource.split('\n').find((line) => line.includes('<Route path="pay-schedule-settings"') && line.includes('CapabilityRoute'));
    expect(routeLine).toBeTruthy();
    expect(routeLine).toContain('<CapabilityRoute capability="payroll_operations" requireCompany><PayScheduleSettings /></CapabilityRoute>');
    expect(routeLine).not.toContain('manage_client_configuration');
  });

  it('lets an accountant open /pay-schedule-settings and renders only the read-only summary view', async () => {
    renderPayScheduleRoute();

    expect(await screen.findByText('Twice a month: scheduled paydays on the 2nd and 4th Wednesday, on the last day of the period (24 paydays/year, before weekend or holiday moves).')).toBeTruthy();
    expect(screen.getByText('Pay schedule effective Dec 10, 2026.')).toBeTruthy();
    expect(screen.getByText('Overtime workweek starts on Thursday. Workweek effective Dec 10, 2026.')).toBeTruthy();
    expect(screen.getByText('Read-only schedule.')).toBeTruthy();
    expect(screen.getByText('Paydays on weekends and bank holidays')).toBeTruthy();
    expect(screen.queryByText('Redirected to dashboard')).toBeNull();
    expect(screen.queryByRole('group', { name: 'Pay schedule and legal workweek configuration' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm & save schedule' })).toBeNull();
    expect(screen.queryByLabelText('Effective date')).toBeNull();
    expect(mocks.get).toHaveBeenCalledTimes(1);
    expect(mocks.get).toHaveBeenCalledWith();
  });

  it('redirects users without payroll_operations away from /pay-schedule-settings', () => {
    mocks.capabilities = [];
    renderPayScheduleRoute();

    expect(screen.getByText('Redirected to dashboard')).toBeTruthy();
    expect(mocks.get).not.toHaveBeenCalled();
  });

  it('redirects away from /pay-schedule-settings without firing a GET when no company is selected', () => {
    mocks.hasCompany = false;
    renderPayScheduleRoute();

    expect(screen.getByText('Redirected to dashboard')).toBeTruthy();
    expect(mocks.get).not.toHaveBeenCalled();
  });

  it('renders App PageLoader ("Loading workspace") while auth or company context is loading', () => {
    mocks.companyLoading = true;
    renderPayScheduleRoute();

    expect(screen.getByText('Loading workspace')).toBeTruthy();
    expect(mocks.get).not.toHaveBeenCalled();
  });

  it.each(['super_admin', 'admin'] as const)(
    'lets a %s with payroll_operations and manage_client_configuration edit /pay-schedule-settings',
    async (role) => {
      mocks.role = role;
      mocks.capabilities = ['payroll_operations'];
      mocks.clientCapabilities = ['manage_client_configuration'];
      renderPayScheduleRoute();

      fireEvent.click(await screen.findByRole('button', { name: 'Change schedule or workweek' }));
      expect(screen.getByRole('button', { name: 'Confirm & save schedule' })).toBeTruthy();
      expect(screen.queryByText('Redirected to dashboard')).toBeNull();
      expect(screen.queryByText('Read-only schedule.')).toBeNull();
    },
  );
});

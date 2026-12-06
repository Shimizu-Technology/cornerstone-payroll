// @vitest-environment jsdom
import { afterEach, describe, it, expect, vi, beforeEach } from 'vitest';
import { cleanup, render, screen, fireEvent, waitFor } from '@testing-library/react';
import { NativeHoursWorksheetPreview } from './NativeHoursWorksheetPreview';
import { nativeHoursPreviewApi, type NativeHoursWorksheetPreviewResponse } from '@/services/native-hours-preview';
import { PayRunHoursWorksheet } from '@/pages/pay-periods/pay-run/PayRunHoursWorksheet';

vi.mock('@/services/native-hours-preview', () => ({
  nativeHoursPreviewApi: {
    getPreview: vi.fn(),
    generatePreview: vi.fn(),
  },
}));

const samplePreviewResponse: NativeHoursWorksheetPreviewResponse = {
  adapter_key: 'native_clock_preview',
  preview_only: true,
  payable: false,
  authority_level: 'preview_only',
  demo_only: true,
  persisted: false,
  company_id: 1,
  pay_period_id: 42,
  pay_period_start_date: '2026-12-06',
  pay_period_end_date: '2026-12-19',
  timezone: 'Pacific/Guam',
  manifest: {
    manifest_version: 3,
    manifest_digest: 'abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890',
    projected_day_count: 2,
    pending_projection_day_count: 0,
    held_day_count: 1,
    daily_time_record_revisions: [
      {
        employee_id: 10,
        work_date: '2026-12-12',
        daily_time_record_id: 501,
        revision: 2,
        supersedes_id: 500,
        projection_fingerprint: '1111111111111111111111111111111111111111111111111111111111111111',
      },
      {
        employee_id: 11,
        work_date: '2026-12-12',
        daily_time_record_id: 502,
        revision: 1,
        supersedes_id: null,
        projection_fingerprint: '2222222222222222222222222222222222222222222222222222222222222222',
      },
    ],
    boundary_workweek_revisions: [],
    pending_projection_days: [],
    held_days: [
      {
        employee_id: 10,
        work_date: '2026-12-13',
        status: 'held_stale_review',
        hold_reasons: ['stale_review_evidence'],
      },
    ],
    generated_at: '2026-12-19T00:00:00.000000Z',
  },
  employees: [
    {
      employee_id: 10,
      employee_name: 'Ana Cruz',
      employment_type: 'hourly',
      compensable_hours: {
        allocation_complete: true,
        regular_seconds: 144000,
        overtime_seconds: 10800,
        total_seconds: 154800,
        regular_hours: 40.0,
        overtime_hours: 3.0,
        total_hours: 43.0,
      },
      pay_preview: {
        supported: true,
        rate_profile_status: 'verified_single_rate',
        suppression_reason: null,
        pay_rate: 20.0,
        estimated_regular_pay: 800.0,
        estimated_overtime_pay: 90.0,
        estimated_gross_pay: 890.0,
      },
      review_disposition: {
        all_days_approved: false,
        workweek_allocation_complete: true,
        approved_day_count: 1,
        held_day_count: 1,
        overtime_authorization_statuses: ['pending'],
        has_pending_overtime_authorization: true,
        has_denied_overtime_authorization: false,
      },
      workweeks: [
        {
          workweek_started_on: '2026-12-06',
          workweek_ended_on: '2026-12-12',
          starts_on_weekday: 0,
          allocation_complete: true,
          incomplete_reason: null,
          worked_seconds: 154800,
          regular_seconds: 144000,
          overtime_seconds: 10800,
          worked_hours: 43.0,
          regular_hours: 40.0,
          overtime_hours: 3.0,
          crosses_period_boundary: false,
        },
      ],
      days: [
        {
          work_date: '2026-12-12',
          workweek_started_on: '2026-12-06',
          status: 'approved_projected',
          daily_time_record_id: 501,
          revision: 2,
          supersedes_id: 500,
          ledger_key: 'native_clock',
          source: 'native_clock',
          projection_fingerprint: '1111111111111111111111111111111111111111111111111111111111111111',
          replayed: false,
          worked_seconds: 28800,
          regular_seconds: 18000,
          overtime_seconds: 10800,
          worked_hours: 8.0,
          regular_hours: 5.0,
          overtime_hours: 3.0,
          break_summary: {
            paid_rest_seconds: 600,
            paid_meal_seconds: 1200,
            on_duty_meal_seconds: 1800,
            unpaid_meal_seconds: 0,
            qualifying_unpaid_meal_seconds: 0,
            qualifying_unpaid_meal_count: 0,
            paid_break_seconds: 3600,
            unpaid_break_seconds: 0,
          },
          meal_waiver: {
            status: 'ineligible_over_6h',
            meal_required: true,
            meal_waiver_eligible: false,
            worker_reported: true,
            employer_attested: true,
            pending_employer_attestation: false,
            effective: false,
          },
          split_shift: {
            detected: true,
            overnight: true,
            span_seconds: 54000,
            exceeds_14_hours: true,
            emergency_recorded: true,
            emergency_approved: true,
            emergency_pending_approval: false,
            related_shift_ids: [702],
          },
          overtime_disposition: {
            statuses: ['pending'],
            any_pending: true,
            any_denied_unauthorized: false,
            all_approved_or_not_applicable: false,
          },
          contributing_shifts: [
            {
              shift_id: 701,
              correction_id: 901,
              correction_revision: 1,
              decision_id: 801,
              decision_number: 2,
              review_status: 'approved',
              overtime_authorization_status: 'pending',
              decision_current: true,
              reviewer_user_id: 5,
              reviewer_name: 'Marco North',
              decided_at: '2026-12-13T01:00:00.000000Z',
              material_evidence_fingerprint: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              revision_token: 's701:c1:d2:eaaaa',
              day_worked_seconds: 28800,
              effective_clocked_in_at: '2026-12-11T22:00:00.000000Z',
              effective_clocked_out_at: '2026-12-12T06:00:00.000000Z',
              crosses_midnight: true,
              breaks: [],
            },
          ],
        },
        {
          work_date: '2026-12-13',
          workweek_started_on: '2026-12-13',
          status: 'held_stale_review',
          hold_reasons: ['stale_review_evidence'],
          daily_time_record_id: null,
          revision: null,
          supersedes_id: null,
          ledger_key: 'native_clock',
          source: 'native_clock',
          projection_fingerprint: null,
          replayed: false,
          worked_seconds: 0,
          regular_seconds: 0,
          overtime_seconds: 0,
          worked_hours: 0,
          regular_hours: 0,
          overtime_hours: 0,
          break_summary: null,
          meal_waiver: null,
          split_shift: null,
          overtime_disposition: null,
          contributing_shifts: [],
        },
      ],
    },
    {
      employee_id: 11,
      employee_name: 'Ben Santos',
      employment_type: 'hourly',
      compensable_hours: {
        allocation_complete: true,
        regular_seconds: 21600,
        overtime_seconds: 0,
        total_seconds: 21600,
        regular_hours: 6.0,
        overtime_hours: 0.0,
        total_hours: 6.0,
      },
      pay_preview: {
        supported: false,
        rate_profile_status: 'unsupported_mixed_rate',
        suppression_reason: 'Unverified mixed-rate profile is not supported in Phase 1 native hours preview.',
        pay_rate: null,
        estimated_regular_pay: null,
        estimated_overtime_pay: null,
        estimated_gross_pay: null,
      },
      review_disposition: {
        all_days_approved: true,
        workweek_allocation_complete: true,
        approved_day_count: 1,
        held_day_count: 0,
        overtime_authorization_statuses: ['not_applicable'],
        has_pending_overtime_authorization: false,
        has_denied_overtime_authorization: false,
      },
      workweeks: [],
      days: [
        {
          work_date: '2026-12-12',
          workweek_started_on: '2026-12-06',
          status: 'approved_projected',
          daily_time_record_id: 502,
          revision: 1,
          supersedes_id: null,
          ledger_key: 'native_clock',
          source: 'native_clock',
          projection_fingerprint: '2222222222222222222222222222222222222222222222222222222222222222',
          replayed: true,
          worked_seconds: 21600,
          regular_seconds: 21600,
          overtime_seconds: 0,
          worked_hours: 6.0,
          regular_hours: 6.0,
          overtime_hours: 0.0,
          break_summary: {
            paid_rest_seconds: 0,
            paid_meal_seconds: 0,
            on_duty_meal_seconds: 0,
            unpaid_meal_seconds: 0,
            qualifying_unpaid_meal_seconds: 0,
            qualifying_unpaid_meal_count: 0,
            paid_break_seconds: 0,
            unpaid_break_seconds: 0,
          },
          meal_waiver: {
            status: 'qualifying_effective',
            meal_required: true,
            meal_waiver_eligible: true,
            worker_reported: true,
            employer_attested: true,
            pending_employer_attestation: false,
            effective: true,
          },
          split_shift: {
            detected: false,
            overnight: false,
            span_seconds: null,
            exceeds_14_hours: false,
            emergency_recorded: false,
            emergency_approved: false,
            emergency_pending_approval: false,
            related_shift_ids: [],
          },
          overtime_disposition: {
            statuses: ['not_applicable'],
            any_pending: false,
            any_denied_unauthorized: false,
            all_approved_or_not_applicable: true,
          },
          contributing_shifts: [],
        },
      ],
    },
  ],
};

describe('NativeHoursWorksheetPreview', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    cleanup();
  });

  it('renders preview-only banner, manifest, compensable hours, mixed-rate suppression, separate disposition, and day/revision trace', async () => {
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(samplePreviewResponse);

    render(<NativeHoursWorksheetPreview payPeriodId={42} />);

    await waitFor(() => {
      expect(screen.getByText('Ana Cruz')).toBeTruthy();
    });

    expect(screen.getByText(/Demo · Preview only · Non-payable/)).toBeTruthy();
    expect(screen.getByTestId('native-preview-manifest').textContent).toContain('abcdef123456');
    expect(screen.getByText('$890.00')).toBeTruthy();
    expect(screen.getByText(/Overtime authorization pending \(compensable OT still traced\)/)).toBeTruthy();
    expect(
      screen.getByText(/Pay preview suppressed: Unverified mixed-rate profile is not supported in Phase 1 native hours preview\./)
    ).toBeTruthy();

    // Expand Ana Cruz's day & revision trace
    fireEvent.click(screen.getByRole('button', { name: /Trace 2 days & revisions/i }));

    expect(screen.getByText('DTR #501 · rev 2')).toBeTruthy();
    expect(screen.getByText('Paid rest: 10m')).toBeTruthy();
    expect(screen.getByText('On-duty meal (paid): 30m')).toBeTruthy();
    expect(screen.getByText('Paid meal: 20m')).toBeTruthy();
    expect(screen.getByText('Ineligible meal waiver (workday > 6h)')).toBeTruthy();
    expect(screen.getByText(/Overnight split shift · span 15h · >14h attested/)).toBeTruthy();
    expect(screen.getByText(/Shift #701 · corr rev 1 · decision #2 \(approved by Marco North\) · OT auth: pending/)).toBeTruthy();
    expect(screen.getByText('Held (stale_review_evidence)')).toBeTruthy();

    // Expand Ben Santos to verify qualifying meal waiver trace
    fireEvent.click(screen.getByRole('button', { name: /Trace 1 day & revisions/i }));
    expect(screen.getByText('DTR #502 · rev 1')).toBeTruthy();
    expect(screen.getByText('Qualifying meal waiver (effective)')).toBeTruthy();

    // Initial mount uses safe read-only GET, never POST
    expect(nativeHoursPreviewApi.getPreview).toHaveBeenCalledTimes(1);
    expect(nativeHoursPreviewApi.generatePreview).not.toHaveBeenCalled();

    // Explicit Refresh preview uses authorized POST to project/refresh revisions
    const revisedResponse: NativeHoursWorksheetPreviewResponse = {
      ...samplePreviewResponse,
      persisted: true,
      manifest: {
        ...samplePreviewResponse.manifest,
        manifest_digest: '9999999999999999999999999999999999999999999999999999999999999999',
      },
    };
    vi.mocked(nativeHoursPreviewApi.generatePreview).mockResolvedValueOnce(revisedResponse);

    fireEvent.click(screen.getByRole('button', { name: /Refresh preview/i }));

    await waitFor(() => {
      expect(screen.getByTestId('native-preview-manifest').textContent).toContain('999999999999');
    });
    expect(nativeHoursPreviewApi.generatePreview).toHaveBeenCalledTimes(1);
    expect(nativeHoursPreviewApi.getPreview).toHaveBeenCalledTimes(1);
  });

  it('renders incomplete workweek context without leaking hidden counts or crashing on null OT splits', async () => {
    const incompleteResponse: NativeHoursWorksheetPreviewResponse = {
      ...samplePreviewResponse,
      employees: [
        {
          ...samplePreviewResponse.employees[0],
          compensable_hours: {
            allocation_complete: false,
            regular_seconds: null,
            overtime_seconds: null,
            total_seconds: 28800,
            regular_hours: null,
            overtime_hours: null,
            total_hours: 8.0,
          },
          pay_preview: {
            supported: false,
            rate_profile_status: 'incomplete_workweek_context',
            suppression_reason:
              'Weekly overtime allocation and preview pay are unavailable while the workweek has unapproved or out-of-scope time.',
            pay_rate: null,
            estimated_regular_pay: null,
            estimated_overtime_pay: null,
            estimated_gross_pay: null,
          },
          review_disposition: {
            all_days_approved: false,
            workweek_allocation_complete: false,
            approved_day_count: 1,
            held_day_count: 0,
            overtime_authorization_statuses: ['not_applicable'],
            has_pending_overtime_authorization: false,
            has_denied_overtime_authorization: false,
          },
          workweeks: [
            {
              workweek_started_on: '2026-12-06',
              workweek_ended_on: '2026-12-12',
              starts_on_weekday: 0,
              allocation_complete: false,
              incomplete_reason: 'incomplete_workweek_context',
              worked_seconds: 28800,
              regular_seconds: null,
              overtime_seconds: null,
              worked_hours: 8.0,
              regular_hours: null,
              overtime_hours: null,
              crosses_period_boundary: false,
            },
          ],
          days: [
            {
              ...samplePreviewResponse.employees[0].days[0],
              status: 'approved_unprojected',
              allocation_complete: false,
              regular_seconds: null,
              overtime_seconds: null,
              regular_hours: null,
              overtime_hours: null,
            },
          ],
        },
      ],
    };

    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(incompleteResponse);
    render(<NativeHoursWorksheetPreview payPeriodId={42} />);

    await waitFor(() => {
      expect(screen.getByText(/Incomplete workweek context/)).toBeTruthy();
    });
    expect(
      screen.getByText(/Weekly overtime allocation and preview pay are unavailable while the workweek has unapproved or out-of-scope time\./)
    ).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Trace 1 day & revisions/i }));
    expect(screen.getByText('Ready to project')).toBeTruthy();
    expect(screen.getByText(/OT split incomplete/)).toBeTruthy();
  });

  it('does not render or fetch native preview in PayRunHoursWorksheet when switch is off', () => {
    const props = {
      additionalEmployeeIds: new Set<number>(),
      bonusEdits: {},
      bonusMap: {},
      companyId: 1,
      currentPath: '/companies/1/pay-runs/42',
      departmentFilter: 'all',
      departmentOptions: [],
      displayEmployeesForHours: [],
      employeeTypeFilter: 'all' as const,
      employees: [],
      employmentGroupKey: () => 'w2' as const,
      employmentGroupLabel: () => 'W-2 Employees' as const,
      employmentGroupTone: () => ({ row: '', text: '' }),
      estimateWorksheetGross: () => 0,
      hoursMap: {},
      hasStagedWorksheetChanges: false,
      hoursSortBy: 'name' as const,
      hoursSortDirection: 'asc' as const,
      hoursTableOpen: false,
      isCalculated: false,
      isDraft: true,
      loansMap: {},
      namedLoanDrafts: {},
      namedLoanOptions: [],
      payPeriod: {
        id: 42,
        company_id: 1,
        native_hours_preview_available: false,
      } as never,
      payrollFieldAssignmentLookup: new Map(),
      payrollFieldDrafts: {},
      payrollItemByEmployeeId: new Map(),
      payrollItems: [],
      resetPayrollFieldDraft: vi.fn(),
      retainedRetirementEntries: [],
      salaryOverrideMap: {},
      searchTerm: '',
      setBonusEdits: vi.fn(),
      setBonusMap: vi.fn(),
      setDepartmentFilter: vi.fn(),
      setEmployeeTypeFilter: vi.fn(),
      setHoursSortBy: vi.fn(),
      setHoursSortDirection: vi.fn(),
      setHoursTableOpen: vi.fn(),
      setNamedLoanDrafts: vi.fn(),
      setSearchTerm: vi.fn(),
      setShowPayrollFields: vi.fn(),
      setShowTipsLoans: vi.fn(),
      showPayrollFields: false,
      showTipsLoans: false,
      tipsLoansVisibilityModeRef: { current: 'auto' as const },
      tipsMap: {},
      tipsPaidOutMap: {},
      updateHours: vi.fn(),
      updateLoan: vi.fn(),
      updatePayrollFieldDraft: vi.fn(),
      updateSalaryOverride: vi.fn(),
      updateTip: vi.fn(),
      updateTipsPaidOut: vi.fn(),
      updateWageRateHours: vi.fn(),
      worksheetPayrollFields: [],
    };

    render(<PayRunHoursWorksheet {...props} />);
    expect(screen.queryByLabelText('Native hours preview')).toBeNull();
    expect(nativeHoursPreviewApi.getPreview).not.toHaveBeenCalled();
  });
});

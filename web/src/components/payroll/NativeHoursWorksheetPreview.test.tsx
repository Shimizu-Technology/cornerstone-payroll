// @vitest-environment jsdom
import { afterEach, describe, it, expect, vi, beforeEach } from 'vitest';
import { cleanup, render, screen, fireEvent, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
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

  describe('the week the clock changes hands', () => {
    const splitWeek = (hours: string | null, message: string): NativeHoursWorksheetPreviewResponse => {
      const employee = samplePreviewResponse.employees[0];
      return {
        ...samplePreviewResponse,
        old_clock_hours: { status: hours === null ? 'not_final' : 'final', reason: null, message: hours === null ? message : null, from: '2027-01-10', to: '2027-01-15' },
        employees: [{
          ...employee,
          compensable_hours: hours === null
            ? { ...employee.compensable_hours, allocation_complete: false, regular_hours: null, overtime_hours: null }
            : employee.compensable_hours,
          workweeks: [{ ...employee.workweeks[0], old_clock: { from: '2027-01-10', to: '2027-01-15', hours, message } }],
        }],
      } as NativeHoursWorksheetPreviewResponse;
    };

    it('says which old clock hours count toward overtime', async () => {
      vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(
        splitWeek('36.00', 'Includes 36.00 hours from the old clock, January 10–15, for overtime only.'),
      );
      render(<MemoryRouter><NativeHoursWorksheetPreview payPeriodId={42} /></MemoryRouter>);
      expect(await screen.findByText('Includes 36.00 hours from the old clock, January 10–15, for overtime only.')).toBeTruthy();
      expect(screen.queryByText('Overtime can’t be worked out yet')).toBeNull();
    });

    it('says what to finish first when those hours aren’t final, and shows no split', async () => {
      const message = 'To work out overtime, Payroll needs the final hours from the old clock for January 10–15.';
      vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(splitWeek(null, message));
      render(<MemoryRouter><NativeHoursWorksheetPreview payPeriodId={42} /></MemoryRouter>);
      expect(await screen.findByText('Overtime can’t be worked out yet')).toBeTruthy();
      expect(screen.getByText(message)).toBeTruthy();
      expect(screen.getByText(/Waiting on hours from the old clock/)).toBeTruthy();
    });
  });

  it('links an unconfirmed work profile to the work profiles page', async () => {
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce({
      ...samplePreviewResponse,
      employees: [{
        ...samplePreviewResponse.employees[0],
        pay_preview: {
          ...samplePreviewResponse.employees[0].pay_preview,
          supported: false,
          rate_profile_status: 'unconfirmed_work_profile',
          suppression_reason: 'Employee work profile must be confirmed before calculating preview pay.',
          estimated_gross_pay: null,
        },
      }],
    });

    render(<MemoryRouter><NativeHoursWorksheetPreview payPeriodId={42} /></MemoryRouter>);

    const link = await screen.findByRole('link', { name: 'Confirm work profiles' });
    expect(link.getAttribute('href')).toBe('/companies/1/employees/work-profiles');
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

    // Touch target classes (>= 44px via min-h-11) on refresh and trace toggles
    const refreshBtn = screen.getByRole('button', { name: /Refresh preview/i });
    const traceAnaBtn = screen.getByRole('button', { name: /Trace 2 days & revisions/i });
    expect(refreshBtn.className).toContain('min-h-11');
    expect(traceAnaBtn.className).toContain('min-h-11');

    // Expand Ana Cruz's day & revision trace
    fireEvent.click(traceAnaBtn);

    expect(screen.getByText('DTR #501 · rev 2')).toBeTruthy();
    expect(screen.getByText('Paid rest: 10m')).toBeTruthy();
    expect(screen.getByText('On-duty meal (planned): 30m')).toBeTruthy();
    expect(screen.getByText('Paid meal (short or worked through): 20m')).toBeTruthy();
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

  it('renders daily/weekly OT non-pyramiding split, 29 CFR 778.115 weighted mixed-rate breakdown, denied OT preservation, and policy differences', async () => {
    const mixedRateAndDailyOtResponse: NativeHoursWorksheetPreviewResponse = {
      ...samplePreviewResponse,
      manifest: {
        ...samplePreviewResponse.manifest,
        manifest_version: 4,
        difference_count: 3,
      },
      employees: [
        {
          employee_id: 20,
          employee_name: 'Carla Reyes',
          employment_type: 'hourly',
          compensable_hours: {
            allocation_complete: true,
            regular_seconds: 144000,
            overtime_seconds: 21600,
            daily_overtime_seconds: 7200,
            weekly_overtime_seconds: 14400,
            total_seconds: 165600,
            regular_hours: 40.0,
            overtime_hours: 6.0,
            daily_overtime_hours: 2.0,
            weekly_overtime_hours: 4.0,
            total_hours: 46.0,
          },
          pay_preview: {
            supported: true,
            rate_profile_status: 'verified_mixed_rate_weighted',
            calculation_method: 'weighted_average_29_cfr_778_115',
            suppression_reason: null,
            pay_rate: null,
            effective_regular_rate: 22.1739,
            estimated_straight_time_pay: 1020.0,
            estimated_overtime_premium_pay: 66.52,
            estimated_regular_pay: 886.96,
            estimated_overtime_pay: 199.56,
            estimated_gross_pay: 1086.52,
            rate_segments: [
              {
                workweek_started_on: '2026-12-06',
                rate: 20.0,
                label: 'Base Hourly',
                employee_wage_rate_id: null,
                workweek_worked_seconds: 93600,
                workweek_worked_hours: 26.0,
                workweek_straight_time_pay: 520.0,
                period_worked_seconds: 93600,
                period_worked_hours: 26.0,
                period_straight_time_pay: 520.0,
                dates: ['2026-12-07', '2026-12-08', '2026-12-09'],
              },
              {
                workweek_started_on: '2026-12-06',
                rate: 25.0,
                label: 'Base Hourly',
                employee_wage_rate_id: null,
                workweek_worked_seconds: 72000,
                workweek_worked_hours: 20.0,
                workweek_straight_time_pay: 500.0,
                period_worked_seconds: 72000,
                period_worked_hours: 20.0,
                period_straight_time_pay: 500.0,
                dates: ['2026-12-10', '2026-12-11', '2026-12-12'],
              },
            ],
            workweek_rate_calculations: [
              {
                workweek_started_on: '2026-12-06',
                workweek_ended_on: '2026-12-12',
                calculation_method: 'weighted_average_29_cfr_778_115',
                workweek_worked_seconds: 165600,
                workweek_worked_hours: 46.0,
                workweek_overtime_seconds: 21600,
                workweek_overtime_hours: 6.0,
                workweek_straight_time_pay: 1020.0,
                effective_regular_rate: 22.1739,
                period_worked_seconds: 165600,
                period_worked_hours: 46.0,
                period_overtime_seconds: 21600,
                period_overtime_hours: 6.0,
                period_straight_time_pay: 1020.0,
                period_overtime_premium_pay: 66.52,
              },
            ],
          },
          review_disposition: {
            all_days_approved: true,
            workweek_allocation_complete: true,
            approved_day_count: 1,
            held_day_count: 0,
            overtime_authorization_statuses: ['denied_unauthorized'],
            has_pending_overtime_authorization: false,
            has_denied_overtime_authorization: true,
          },
          workweeks: [
            {
              workweek_started_on: '2026-12-06',
              workweek_ended_on: '2026-12-12',
              starts_on_weekday: 0,
              weekly_overtime_threshold_hours: 40.0,
              daily_overtime_threshold_hours: 8.0,
              allocation_complete: true,
              incomplete_reason: null,
              worked_seconds: 165600,
              regular_seconds: 144000,
              overtime_seconds: 21600,
              daily_overtime_seconds: 7200,
              weekly_overtime_seconds: 14400,
              worked_hours: 46.0,
              regular_hours: 40.0,
              overtime_hours: 6.0,
              daily_overtime_hours: 2.0,
              weekly_overtime_hours: 4.0,
              overtime_counted_once: true,
              crosses_period_boundary: true,
            },
          ],
          differences: [
            {
              code: 'daily_overtime_applied',
              category: 'overtime_threshold',
              severity: 'info',
              work_date: null,
              workweek_started_on: '2026-12-06',
              compensable_preserved: true,
              payable_impact: 'included_in_compensable_hours',
              summary:
                'Configured 8.0h daily / 40.0h weekly overtime thresholds applied without pyramiding (2.0h daily OT + 4.0h weekly OT = 6.0h total OT counted once).',
              details: { overtime_counted_once: true },
            },
            {
              code: 'overtime_authorization_denied_preserved',
              category: 'overtime_authorization',
              severity: 'exception',
              work_date: '2026-12-12',
              workweek_started_on: '2026-12-06',
              compensable_preserved: true,
              payable_impact: 'included_in_compensable_hours',
              summary:
                'Overtime authorization was denied as unauthorized across pay-period cutoff; known compensable overtime remains included for payment by deadline.',
              details: { overtime_authorization_status: 'denied_unauthorized' },
            },
            {
              code: 'mixed_rate_weighted_average_applied',
              category: 'wage_rate',
              severity: 'info',
              work_date: null,
              workweek_started_on: null,
              compensable_preserved: true,
              payable_impact: 'weighted_regular_rate_applied',
              summary:
                'Verified mixed-rate workweek evaluated using 29 CFR §778.115 weighted average regular rate ($22.1739/hr).',
              details: { effective_regular_rate: 22.1739 },
            },
          ],
          days: [
            {
              ...samplePreviewResponse.employees[0].days[0],
              work_date: '2026-12-12',
              worked_seconds: 36000,
              regular_seconds: 28800,
              overtime_seconds: 7200,
              daily_overtime_seconds: 7200,
              weekly_overtime_seconds: 0,
              worked_hours: 10.0,
              regular_hours: 8.0,
              overtime_hours: 2.0,
              daily_overtime_hours: 2.0,
              weekly_overtime_hours: 0.0,
              overtime_disposition: {
                statuses: ['denied_unauthorized'],
                any_pending: false,
                any_denied_unauthorized: true,
                all_approved_or_not_applicable: false,
              },
            },
          ],
        },
      ],
    };

    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(mixedRateAndDailyOtResponse);
    render(<NativeHoursWorksheetPreview payPeriodId={42} />);

    await waitFor(() => {
      expect(screen.getByText('Carla Reyes')).toBeTruthy();
    });

    expect(screen.getByTestId('native-preview-manifest').textContent).toContain('3 policy differences');
    expect(screen.getByText(/\(2\.00h daily, 4\.00h weekly · counted once\)/)).toBeTruthy();
    expect(screen.getByText('$1,086.52')).toBeTruthy();
    expect(screen.getByText(/Weighted avg \$22\.1739\/hr · 29 CFR §778\.115/)).toBeTruthy();
    expect(screen.getByText(/Unauthorized OT flagged \(compensable OT still traced\)/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Trace 1 day & revisions/i }));

    expect(screen.getByText(/thresholds: 8h daily \/ 40h weekly \(OT counted once\)/)).toBeTruthy();
    expect(screen.getByText(/29 CFR §778\.115 weighted regular rate breakdown/)).toBeTruthy();
    expect(screen.getByText(/Week 2026-12-06 to 2026-12-12: 46\.00h workweek · regular rate \$22\.1739\/hr · Straight-time \$1,020\.00, 0\.5x OT premium \$66\.52/)).toBeTruthy();
    expect(screen.getByText(/Policy differences & exceptions/)).toBeTruthy();
    expect(screen.getByText(/Overtime authorization was denied as unauthorized across pay-period cutoff/)).toBeTruthy();
    expect(screen.getByText('OT disposition: denied (unauthorized · still compensable)')).toBeTruthy();
  });

  it('renders per-workweek weighted regular rates without blending across multi-workweek pay periods', async () => {
    const multiWorkweekResponse: NativeHoursWorksheetPreviewResponse = {
      ...samplePreviewResponse,
      manifest: {
        ...samplePreviewResponse.manifest,
        manifest_version: 4,
        difference_count: 2,
      },
      employees: [
        {
          ...samplePreviewResponse.employees[0],
          employee_id: 21,
          employee_name: 'Devon Perez',
          compensable_hours: {
            allocation_complete: true,
            regular_seconds: 288000,
            overtime_seconds: 28800,
            total_seconds: 316800,
            regular_hours: 80.0,
            overtime_hours: 8.0,
            total_hours: 88.0,
          },
          pay_preview: {
            supported: true,
            rate_profile_status: 'verified_mixed_rate_weighted',
            calculation_method: 'weighted_average_29_cfr_778_115',
            suppression_reason: null,
            pay_rate: null,
            effective_regular_rate: null,
            estimated_straight_time_pay: 2040.0,
            estimated_overtime_premium_pay: 92.73,
            estimated_regular_pay: 1854.54,
            estimated_overtime_pay: 278.19,
            estimated_gross_pay: 2132.73,
            rate_segments: [
              {
                workweek_started_on: '2026-12-06',
                rate: 20.0,
                label: 'Front Desk',
                employee_wage_rate_id: 101,
                workweek_worked_seconds: 86400,
                workweek_worked_hours: 24.0,
                workweek_straight_time_pay: 480.0,
                period_worked_seconds: 86400,
                period_worked_hours: 24.0,
                period_straight_time_pay: 480.0,
                dates: ['2026-12-07', '2026-12-08', '2026-12-09'],
              },
              {
                workweek_started_on: '2026-12-06',
                rate: 25.0,
                label: 'Shift Lead',
                employee_wage_rate_id: 102,
                workweek_worked_seconds: 72000,
                workweek_worked_hours: 20.0,
                workweek_straight_time_pay: 500.0,
                period_worked_seconds: 72000,
                period_worked_hours: 20.0,
                period_straight_time_pay: 500.0,
                dates: ['2026-12-10', '2026-12-11'],
              },
            ],
            workweek_rate_calculations: [
              {
                workweek_started_on: '2026-12-06',
                workweek_ended_on: '2026-12-12',
                calculation_method: 'weighted_average_29_cfr_778_115',
                workweek_worked_seconds: 158400,
                workweek_worked_hours: 44.0,
                workweek_overtime_seconds: 14400,
                workweek_overtime_hours: 4.0,
                workweek_straight_time_pay: 980.0,
                effective_regular_rate: 22.2727,
                period_worked_seconds: 158400,
                period_worked_hours: 44.0,
                period_overtime_seconds: 14400,
                period_overtime_hours: 4.0,
                period_straight_time_pay: 980.0,
                period_overtime_premium_pay: 44.55,
              },
              {
                workweek_started_on: '2026-12-13',
                workweek_ended_on: '2026-12-19',
                calculation_method: 'weighted_average_29_cfr_778_115',
                workweek_worked_seconds: 158400,
                workweek_worked_hours: 44.0,
                workweek_overtime_seconds: 14400,
                workweek_overtime_hours: 4.0,
                workweek_straight_time_pay: 1060.0,
                effective_regular_rate: 24.0909,
                period_worked_seconds: 158400,
                period_worked_hours: 44.0,
                period_overtime_seconds: 14400,
                period_overtime_hours: 4.0,
                period_straight_time_pay: 1060.0,
                period_overtime_premium_pay: 48.18,
              },
            ],
          },
          days: [samplePreviewResponse.employees[0].days[0]],
        },
      ],
    };

    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(multiWorkweekResponse);
    render(<NativeHoursWorksheetPreview payPeriodId={42} />);

    await waitFor(() => {
      expect(screen.getByText('Devon Perez')).toBeTruthy();
    });

    expect(screen.getByText(/Per-workweek weighted avg · 29 CFR §778\.115/)).toBeTruthy();
    expect(screen.queryByText(/\$0\.00\/hr/)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: /Trace 1 day & revisions/i }));
    expect(screen.getByText(/Week 2026-12-06 to 2026-12-12: 44\.00h workweek · regular rate \$22\.2727\/hr · Straight-time \$980\.00, 0\.5x OT premium \$44\.55/)).toBeTruthy();
    expect(screen.getByText(/Week 2026-12-13 to 2026-12-19: 44\.00h workweek · regular rate \$24\.0909\/hr · Straight-time \$1,060\.00, 0\.5x OT premium \$48\.18/)).toBeTruthy();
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
      loadPayPeriod: vi.fn(),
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
      restoreSavedHours: vi.fn(),
      worksheetDraftBar: null,
      hasUnsavedWorksheetChanges: false,
      worksheetPayrollFields: [],
    };

    render(<PayRunHoursWorksheet {...props} />);
    expect(screen.queryByLabelText('Native hours preview')).toBeNull();
    expect(nativeHoursPreviewApi.getPreview).not.toHaveBeenCalled();
  });
});

// p1.08 B5 (memo 4.3): the Separate / Combined paid-meal view is labels only,
// starts at the company's setting, and is never saved.
describe('NativeHoursWorksheetPreview paid meal view', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    cleanup();
  });

  async function renderExpanded(response: NativeHoursWorksheetPreviewResponse) {
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValueOnce(response);
    render(<NativeHoursWorksheetPreview payPeriodId={42} />);
    await waitFor(() => expect(screen.getByText('Ana Cruz')).toBeTruthy());
    fireEvent.click(screen.getByRole('button', { name: /Trace 2 days & revisions/i }));
  }

  function viewButton(name: 'Separate' | 'Combined') {
    return screen.getByRole('button', { name });
  }

  it('shows planned on-duty and paid meals separately by default', async () => {
    await renderExpanded(samplePreviewResponse);

    expect(viewButton('Separate').getAttribute('aria-pressed')).toBe('true');
    expect(viewButton('Combined').getAttribute('aria-pressed')).toBe('false');
    expect(viewButton('Separate').getAttribute('type')).toBe('button');
    expect(screen.getByText('On-duty meal (planned): 30m')).toBeTruthy();
    expect(screen.getByText('Paid meal (short or worked through): 20m')).toBeTruthy();
    expect(screen.queryByText(/^Paid meals:/)).toBeNull();
    expect(screen.getByText('Labels only. Pay totals are the same in either view.')).toBeTruthy();
  });

  it('starts combined when the company chose combined', async () => {
    await renderExpanded({ ...samplePreviewResponse, meal_pay_reporting_mode: 'combined' });

    expect(viewButton('Combined').getAttribute('aria-pressed')).toBe('true');
    expect(screen.getByText('Paid meals: 50m')).toBeTruthy();
    expect(screen.queryByText(/On-duty meal \(planned\)/)).toBeNull();
    expect(screen.queryByText(/Paid meal \(short or worked through\)/)).toBeNull();
  });

  it('toggles views without changing totals, refetching, or reshaping the toggle', async () => {
    await renderExpanded(samplePreviewResponse);
    const totalsBefore = screen.getByText('$890.00').textContent;
    const separateClasses = viewButton('Separate').className.replace(/bg-indigo-700 text-white|text-indigo-800 hover:bg-indigo-50/g, '');
    const toggleGroup = viewButton('Separate').parentElement;

    fireEvent.click(viewButton('Combined'));

    expect(screen.getByText('Paid meals: 50m')).toBeTruthy();
    expect(screen.queryByText('On-duty meal (planned): 30m')).toBeNull();
    expect(screen.getByText('Paid rest: 10m')).toBeTruthy();
    expect(screen.getByText('$890.00').textContent).toBe(totalsBefore);
    // Same group, same size classes: only the pressed colors swap.
    expect(viewButton('Separate').parentElement).toBe(toggleGroup);
    expect(viewButton('Separate').className.replace(/bg-indigo-700 text-white|text-indigo-800 hover:bg-indigo-50/g, ''))
      .toBe(separateClasses);
    expect(viewButton('Combined').className).toContain('min-w-[5.5rem]');

    fireEvent.click(viewButton('Separate'));
    expect(screen.getByText('On-duty meal (planned): 30m')).toBeTruthy();
    expect(screen.getByText('Paid meal (short or worked through): 20m')).toBeTruthy();
    expect(nativeHoursPreviewApi.getPreview).toHaveBeenCalledTimes(1);
    expect(nativeHoursPreviewApi.generatePreview).not.toHaveBeenCalled();
  });

  it('starts again from the company setting when the pay period changes', async () => {
    vi.mocked(nativeHoursPreviewApi.getPreview)
      .mockResolvedValueOnce(samplePreviewResponse)
      .mockResolvedValueOnce({ ...samplePreviewResponse, pay_period_id: 43 });
    const { rerender } = render(<NativeHoursWorksheetPreview payPeriodId={42} />);
    await waitFor(() => expect(screen.getByText('Ana Cruz')).toBeTruthy());
    fireEvent.click(viewButton('Combined'));
    expect(viewButton('Combined').getAttribute('aria-pressed')).toBe('true');

    rerender(<NativeHoursWorksheetPreview payPeriodId={43} />);
    await waitFor(() => expect(nativeHoursPreviewApi.getPreview).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.getByText('Ana Cruz')).toBeTruthy());

    expect(viewButton('Separate').getAttribute('aria-pressed')).toBe('true');
    expect(viewButton('Combined').getAttribute('aria-pressed')).toBe('false');
  });
});

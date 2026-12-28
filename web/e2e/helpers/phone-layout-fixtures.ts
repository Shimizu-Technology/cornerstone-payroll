import type { Page } from '@playwright/test';
import { serveFonts } from './google-fonts';
import type { DailyTask } from '../../src/services/tax-practice-work';
import type { ShiftReviewStatus, TimekeepingShiftReviewItem } from '../../src/services/timekeeping-reviews';
import type { WorkforceHoursRow, WorkforceHoursTotals } from '../../src/services/timekeeping-workforce-exports';
import type { Employee } from '../../src/types';

// A mocked staff API with a few populated rows on each page, so the phone layout
// checks lay out real cards, badges and tables. Every person and company is made up.

const employee = (id: number, first: string, last: string, extra: Partial<Employee> = {}): Employee => ({
  id, company_id: 1, first_name: first, last_name: last, created_at: '2026-01-05T00:00:00Z', updated_at: '2026-01-05T00:00:00Z',
  employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly', filing_status: 'single',
  allowances: 0, additional_withholding: 0, w4_dependent_credit: 0, w4_form_version: 2025, w4_step2_multiple_jobs: false,
  w4_step4a_other_income: 0, w4_step4b_deductions: 0, hire_date: '2026-01-05', retirement_rate: 0, roth_retirement_rate: 0,
  email: `${first.toLowerCase()}.${last.toLowerCase()}@example.test`, ...extra,
});

const employees = [
  employee(31, 'Demo', 'Worker'),
  employee(32, 'Alexandrina', 'Featherstonehaugh-Montgomery', { employment_type: 'salary', salary_type: 'annual', pay_rate: 64000 }),
  employee(33, 'Sam', 'Lee', { status: 'inactive' }),
];

const draftPeriod = {
  key: 'native:88', record_type: 'native', id: 88, company_id: 1,
  start_date: '2026-11-23', end_date: '2026-12-06', pay_date: '2026-12-11',
  status: 'draft', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
  employee_count: 3, total_gross: 0, total_net: 0, processed_at: null, processed_by_name: null,
  source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
  capabilities: { view: true, edit: true, delete: true, enter_hours: true, run: false, approve: false, commit: false },
};

const times = (inAt: string, outAt: string): TimekeepingShiftReviewItem['original'] => ({
  clocked_in_at: inAt, clocked_out_at: outAt, clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05',
  workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam', worked_seconds: 36000, paid_break_seconds: 600, unpaid_break_seconds: 1800,
});

const shift = (id: string, name: string, reviewStatus: ShiftReviewStatus): TimekeepingShiftReviewItem => ({
  id, clock_subject_id: `5${id}`, employee: { id: Number(id), full_name: name, status: 'active' },
  review_group: { id: 3, name: 'North Operations', code: 'NORTH', status: 'active' },
  status: 'completed', entry_source: 'phone', self_review_blocked: false, current_review_status: reviewStatus, has_exceptions: true,
  original: times('2026-12-05T08:00:00+10:00', '2026-12-05T18:30:00+10:00'),
  effective: { corrected: false, ...times('2026-12-05T08:00:00+10:00', '2026-12-05T18:30:00+10:00') },
  compensable_time: {
    known_compensable_worked_seconds: 36000, original_worked_seconds: 36000, corrected_worked_seconds: null, weekly_worked_seconds: 151200,
    weekly_overtime_threshold_seconds: 144000, weekly_overtime_seconds: 7200, daily_over_8h: true, overtime_flagged: true,
    overtime_authorization_status: 'pending', compensable_regardless_of_ot_authorization: true,
    notice: 'Known compensable worked time remains distinct from overtime authorization review.',
  },
  pay_policy: {
    workweek: { starts_on_weekday: 0, timezone: 'Pacific/Guam', confirmation_status: 'confirmed', workweek_started_on: '2026-11-29' },
    work_profile: { pay_basis: 'hourly', overtime_status: 'nonexempt', confirmation_status: 'confirmed', standard_weekly_hours: 40 },
  },
  policy_summary: { meal_waiver_pending_employer_attestation: true, split_shift_emergency_pending_approval: false },
  work_choice: null,
  punches: [{ id: `${id}1`, punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-05T08:00:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null }],
  breaks: [],
  exceptions: [{
    id: `${id}9`, exception_type: 'meal_waiver', authority_kind: 'worker_report', capture_channel: 'phone', work_date: '2026-12-05',
    related_shift_id: null, worker_consented: true, employer_consented: false, extraordinary_emergency: false,
    reason: 'Short shift waiver requested', evidence_summary: 'Worker signed waiver form', recorded_at: '2026-12-05T13:00:00+10:00',
    actor_user_id: 22, actor_name: name,
  }],
  recovery_events: [], corrections: [], decisions: [], current_decision: null,
  source_revision: {
    shift_id: id, clock_subject_id: `5${id}`, correction_revision: 0, latest_correction_id: null, decision_number: 0, latest_decision_id: null,
    target_source_revision: null, decision_covers_latest_correction: false, effective_work_date: '2026-12-05',
    effective_workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam', revision_token: `s${id}:c0:d0`,
  },
});

export const cleanWaitingShift: TimekeepingShiftReviewItem = {
  ...shift('103', 'Ben Santos', 'pending'),
  has_exceptions: false,
  location_flagged: false,
  exceptions: [],
  policy_summary: { meal_waiver_pending_employer_attestation: false, split_shift_emergency_pending_approval: false },
  compensable_time: {
    known_compensable_worked_seconds: 28800, original_worked_seconds: 28800, corrected_worked_seconds: null, weekly_worked_seconds: 115200,
    weekly_overtime_threshold_seconds: 144000, weekly_overtime_seconds: 0, daily_over_8h: false, overtime_flagged: false,
    overtime_authorization_status: 'not_applicable', compensable_regardless_of_ot_authorization: true,
    notice: 'Known compensable worked time remains distinct from overtime authorization review.',
  },
};

const shifts = [shift('101', 'Ana Cruz', 'pending'), cleanWaitingShift, shift('102', 'Alexandrina Featherstonehaugh-Montgomery', 'approved')];

const hourTotals = (worked: string, overtime = '0.00'): WorkforceHoursTotals => ({
  shift_count: 6, denied_shift_count: 1, worked_seconds: 0, regular_seconds: 0, overtime_seconds: 0, paid_break_seconds: 0,
  unpaid_break_seconds: 0, approved_seconds: 0, pending_seconds: 0, needs_correction_seconds: 0, denied_seconds: 0,
  worked_hours: worked, regular_hours: worked, overtime_hours: overtime, paid_break_hours: '0.17', unpaid_break_hours: '2.50',
  approved_hours: worked, pending_hours: '4.33', needs_correction_hours: '4.25', denied_hours: '3.00',
});

const exportRow = (shiftId: number, name: string): WorkforceHoursRow => ({
  shift_id: shiftId, clock_subject_id: 20 + shiftId, employee_id: shiftId, worker_name: name, review_group: { id: 3, name: 'North Group' },
  work_category: 'Front of house', site: 'Main Kitchen', work_date: '2026-12-08', clocked_in_at: '2026-12-08T08:00:00+10:00',
  clocked_out_at: '2026-12-08T17:30:00+10:00', corrected: false, review_status: 'approved', counted: true, worked_seconds: 32400,
  regular_seconds: 28800, overtime_seconds: 3600, paid_break_seconds: 600, unpaid_break_seconds: 1800, exceptions: [], notes: [],
});

const hoursPreview = {
  company: { id: 1, name: 'Demo Bakery Co', demo: true },
  scope: { from_date: '2026-12-06', to_date: '2026-12-19', review_groups: [], unassigned_included: true, employee_id: null, timezone: 'Pacific/Guam' },
  audience: 'staff',
  formats: [{ key: 'hours_summary_pdf', label: 'Hours summary' }, { key: 'detailed_csv', label: 'Detailed shifts' }],
  review_group_options: [{ id: 3, name: 'North Group' }, { id: 4, name: 'South Group' }],
  pay_periods: [{ id: 77, start_date: '2026-12-06', end_date: '2026-12-19' }],
  rows: [exportRow(1, 'Ana Cruz'), exportRow(2, 'Alexandrina Featherstonehaugh-Montgomery')],
  open_shifts: [{ shift_id: 9, clock_subject_id: 21, employee_id: 1, worker_name: 'Ana Cruz', review_group: { id: 3, name: 'North Group' }, work_date: '2026-12-19', clocked_in_at: '2026-12-19T17:00:00+10:00' }],
  workers: [
    { clock_subject_id: 21, employee_id: 1, name: 'Ana Cruz', review_groups: ['North Group'], totals: hourTotals('62.17', '6.50'), open_shift_count: 1, shift_ids: [] },
    { clock_subject_id: 22, employee_id: 2, name: 'Alexandrina Featherstonehaugh-Montgomery', review_groups: ['North Group', 'South Group'], totals: hourTotals('41.00'), open_shift_count: 0, shift_ids: [] },
  ],
  totals: hourTotals('103.17', '6.50'),
  notes: ['Hours are rounded to two decimals per shift and per total.'],
  reference: 'abc123def456',
  generated_at: '2026-12-19T18:00:00+10:00',
};

const dailyTask = (id: number, title: string, extra: Partial<DailyTask> = {}): DailyTask => ({
  id, task_date: '2026-12-09', title, description: null, priority: 'normal', status: 'not_started', done: false, position: id * 10,
  due_on: null, assigned_to_id: 3, created_by_id: 3, completed_at: null, completed_by_id: null, tax_client_id: null, tax_client_name: null,
  practice_service_type_id: null, tax_return_id: null, copied_from_id: null, created_at: '2026-12-09T00:00:00Z', updated_at: '2026-12-09T00:00:00Z',
  ...extra,
});

const dailyTasks = [
  dailyTask(1, 'Call back about the amended return'),
  dailyTask(2, 'Collect signed engagement letter and W-2s for the household return before Friday', {
    priority: 'urgent', status: 'pending_info', due_on: '2026-12-12', tax_client_id: 12, tax_client_name: 'Example Trading Company Limited Liability Co',
  }),
];

/**
 * reviewBatches: the company has review batches (clock rules on), so the queue says so and a
 * single approval comes back as an undoable 1-shift batch, open for 15 minutes from now (AP-5).
 */
export async function mockPhoneLayoutApi(page: Page, clientManager = false, { reviewBatches = false }: { reviewBatches?: boolean } = {}): Promise<void> {
  // Google Fonts come from e2e/fonts, so the checks never wait on the network and measure
  // the app's own fonts: the fallback system font is wider and changes what fits.
  await serveFonts(page);
  let currentShifts: TimekeepingShiftReviewItem[] = shifts.map((item) => ({
    ...item,
    source_revision: { ...item.source_revision },
  }));
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path === '/auth/me') {
      body = {
        user: {
          id: 3, email: 'owner@example.test', name: 'Demo Owner', role: clientManager ? 'client' : 'super_admin', client_access_level: clientManager ? 'manager' : null, organization_id: 1, organization_name: 'Example Firm',
          company_id: 1, company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1],
          capabilities: clientManager ? [] : ['payroll_operations', 'manage_organization', 'manage_client_configuration', 'manage_client_administration'],
        },
        roles: { staff: !clientManager, client: clientManager, employee_links_count: 0, tax_staff: !clientManager, tax_workspace_active: !clientManager },
        entitlements: { organization_modules: clientManager ? [] : ['org.tax_practice'] },
      };
    } else if (path === '/companies') {
      body = {
        companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 2, total_employees: 3, payroll_environment: 'live', manage_client_timekeeping: clientManager, client_capabilities: clientManager ? [] : ['manage_client_configuration', 'manage_employee_status'] }],
        current_company_id: 1, can_switch_company: false, can_manage_clients: !clientManager,
      };
    } else if (path === '/admin/employees') {
      body = { data: employees, meta: { current_page: 1, total_pages: 1, total_count: employees.length } };
    } else if (path === '/employees/31' || path === '/admin/employees/31') {
      body = { data: employees[0] };
    } else if (path === '/admin/payroll_history') {
      body = { data: [draftPeriod], meta: { current_page: 1, per_page: 50, total_count: 1, total_pages: 1, statuses: { draft: 1 }, sources: { cornerstone: 1 }, years: [2026] } };
    } else if (path === '/admin/payroll_fields') {
      body = { payroll_fields: [] };
    } else if (path === '/admin/tax_configs') {
      body = { tax_configs: [] };
    } else if (path === '/admin/tax_year_readiness') {
      body = { verified_years: [2026], warnings: [] };
    } else if (path === '/notification_settings') {
      body = { data: { email_delivery_enabled: true, digest_time_label: '5:00 PM Guam time', recent_alerts: [], categories: [] } };
    } else if (path === '/admin/timekeeping_reviews' || path === '/client/timekeeping_reviews') {
      body = {
        company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
        assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
        summary: {
          total_shifts: currentShifts.length,
          pending_count: currentShifts.filter((s) => s.current_review_status === 'pending').length,
          approved_count: currentShifts.filter((s) => s.current_review_status === 'approved').length,
          denied_count: currentShifts.filter((s) => s.current_review_status === 'denied').length,
          needs_correction_count: currentShifts.filter((s) => s.current_review_status === 'needs_correction').length,
          exceptions_count: currentShifts.filter((s) => s.has_exceptions).length,
          overtime_flagged_count: currentShifts.filter((s) => s.compensable_time.overtime_flagged).length,
        },
        shifts: currentShifts, cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
        ...(reviewBatches ? { review_batches_available: true } : {}),
      };
    } else if (/^\/admin\/timekeeping_reviews\/shifts\/[^/]+$/.test(path)) {
      const id = path.split('/').pop();
      const shift = currentShifts.find((item) => item.id === id) ?? currentShifts[0];
      body = { shift: { ...shift, history: [] }, can_correct_locked_time: true };
    } else if (/^\/admin\/timekeeping_reviews\/shifts\/[^/]+\/decisions$/.test(path)) {
      const id = path.split('/')[4];
      const base = currentShifts.find((item) => item.id === id) ?? currentShifts[0];
      const payload = route.request().postDataJSON() as {
        review_status?: ShiftReviewStatus;
        overtime_authorization_status?: TimekeepingShiftReviewItem['compensable_time']['overtime_authorization_status'];
        reason?: string | null;
      } | null;
      const nextReviewStatus = payload?.review_status ?? 'approved';
      const nextOtStatus = payload?.overtime_authorization_status ?? base.compensable_time.overtime_authorization_status;
      const nextDecisionNumber = base.source_revision.decision_number + 1;
      const updated: TimekeepingShiftReviewItem = {
        ...base,
        current_review_status: nextReviewStatus,
        compensable_time: { ...base.compensable_time, overtime_authorization_status: nextOtStatus },
        source_revision: {
          ...base.source_revision,
          decision_number: nextDecisionNumber,
          revision_token: `s${base.id}:c${base.source_revision.correction_revision}:d${nextDecisionNumber}`,
        },
      };
      currentShifts = currentShifts.map((item) => (item.id === base.id ? updated : item));
      body = {
        action: 'decide_shift',
        decision: {
          id: `90${nextDecisionNumber}`, shift_id: base.id, decision_number: nextDecisionNumber, supersedes_decision_id: null, shift_correction_id: null,
          target_source_revision: base.source_revision.correction_revision, review_group_id: 3, actor_user_id: 3, actor_name: 'Demo Owner',
          review_status: nextReviewStatus, overtime_authorization_status: nextOtStatus,
          compensable_worked_seconds: base.compensable_time.known_compensable_worked_seconds,
          reason: payload?.reason ?? null, decided_at: '2026-12-05T19:00:00+10:00', metadata: {},
        },
        shift: updated,
        ...(reviewBatches && nextReviewStatus === 'approved' ? {
          review_batch: {
            id: `5${base.id}`, action_key: `single-${base.id}`, review_status: 'approved', status: 'active', reversible: true,
            reason: 'Approved one shift in review.', actor_user_id: 3, actor_name: 'Demo Owner', actor_role: 'super_admin',
            requested_count: 1, saved_count: 1, refused_count: 0, review_group_ids: [3],
            created_at: new Date().toISOString(), finalized_at: new Date().toISOString(),
            undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
            undone_at: null, undone_by_user_id: null, undone_by_name: null, undo_reason: null, reverted_count: 0, preserved_count: 0,
          },
        } : {}),
      };
    } else if (path === '/admin/timekeeping_period_locks' || path === '/client/timekeeping_period_locks') {
      body = { company_id: 1, timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, locks: [] };
    } else if (path === '/admin/timekeeping_workforce_exports' || path === '/client/timekeeping_workforce_exports') {
      body = clientManager ? { ...hoursPreview, audience: 'client' } : hoursPreview;
    } else if (path === '/client/timekeeping_kiosks') {
      body = {
        company_id: 1, module_open: true, devices: [], sites: [],
        settings: { identification_mode: 'pin_only', break_types: [] },
        workers: [{ employee_id: '21', full_name: 'Ana Cruz', status: 'active', credential: null, assigned_sites: [] }],
      };
    } else if (path === '/client/timekeeping_kiosk_pins') {
      body = { scope: 'company', module_open: true, can_reset: true, identification_mode: 'pin_only', locked_count: 0,
        kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, workers: [] };
    } else if (path === '/client/timekeeping_kiosks/workers/21/pin') {
      body = { mode: 'worker_self_set', pin: null };
    } else if (path === '/tax_practice/context') {
      body = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' };
    } else if (path === '/tax_practice/daily_tasks') {
      const date = url.searchParams.get('date') ?? '2026-12-10';
      body = { daily_tasks: dailyTasks.filter((task) => task.task_date === date), meta: { from: date, to: date, scope: 'mine', today: '2026-12-10' }, statuses: [], done_statuses: [], priorities: [] };
    } else if (path === '/tax_practice/returns') {
      body = { returns: [], meta: { total: 0 } };
    } else if (path === '/tax_practice/clients') {
      body = { clients: [], meta: { page: 1, per_page: 8, total: 0 } };
    } else if (path === '/admin/timekeeping_self_approval_grants') {
      // "Approvers can approve their own time": off, nobody named.
      body = { enabled: false, grants: [], candidates: [] };
    } else if (path.endsWith('payroll_fields')) {
      body = { employee_payroll_fields: [] };
    }
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

import { expect, test, type Page, type Route } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import { context, employeeBaseUrl, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// p2.93: the staff screens people got stuck on. At phone and computer widths, each one shows its
// main action, fits the screen and stays free of our own words. Everyone and every amount is made up.
//
// WEAK_SCREENS_EVIDENCE=<folder> writes pictures there; WEAK_SCREENS_PHASE=before skips the checks (old code).
const evidenceDir = process.env.WEAK_SCREENS_EVIDENCE;
const before = process.env.WEAK_SCREENS_PHASE === 'before';

const NOW = new Date('2026-12-29T02:00:00Z'); // Dec 29, noon in Guam.
const KITCHEN = { id: 1, name: 'Harbor Finch Kitchen', active: true, firm_ops_enabled: true, pay_frequency: 'biweekly', active_employees: 4, total_employees: 6,
  payroll_environment: 'live', organization_id: 1, organization_name: 'Example Firm', manage_client_timekeeping: true,
  client_capabilities: ['manage_client_configuration', 'manage_employee_status', 'manage_client_check_settings', 'manage_client_administration'] };
const CAFE = { ...KITCHEN, firm_ops_enabled: false, id: 2, name: 'Reef Lantern Cafe', active_employees: 3, total_employees: 3 };
const PRACTICE = { ...KITCHEN, id: 3, name: 'Practice Kitchen', payroll_environment: 'test', test_workspace: true, test_workspace_purpose: 'practice',
  test_workspace_purpose_label: 'Practice', migration_rehearsal_status: 'ready', test_workspace_manifest: {}, test_workspace_source_company_name: KITCHEN.name };

type Bodies = Record<string, unknown>;
const json = (route: Route, body: unknown): Promise<void> => route.fulfill({ json: body });

async function mockStaff(page: Page, bodies: Bodies): Promise<void> {
  await page.clock.setFixedTime(NOW);
  await mockPhoneLayoutApi(page);
  const all: Bodies = {
    '/auth/me': {
      user: { id: 3, email: 'staff@example.test', name: 'Avery Sample', role: 'super_admin', organization_id: 1, organization_name: 'Example Firm',
        company_id: 1, company_name: KITCHEN.name, home_company_id: 1, assigned_company_ids: [1, 2, 3],
        capabilities: ['payroll_operations', 'staff_workspace', 'manage_users', 'manage_organization', 'manage_organization_modules', 'manage_platform',
          'manage_client_configuration', 'manage_client_administration', 'manage_employee_app_switch', 'use_printer_profiles',
          'manage_printer_profile_library', 'manage_client_check_settings'] },
      roles: { staff: true, client: false, employee_links_count: 0 },
    },
    '/companies': { companies: [KITCHEN, CAFE, PRACTICE], current_company_id: 1, can_switch_company: true, can_manage_clients: true, can_view_client_management: true, billing_company_ids: [1, 2] },
    ...bodies,
  };
  await page.route('**/api/v1/**', (route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/cable_ticket' || path.endsWith('/comparison')) return route.fulfill({ status: 404, json: { error: 'Not in this test' } });
    if (path.endsWith('/employee_tax_forms') || path.endsWith('_tax_forms')) return json(route, { can_post: false, blocker: 'not_filed', blocker_message: null, w2_delivery: null, documents: [] });
    return path in all ? json(route, all[path]) : route.fallback();
  });
}

// ── What each screen loads ──
const SHIFT = { employee_id: 1, full_name: 'Casey Example', shift_id: '501', status: 'working', clocked_in_at: '2026-12-29T00:00:00Z',
  elapsed_seconds: 7200, worked_seconds_so_far: 7200, work_category_name: null };
const LEFT_OPEN = { ...SHIFT, employee_id: 2, full_name: 'Jordan Sample', shift_id: '502', clocked_in_at: '2026-12-28T03:00:00Z',
  elapsed_seconds: 82800, worked_seconds_so_far: 82800, stale: true, stale_reason: 'overdue_auto_close' };
const ASK_SOMEONE = { employee_id: 3, full_name: 'Riley Placeholder', shift_id: '503', status: 'working', clocked_in_at: '2026-12-27T21:00:00Z',
  elapsed_seconds: 104400, work_category_name: null, view_only: true, stale: true, stale_reason: 'overdue_auto_close', ask_names: ['Morgan Test'] };
const WHOS_WORKING = { company_id: 1, timezone: 'Pacific/Guam', as_of: NOW.toISOString(), work_date: '2026-12-29', review_groups_assigned: true, whole_team: true,
  working: [SHIFT, LEFT_OPEN, ASK_SOMEONE], scheduled_not_clocked_in: [],
  summary: { total_clocked_in: 3, working_count: 3, on_break_count: 0, stale_count: 2, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 } };
const TIME: Bodies = {
  '/admin/timekeeping_team/whos_working': WHOS_WORKING,
  '/admin/timekeeping_team/activity': { company_id: 1, timezone: 'Pacific/Guam', week_start: '2026-12-27', week_end: '2027-01-02', previous_week_start: '2026-12-20',
    next_week_start: '2027-01-03', workers: [], recordable_workers: [], refused_clock_ins: [],
    summary: { worker_count: 0, scheduled_seconds: 0, worked_seconds: 0, late_count: 0, review_flag_count: 0 } },
  '/admin/timekeeping_today': { company_id: 1, timezone: 'Pacific/Guam', as_of: NOW.toISOString(), work_date: '2026-12-29', scope: 'staff',
    review_groups_assigned: true, attention_count: 0, attention_items: [], categories: [], whos_working: WHOS_WORKING },
  '/admin/timekeeping_today/whos_working': WHOS_WORKING,
};

const ASKER = { employee_id: '7', full_name: 'Jordan Sample', email_on_file: true, open_request_id: '31' };
const STUBS: Bodies = {
  '/admin/timekeeping_statements': { scope: 'company', review_groups_assigned: true, open_request_count: 1,
    requests: [{ id: '31', employee_id: '7', full_name: 'Jordan Sample', source: 'kiosk', status: 'open', requested_at: '2026-12-28T23:15:00Z', resolved_at: null, asked_for: 'latest' }],
    workers: [{ employee_id: '5', full_name: 'Casey Example', email_on_file: true, open_request_id: null }, ASKER],
    limits: { link_hours: 72, uses_per_link: 3, sends_per_worker_per_day: 10, sends_per_statement_per_day: 3 } },
  '/admin/timekeeping_statements/workers/7': { worker: ASKER, sends_left_today: 10, recent_links: [], statements: [
    ['501', '2026-12-18', '2026-11-29', '2026-12-12'], ['499', '2026-12-04', '2026-11-15', '2026-11-28'],
  ].map(([id, pay_date, period_start, period_end]) => ({ id, pay_date, period_start, period_end, sent_today: 0, sent_total: 0, can_send: true })) },
};

const yearEndStep = (key: string, number: number, title: string, status: string, data: unknown = {}) =>
  ({ key, number, title, status, summary: '', issues: [], data });
const formPerson = (id: number, name: string, over: Record<string, unknown> = {}) => ({ employee_id: id, name, kind: 'employee', printed_name: [name],
  printed_address: [`${id} Sample Street`, 'Test City, GU 96910'], tax_id_type: 'SSN', tax_id_last4: `000${id}`, w9_on_file: null, missing_fields: [],
  details_checked: true, address_line1: `${id} Sample Street`, address_line2: null, city: 'Test City', state: 'GU', zip: '96910',
  edit_path: `/companies/1/employees/${id}/edit`, ...over });
const yearEndDocument = (key: string, title: string, over: Record<string, unknown> = {}) => ({ key, title, description: 'For your records.', detail: '',
  format: 'pdf', contains_full_ssn: false, draft: true, available: true, unavailable_reason: null,
  download: { path: `/admin/reports/${key}`, params: { year: 2026 } }, ...over });
const YEAR_END: Bodies = {
  '/admin/year_end/box12_classifications': { data: { tax_year: 2026, can_review: false, methods: [], employees: [], csv_preview_rows: [], summary: { employee_count: 0,
    unresolved_tip_employees: 0, unresolved_overtime_employees: 0, stale_classification_count: 0, total_box12_tp: 0, total_box12_tt: 0 } } },
  '/admin/year_end/checklist': { data: {
    company: { id: 1, name: KITCHEN.name, demo: false, active: true, test_workspace: false }, tax_year: 2026, status: 'needs_action', issue_count: 1,
    next_step: 'people', files_w2: true, files_1099: true, permissions: { can_record_decision: true, can_acknowledge: true, can_mark_ready: true },
    steps: [
      yearEndStep('people', 3, 'Employees and payees', 'done', { employees: [], contractors: [], one_off_payees: [], w2_employee_count: 2, contractor_count: 1,
        contractor_error: null, people_for_forms: [formPerson(1, 'Casey Example'), formPerson(2, 'Jordan Sample', { details_checked: false }),
          formPerson(3, 'Riley Placeholder', { kind: 'contractor', w9_on_file: true })] }),
      yearEndStep('print_and_file', 8, 'Print and file', 'available', { final: false, documents: [
        yearEndDocument('w2_employee_copies', 'Employee copies (B and C)'),
        yearEndDocument('form_1096_totals', '1096 totals', { missing_firm_fields: ['contact_name', 'address_line1'] }),
      ] }),
    ],
  } },
};

const CHECK = { id: 3, pay_period_id: 2, employee_id: 7, employee_name: 'Jordan Sample', company_id: 1, employment_type: 'hourly', pay_rate: 15, hours_worked: 40,
  overtime_hours: 0, holiday_hours: 0, pto_hours: 0, bonus: 0, reported_tips: 50, tips_paid_out: 0, gross_pay: 650, net_pay: 570, total_deductions: 80,
  withholding_tax: 20, social_security_tax: 40, medicare_tax: 10, check_number: '8101', check_status: 'prepared', reconciliation_status: 'prepared',
  payment_delivery_method: 'paper_check', statement_only: false, effective_payment_delivery_method: 'paper_check', events: [] };
const PAY_RUN: Bodies = {
  '/admin/companies/1': { company: { ...KITCHEN, next_check_number: 8102 } },
  '/admin/pay_periods/2': { pay_period: { id: 2, company_id: 1, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'committed',
    cycle: 'regular', run_purpose: 'regular', can_issue_corrective_paycheck: true, payroll_items: [CHECK] } },
  '/admin/pay_periods/2/checks': { checks: [CHECK], direct_deposit_items: [], earnings_statement_items: [CHECK], meta: { total: 1, prepared: 1 } },
  '/admin/pay_periods/2/print_history': { print_history: { entries: [], more: false, checks: null, stubs: null, unmatched_older_files: false, voided_run_file: false } },
  '/admin/pay_periods/2/source_freshness': { source_freshness: { applies: false, release_allowed: true } },
  '/admin/pay_periods/2/non_employee_checks': { non_employee_checks: [] },
  '/admin/non_employee_checks': { non_employee_checks: [] },
  '/admin/pay_periods/2/supplemental_pay_periods': { supplemental_pay_periods: [] },
  '/admin/pay_periods/2/timecards': [],
  '/admin/pay_periods/2/payroll_field_inputs': { payroll_field_inputs: { fields: [], assignments: [] } },
};

const PRINTER = { id: 8, organization_id: 1, name: 'Payroll room printer', description: 'Load paper face down, logo first', notes: null,
  check_stock_type: 'bottom_check', check_offset_x: 0.125, check_offset_y: -0.05, check_layout_config: {}, is_default: false, created_by_id: 3, created_by_name: 'Avery Sample',
  updated_by_id: 3, updated_by_name: 'Avery Sample', selection_count: 1, selected_for_current_user: true, lock_version: 3,
  created_at: '2026-09-22T00:00:00Z', updated_at: '2026-09-22T00:00:00Z' };
const CHECK_SETTINGS: Bodies = {
  '/admin/companies/check_settings': { check_settings: { check_stock_type: 'bottom_check', check_offset_x: 0.125, check_offset_y: -0.05, bank_name: 'Sample Bank', bank_address: '',
    check_layout_config: {}, check_memo_template: '', auto_create_fit_check: false, require_distinct_check_print_confirmer: false, next_check_number: 1041,
    active_printer_profile_id: 8, active_printer_profile_name: PRINTER.name, active_printer_profile_lock_version: 3 } },
  '/admin/companies/check_layout': { check_layout: null },
  '/admin/printer_profiles': { printer_profiles: [PRINTER], selections: [], active_printer_profile_id: 8 },
};

const PAYDAYS = [
  ['2026-12-13', '2026-12-26', '2026-12-31', '2026-12-24', '2026-12-29'], ['2026-12-27', '2027-01-09', '2027-01-14', '2027-01-08', '2027-01-12'],
  ['2027-01-10', '2027-01-23', '2027-01-28', '2027-01-22', '2027-01-26'],
].map(([start_date, end_date, pay_date, files_due_on, approval_due_on]) =>
  ({ start_date, end_date, pay_date, files_due_on, approval_due_on, files_due_overridden: false, approval_due_overridden: false, warnings: [] }));
const PAYDAY_RULE = { rule: 'next_business_day', rule_label: 'Next business day (within 7 days of the period end)', calendar: 'fed_and_guam' };
const PAY_SCHEDULE: Bodies = {
  '/admin/pay_schedule_settings': { pay_schedule_settings: {
    pay_schedule: { id: 31, effective_on: '2026-11-01', frequency: 'biweekly', period_rule: 'biweekly', period_start_weekday: 0, period_anchor_date: '2026-11-01',
      pay_date_rule: 'days_after_period_end', pay_date_offset_days: 5, payroll_cutoff_days_before: 7, payroll_cutoff_at_minutes: 1020,
      time_tracking_cutoff_rule: 'before_pay_date', time_tracking_cutoff_days: 1, timezone: 'Pacific/Guam', source: 'operator_confirmed',
      confirmation_status: 'confirmed', notes: 'Confirmed by the client', client_files_due_days_before_payday: null, client_approval_due_days_before_payday: null },
    workweek: { id: 32, effective_on: '2026-11-01', starts_on_weekday: 0, starts_at_minutes: 0, timezone: 'Pacific/Guam', source: 'operator_confirmed',
      confirmation_status: 'confirmed', notes: 'Confirmed by the client' },
    upcoming_pay_schedule: null, aire_connected: false, firm_ops_enabled: true,
    firm_deadline_defaults: { client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2, max_days_before_payday: 31 },
    next_firm_schedule: PAYDAYS[0], payday_rule: PAYDAY_RULE, payday_rule_at_effective_on: PAYDAY_RULE, operating_profile_lock_version: 3, open_calculated_history_runs: [],
  } },
  '/admin/pay_schedule_settings/upcoming_paydays': { upcoming_paydays: PAYDAYS, firm_ops_enabled: true, reason: null },
};

const skipped = (id: string, description: string, actor: string | null, reason: string | null) => ({ id, client: KITCHEN.name, company_id: 1, type: 'payroll_intake',
  description, actor, occurred_at: '2026-12-10T00:00:00Z', reason, expires_on: null, status: 'recorded', path: '/companies/1/pay-runs/2' });
const OVERRIDES: Bodies = { '/admin/reports/overrides': {
  rows: [skipped('a', 'Casey Example · imported payroll, set bonus to $100.00', 'Morgan Test', null), skipped('b', 'Jordan Sample · imported payroll, warnings accepted', null, 'The client confirmed it.')],
  total: 2, page: 1, per_page: 25, from: '2026-12-01', through: '2026-12-31',
  clients: [{ id: 1, name: KITCHEN.name }], types: { payroll_intake: 'Imported payroll' }, statuses: { recorded: 'Recorded' },
} };

const boardRow = { key: 'submission_period:1', company_id: 1, company_name: KITCHEN.name, is_demo: false, source: 'submission_period', pay_period_id: null, pay_period_status: null,
  correction_run: false, submission_period_id: 1, submission_status: 'open', start_date: '2026-12-13', end_date: '2026-12-26', period_label: 'Dec 13 – Dec 26, 2026', files_open: true,
  files_due_on: '2026-12-24', approval_due_on: '2026-12-29', pay_date: '2026-12-31', files_due_overridden: false, approval_due_overridden: false, warnings: [], stage: 'awaiting_files',
  next_owner: 'client', portal_files_enabled: true, staff_contact: null, overdue: true, tax_deposits: { active: false }, fulfillment: null,
  blockers: [{ kind: 'files_overdue', label: 'Payroll files are overdue', severity: 'danger', overdue: true, due_on: '2026-12-24' }],
  links: { primary: '/companies/1/payroll-submissions/1', pay_period: null, submission_period: '/companies/1/payroll-submissions/1' } };
const INBOX: Bodies = {
  '/admin/client_inbox': { data: [], meta: { next_cursor: null, per_page: 25 } },
  '/admin/client_inbox/counts': { data: { unread_count: 0, waiting_count: 0, unread_messages: 0, unread_documents: 0, pending_changes: 0, waiting_payroll: 0,
    waiting_file_requests: 0, w4_forms_waiting: 1 }, w4_forms_waiting_by_company: [{ company_id: 2, company_name: CAFE.name, count: 1 }] },
  '/admin/client_inbox/run_board': { enabled: true, data: [boardRow],
    summary: { total_active_runs: 1, overdue_count: 1, awaiting_files_count: 1, awaiting_files_now_count: 1, awaiting_files_later_count: 0, changes_requested_count: 0,
      draft_count: 0, awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 1, blocked_count: 0, unassigned_count: 1 },
    meta: { as_of: '2026-12-29', enabled_company_count: 1, live_company_count: 2, demo_run_count: 0 } },
};

const DEMO: Bodies = { '/admin/demo_access': { data: { companies: [] } } };

const setting = (key: string, label: string, type: string, allowed: unknown, platform_default: unknown) => ({ key, label, type, allowed, platform_default });
const meter = (count: number, limit: number) => ({ count, limit, unlimited: false, over_limit: false });
const FIRM: Bodies = {
  '/admin/organizations/1/config_defaults': { organization_id: 1, organization_name: 'Example Firm', as_of: '2026-12-29', current_version: null, effective: null, scheduled: [], history: [],
    inheriting_company_count: 2, catalog: { version: 1, provenance_labels: [], options: [
      { key: 'tips.default', keys: ['tips.default'], owning_module: 'core.payroll', pay_calc: true, validation: '', help_text: 'How imported tips default for clients that inherit it.',
        settings: [setting('tips.default', 'Default tip treatment', 'enum', ['paid_in_check', 'already_paid_out'], 'paid_in_check')] },
      { key: 'employee_portal.former_access_years', keys: ['employee_portal.former_access_years'], owning_module: 'company.portals_and_hr', pay_calc: false, validation: '',
        help_text: 'How many years former employees keep employee app access.',
        settings: [setting('employee_portal.former_access_years', 'Former employee access (years)', 'integer', { min: 1, max: 10 }, 2)] },
    ] } },
  '/admin/organizations/1/support_contact': { organization_id: 1, organization_name: 'Example Firm', support_phone: '671-555-0100', support_email: 'help@example.test' },
  '/admin/platform/catalog': { modules: { version: 1, modules: [], switches: [] }, plans: { version: 1, plans: [], default_plan_key: 'base', company_addons: [], organization_addons: [] },
    enforcement_modes: ['advisory', 'enforced'], payer_types: ['firm', 'client'], organization_limit_keys: [], company_limit_keys: [] },
  '/admin/organizations/1/module_switches': { organization_id: 1, organization_name: 'Example Firm', enforcement_mode: 'advisory', module_switches: [] },
  '/admin/organizations/1/entitlements': { organization_id: 1, organization_name: 'Example Firm', legacy: false, version: 1, effective_on: '2026-12-01', enforcement_mode: 'advisory',
    enabled_module_keys: [], module_keys: [], implied_module_keys: [], seasonal_seats_active_until: null,
    limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 0, custom_domain_limit: 1 },
    capacity: { live_payroll_clients: meter(2, 5), staff_seats: { ...meter(2, 5), regular_limit: 5, seasonal_limit: 0, seasonal_seats_active_until: null,
      seasonal_boost_active: false, capacity: 5 }, custom_domain_limit: 1 },
    companies: [KITCHEN, CAFE].map(({ id, name }) => ({ id, name, demo: false, practice_copy: false, active: true, legacy: false, plan_key: 'base', plan_label: 'Payroll',
      addon_module_keys: [], payer_type: 'client', enforcement_mode: 'advisory', effective_on: '2026-12-01' })) },
};

const passed = (key: string, name: string) => ({ key, name, status: 'passed', detail: null });
const appRow = (key: string, label: string, description: string, feature: boolean) => ({ key, label, description, on: false, open_today: false, feature, blocked_by: ['mfa'] });
const APP_SWITCH: Bodies = { '/admin/employee_app_switch': { data: {
  company: { id: 1, name: KITCHEN.name, demo: false, live: true, subdomain_slug: 'harbor-finch' },
  switches: [appRow('employee_portal_enabled', 'Employee app', 'Employees can sign up and sign in.', false),
    appRow('employee_portal.features.stubs', 'Pay stubs', 'Employees can see their pay stubs.', true)],
  stays_off: [{ key: 'employee_portal.features.bank_requests', label: 'Bank account changes', description: 'Stays off.' }],
  readiness: { checked_at: '2026-12-28T01:00:00Z', checks: [passed('company', 'This is a live client or a demo company'),
    { key: 'mfa', name: 'Two-step sign-in is required', status: 'failed', detail: 'Two-step sign-in is off.' }],
  counsel_checks: { terms: passed('terms', 'Employee App Terms'), consent: passed('consent', 'Electronic delivery consent') }, switch_checks: {},
  observed: { reported: true, fresh: true, verified: true, observed_at: '2026-12-28T00:59:00Z', revision: 'abc', rls_guard_mode: 'raise', rls_runtime_role_verified: true,
    rls_kill_switch_bypass: false, dependencies_healthy: true, answered_health_check: true, health_check_configured: true },
  database: { phase: 'enforced', enforced: true, kill_switch_bypass: false, enforced_tables: 120, protected_tables: 120 }, early_access: null },
  early_access: { name: 'Demo early access', can_set: false, max_days: 30, max_companies: 2, demo_companies: [], windows: [] },
} } };

const REMINDERS: Bodies = {
  '/admin/payroll_reminder_config': { payroll_reminder_config: { id: 1, enabled: true, recipients: ['payroll@example.test'], days_before_due: 3, send_overdue_alerts: true,
    firm_ops_enabled: true, created_at: null, updated_at: null } },
  '/admin/payroll_reminder_config/logs': { logs: [] },
};

const CLIENTS: Bodies = { '/admin/companies': { companies: [KITCHEN, CAFE, PRACTICE], meta: { current_page: 1, total_pages: 1, total_count: 3 } } };

const person = (id: number, first_name: string, last_name: string, over: Record<string, unknown> = {}) => ({ id, company_id: 1, first_name, last_name, full_name: `${first_name} ${last_name}`,
  employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly', filing_status: 'single', hire_date: '2026-01-05', created_at: '2026-01-05T00:00:00Z',
  updated_at: '2026-01-05T00:00:00Z', ...over });
const PEOPLE: Bodies = { '/admin/employees': { data: [person(7, 'Jordan', 'Sample'), person(8, 'Casey', 'Example'), person(9, 'Riley', 'Placeholder', { employment_type: 'salary', pay_rate: 40000 })],
  meta: { current_page: 1, total_pages: 1, total_count: 3 } } };

const invoice = (id: number, number: string, recipient: string, status: string, balance: number) => ({ id, organization_id: 1, invoice_recipient_id: id, invoice_billing_profile_id: 2,
  recipient_name: recipient, billing_profile_name: 'Example Firm', invoice_number: number, invoice_date: '2026-11-30', due_date: '2026-12-15', currency: 'USD', origin: 'native',
  discount_type: 'none', discount_value: 0, subtotal_amount: 300, discount_amount: 0, total_amount: 300, amount_paid: 300 - balance, credit_total: 0, balance_due: balance, status,
  base_status: status, archived: false, payment_terms: 'Net 15', line_item_count: 1, has_artifact: true, created_at: '2026-11-30T00:00:00Z', updated_at: '2026-11-30T00:00:00Z',
  artifacts: [], payments: [], credit_notes: [], events: [], deliveries: [] });
const INVOICES: Bodies = {
  '/admin/finance_books': { effective_finance_book_id: 1, finance_books: [{ id: 1, organization_id: 1, company_id: null, name: 'Example Firm', legal_name: 'Example Firm', kind: 'organization', is_default: true, active: true }] },
  '/admin/invoices': { invoices: [invoice(7, '01001', KITCHEN.name, 'overdue', 300), invoice(8, '01002', CAFE.name, 'paid', 0)] },
  '/admin/invoice_recipients': { invoice_recipients: [] },
  '/admin/invoice_billing_profiles': { invoice_billing_profiles: [{ id: 2, organization_id: 1, name: 'Example Firm', active: true, is_default: true, numbering_style: 'continuing',
    next_invoice_number: 1003, invoice_number_width: 5, next_invoice_number_preview: '01003', service_catalog: [] }] },
  '/admin/invoice_recurrences': { invoice_recurrences: [] },
  '/admin/invoice_send_schedules': { invoice_send_schedules: [] },
  '/admin/invoice_receivables': { as_of: '2026-12-29', totals: { billed_service_fees: 600, outstanding: 300, overdue: 300, paid: 300, credits: 0, draft_count: 0, open_count: 1, overdue_count: 1 },
    aging: { current: 0, days_1_30: 300, days_31_60: 0, days_61_90: 0, days_91_plus: 0 },
    by_recipient: [{ recipient_id: 7, recipient_name: KITCHEN.name, invoice_count: 1, outstanding: 300, oldest_due_date: '2026-12-15' }] },
};

const login = (id: number, name: string, role: string) => ({ id, name, email: `${name.toLowerCase().replace(' ', '.')}@example.test`, role, active: true, invitation_pending: false,
  can_reset_two_step: true, can_recover_clerk_invitation: false, assigned_company_ids: [1], assigned_companies: [{ id: 1, name: KITCHEN.name }],
  last_active_at: '2026-12-28T05:00:00Z', created_at: '2026-01-01', updated_at: '2026-01-01' });
const USERS: Bodies = { '/admin/users': { data: [login(11, 'Morgan Test', 'accountant'), login(12, 'Quinn Fixture', 'manager')] } };

const payday = (id: number, pay_date: string, period: string, gross: number, net: number) => ({ key: `native:${id}`, record_type: 'native', payroll_item_id: id, pay_period_id: id,
  historical_pay_period_id: null, pay_date, period_description: period, scheduled_hours: 80, hours_worked: 80, total_hours: 80, hours_basis: 'saved_payroll_item', overtime_hours: 2,
  holiday_hours: 0, pto_hours: 0, reported_tips: 0, tips_paid_out: 0, bonus: 0, gross_pay: gross, withholding_tax: 200, social_security_tax: 100, medicare_tax: 100,
  total_deductions: gross - net, net_pay: net, check_number: `${8000 + id}`, payment_delivery_method: 'paper_check', payment_method_label: 'Paper check',
  payment_evidence: { status: 'issued', label: 'Issued', effective_on: pay_date }, source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
  status: 'committed', earnings: [], deductions: [] });
const HISTORY: Bodies = {
  '/admin/employees/7': { data: person(7, 'Jordan', 'Sample') },
  '/admin/employees/7/notes': { data: [], meta: { total_count: 0, returned_count: 0, truncated: false } },
  '/admin/reports/employee_pay_history': { report: { period: { year: 2026 }, employee: { id: 7, name: 'Jordan Sample', employment_type: 'hourly', pay_rate: 15 },
    history: [payday(22, '2026-12-18', 'Nov 29 – Dec 12, 2026', 12000, 10000), payday(21, '2026-12-04', 'Nov 15 – Nov 28, 2026', 12000, 10000)],
    ytd: {}, summary: {}, source_summary: {}, payroll_fields: { included: [], omitted: [] } } },
};

interface Screen {
  name: string;
  path: string;
  bodies: Bodies;
  /** Opens the part of the page that changed, before the picture. */
  open?: (page: Page) => Promise<void>;
  /** What someone must be able to see or do here. */
  check: (page: Page, width: number) => Promise<void>;
}

const seen = (page: Page, text: string | RegExp) => page.getByText(text).filter({ visible: true }).first();
const button = (page: Page, name: string | RegExp) => page.getByRole('button', { name }).filter({ visible: true }).first();
const openRecords = async (page: Page) => {
  await button(page, 'Show Print and file').click();
  const records = page.getByText('Keep for your records').filter({ visible: true }).first();
  await records.scrollIntoViewIfNeeded();
  await records.click();
};

const SCREENS: Screen[] = [
  { name: 'whos-working', path: '/companies/1/timekeeping-team', bodies: TIME, check: async (page) => {
    await expect(page.getByText(/Started yesterday at 1:00 PM\. May have forgotten to clock out\./)).toBeVisible();
    await expect(button(page, 'Fix clock-out for Jordan Sample')).toBeVisible();
    await expect(page.getByText(/Ask Morgan Test to fix it\./)).toBeVisible();
    await expect(page.getByRole('button', { name: 'Fix clock-out for Riley Placeholder' })).toHaveCount(0);
  } },
  { name: 'fix-clock-out', path: '/companies/1/timekeeping-team', bodies: TIME, open: async (page) => {
    await page.getByRole('listitem').filter({ hasText: 'Jordan Sample' }).first().getByRole('button', { name: /^(Fix clock-out|Clock out)/ }).click();
    await expect(page.getByRole('dialog')).toBeVisible();
  }, check: async (page) => {
    // Now is the wrong time for someone who left yesterday, so the time starts empty.
    await expect(page.getByRole('dialog')).toContainText('yesterday 1:00 PM');
    await expect(page.getByRole('dialog').getByLabel('Stopped (Guam time)')).toHaveValue('');
  } },
  { name: 'review-shifts', path: '/companies/1/timekeeping-review', bodies: TIME, check: async (page) => {
    await expect(button(page, 'Fix clock-out for Jordan Sample')).toBeVisible();
    await expect(seen(page, /Ask Morgan Test to fix it\./)).toBeVisible();
  } },
  { name: 'today', path: '/companies/1/timekeeping-today', bodies: TIME, check: async (page) => {
    await expect(button(page, 'Fix clock-out for Jordan Sample')).toBeVisible();
    await expect(page.getByText('Ask Morgan Test to fix it.')).toBeVisible();
  } },
  { name: 'pay-stub-request', path: '/companies/1/timekeeping-pay-stubs', bodies: STUBS, open: async (page) => {
    await button(page, 'Send Jordan Sample a pay stub').click();
    await expect(page.getByRole('dialog').getByText('Paid Dec 18, 2026')).toBeVisible();
  }, check: async (page) => {
    await expect(page.getByRole('dialog').getByRole('list', { name: 'Pay stubs' }).getByRole('listitem').first()).toContainText('Asked for: latest pay stub');
  } },
  { name: 'year-end-people', path: '/companies/1/year-end?year=2026&step=people', bodies: YEAR_END, check: async (page) => {
    await expect(seen(page, /We checked for a valid SSN or tax ID and a full address, and a W-9 for contractors\./)).toBeVisible();
    await expect(seen(page, /We didn’t check this person’s number and address/)).toBeVisible();
  } },
  { name: 'year-end-records', path: '/companies/1/year-end?year=2026&step=print_and_file', bodies: YEAR_END, open: openRecords, check: async (page) => {
    await expect(seen(page, '1 needs firm details')).toBeVisible();
    await expect(seen(page, /Missing firm details: contact name, street address\./)).toBeVisible();
  } },
  { name: 'paychecks', path: '/companies/1/pay-runs/2/checks', bodies: PAY_RUN, check: async (page) => {
    await expect(button(page, 'More for Jordan Sample')).toBeVisible();
  } },
  { name: 'check-printer', path: '/check-settings', bodies: CHECK_SETTINGS, check: async (page) => {
    await expect(seen(page, /^Bottom-of-page check\. /)).toBeVisible();
  } },
  { name: 'pay-schedule', path: '/pay-schedule-settings', bodies: PAY_SCHEDULE, check: async (page) => {
    await expect(seen(page, /Dec 31/)).toBeVisible();
  } },
  { name: 'rules-skipped', path: '/reports/overrides', bodies: OVERRIDES, check: async (page) => {
    await expect(seen(page, 'Allowed by Morgan Test')).toBeVisible();
    await expect(seen(page, 'Who allowed it wasn’t recorded')).toBeVisible();
  } },
  { name: 'inbox', path: '/app/client-inbox', bodies: INBOX, check: async (page) => {
    await expect(button(page, '1 payroll run is late')).toBeVisible();
  } },
  { name: 'demo-access', path: '/settings/demo-access', bodies: DEMO, check: async (page) => {
    await expect(page.getByRole('link', { name: 'Ask for a demo company' })).toBeVisible();
  } },
  { name: 'firm-settings', path: '/settings/organization-package', bodies: FIRM, check: async (page) => {
    await expect(page.getByRole('tab', { name: 'Firm defaults' })).toHaveAttribute('aria-selected', 'true');
  } },
  { name: 'firm-plan', path: '/settings/organization-package?tab=package', bodies: FIRM, check: async (page, width) => {
    await expect(page.getByRole('link', { name: KITCHEN.name }).filter({ visible: true }).first()).toBeVisible();
    await expect(page.getByRole('table')).toHaveCount(width < 640 ? 0 : 1);
  } },
  { name: 'fix-a-pay', path: '/companies/1/pay-runs/2/work', bodies: PAY_RUN, open: async (page) => {
    const results = page.locator('#payroll-results > summary');
    await expect(results).toBeVisible();
    if (!(await results.evaluate((el) => (el.parentElement as HTMLDetailsElement).open))) await results.press('Enter');
    await results.evaluate((el) => el.scrollIntoView({ block: 'start' }));
  }, check: async (page) => {
    await expect(button(page, 'Correct Jordan Sample’s pay')).toBeVisible();
  } },
  { name: 'employee-app-switch', path: '/companies/1/employee-app/switch', bodies: APP_SWITCH, check: async (page) => {
    await expect(page.getByRole('link', { name: 'Ask Shimizu Technology to finish this' })).toBeVisible();
  } },
  { name: 'reminders', path: '/payroll-reminders', bodies: REMINDERS, check: async (page) => {
    await expect(button(page, 'Save reminders')).toBeVisible();
    await expect(seen(page, 'Everything is saved.')).toBeVisible();
    const typed = page.getByRole('textbox', { name: 'Reminder recipient email' });
    await typed.fill('office@');
    await expect(seen(page, 'The email address you typed isn’t saved yet. Save reminders adds it.')).toBeVisible();
    await typed.fill('');
    await expect(seen(page, 'Everything is saved.')).toBeVisible();
  } },
  { name: 'client-list', path: '/settings/clients', bodies: CLIENTS, check: async (page) => {
    await expect(seen(page, /^Your clients$/)).toBeVisible();
    await expect(seen(page, /^Practice clients$/)).toBeVisible();
    await expect(button(page, `Open ${KITCHEN.name}`)).toBeVisible();
  } },
  { name: 'employee-list', path: '/companies/1/employees', bodies: PEOPLE, check: async (page) => {
    await expect(page.getByRole('link', { name: /Add Employee/i }).or(page.getByRole('button', { name: /Add Employee/i })).filter({ visible: true }).first()).toBeInViewport();
    await expect(page.getByRole('button', { name: 'Riley Placeholder' }).filter({ visible: true }).first()).toBeInViewport();
  } },
  { name: 'invoices', path: '/tools/invoices', bodies: INVOICES, check: async (page) => {
    await expect(page.getByText(/^New invoice$/).filter({ visible: true })).toHaveCount(1);
    await expect(seen(page, /01001/)).toBeVisible();
    await button(page, 'More for invoices').click();
    await page.getByRole('menuitem', { name: 'Add financial book' }).click();
    await expect(page.getByRole('dialog', { name: 'Add financial book' }).getByRole('button', { name: 'Create book' })).toBeVisible();
    await fits(page);
    await page.keyboard.press('Escape');
    await expect(page.getByRole('dialog')).toHaveCount(0);
  } },
  { name: 'users', path: '/settings/users', bodies: USERS, check: async (page) => {
    await expect(seen(page, 'Morgan Test')).toBeVisible();
    await expect(page.getByRole('button', { name: /^Delete/ }).filter({ visible: true })).toHaveCount(0);
  } },
  { name: 'pay-history', path: '/companies/1/employees/7/pay-history', bodies: HISTORY, check: async (page, width) => {
    const open = page.getByRole('link', { name: 'Open payroll item for Dec 18, 2026' }).filter({ visible: true });
    const net = page.getByText('$10,000.00').filter({ visible: true }).first();
    for (const part of [open, net]) {
      await expect(part).toBeVisible();
      // Inside the window and inside every box around it, so no digit is cut off.
      const cut = await part.evaluate((element) => {
        const box = element.getBoundingClientRect();
        for (let around = element.parentElement; around; around = around.parentElement) {
          if (!/(auto|scroll|hidden|clip)/.test(getComputedStyle(around).overflowX)) continue;
          const edge = around.getBoundingClientRect();
          if (box.left < edge.left - 1 || box.right > edge.right + 1) return true;
        }
        return box.right > window.innerWidth;
      });
      expect(cut, `cut off at ${width}px`).toBe(false);
    }
  } },
];

// Words only we use. "Practice clients" and "Your clients" are the ones people know.
const OUR_WORDS = /\b(production|pilot|workspace|review groups?|superseded)\b/i;

async function picture(page: Page, name: string, width: number): Promise<void> {
  if (!evidenceDir) return;
  await page.evaluate(() => document.fonts.ready);
  await page.evaluate(() => {
    const label = document.createElement('div');
    label.textContent = 'MADE-UP DATA';
    label.style.cssText = 'position:fixed;top:2px;left:50%;transform:translateX(-50%);z-index:99999;pointer-events:none;padding:1px 8px;border-radius:4px;background:#1f2937;color:#fff;font:600 9px system-ui';
    document.body.append(label);
  });
  await page.screenshot({ path: `${evidenceDir}/${before ? 'before' : 'after'}-${width}-${name}.png`, animations: 'disabled' });
}

async function fits(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

test.use({ timezoneId: 'Pacific/Guam', colorScheme: 'light' });

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 800 }]) {
  const { width } = viewport;
  for (const screen of SCREENS) {
    test(`${screen.name} shows what to do next and fits ${width}px`, async ({ page }) => {
      await page.setViewportSize(viewport);
      await mockStaff(page, screen.bodies);
      await page.goto(screen.path);
      await expect(page.getByRole('heading', { level: 1 }).first()).toBeVisible();
      await page.waitForLoadState('networkidle');
      await screen.open?.(page);
      if (!before) {
        await screen.check(page, width);
        await fits(page);
        expect((await page.locator('main').first().innerText()).match(OUR_WORDS)?.[0] ?? null).toBeNull();
      }
      await picture(page, screen.name, width);
    });
  }

  test(`a worker with no client list is sent to the time clock at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await page.clock.setFixedTime(NOW);
    await signIn(page);
    await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
    await page.route('**/api/v1/employee/work_lines', (route) => json(route, { enabled: false, local_date: '2026-12-29',
      limits: { earliest_work_date: '2026-11-28', latest_work_date: '2026-12-29', max_lines: 30 }, rules: null, choices: null, suggestions: null, sessions: [], day_logs: [] }));
    await page.goto(`${employeeBaseUrl}/clock/work?${tenantQuery}`);
    await expect(page.getByRole('heading', { level: 1 }).first()).toBeVisible();
    await page.waitForLoadState('networkidle');
    if (!before) {
      await expect(page.getByText('Nothing to add here yet')).toBeVisible();
      await expect(page.getByRole('link', { name: 'Go to Time clock' })).toHaveAttribute('href', /\/clock/);
      await fits(page);
    }
    await picture(page, 'work-by-client', width);
  });
}

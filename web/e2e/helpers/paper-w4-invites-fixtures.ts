import type { Page, Route } from '@playwright/test';

// Mocked API for the paper W-4 and row invite walkthroughs. Fictional people and
// companies only. Staff edit screens get a 900- number (never a real SSN, kept out of
// every screenshot); client screens get the last four only.
export const companyId = 97;
export const firmName = 'Tasa Bookkeeping';

const editions = [{ year: 2026, available_on: '2026-01-01', exempt_renewal_deadline: '2027-02-16', step3_child_amount: 2200,
  source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf' }];

export type Role = 'staff' | 'client' | 'viewer';

export interface FixtureOptions {
  role: Role;
  /** hr.w4_digital, as the company reports it (never turned on by the test). */
  digital?: boolean;
  lifecycle?: 'approval_first' | 'client_managed';
  /** Every worker's W-4 is a 2019 form (numbered lines, no Steps). */
  legacy?: boolean;
  /** A group of invites is already going out when the page opens; it ends at the first check. */
  runningGroup?: boolean;
  /** The company can't be written to (a closed copy, or no write access). */
  readOnly?: boolean;
}

export interface Calls {
  updates: { path: string; body: Record<string, unknown> }[];
  invites: { path: string; body: Record<string, unknown> }[];
  groupPolls: number;
}

export const people = [
  { id: 1, first: 'Avery', last: 'Synthetic' },
  { id: 2, first: 'Blake', last: 'Synthetic' },
  { id: 3, first: 'Casey', last: 'Synthetic' },
];

function worker(id: number, staff: boolean, { digital = true, legacy = false }: { digital?: boolean; legacy?: boolean } = {}) {
  const person = people.find((item) => item.id === id) ?? people[0];
  const year = legacy ? 2019 : 2026;
  const election = {
    id: 900 + id, source: 'paper', effective_on: legacy ? '2019-03-01' : '2026-01-02', w4_form_version: year, filing_status: legacy ? 'married' : 'single', allowances: legacy ? 2 : 0,
    withholding_exempt: false, exempt_tax_year: null, nonresident_alien: false, w4_step2_multiple_jobs: false,
    w4_dependent_credit: 0, w4_step4a_other_income: 0, w4_step4b_deductions: 0, additional_withholding: 0,
    w4_signed_on: '2025-12-29', received_on: '2025-12-30', w4_source_reference: 'Client office: HR binder A',
  };
  return {
    id, company_id: companyId, first_name: person.first, last_name: person.last, employment_type: 'hourly', status: 'active',
    pay_frequency: 'biweekly', pay_rate: 17.5, hire_date: legacy ? '2019-03-01' : '2025-01-06', filing_status: legacy ? 'married' : 'single', allowances: legacy ? 2 : 0,
    additional_withholding: 0, w4_dependent_credit: 0, w4_step2_multiple_jobs: false, w4_step4a_other_income: 0,
    w4_step4b_deductions: 0, w4_form_version: year, w4_effective_on: election.effective_on, w4_signed_on: legacy ? '2019-02-25' : '2025-12-29',
    w4_source_reference: 'Client office: HR binder A', ssn: staff ? '900-00-0000' : null, ssn_last_four: '0000', email: `${person.first.toLowerCase()}@example.test`,
    address_line1: '100 Example Lane', city: 'Hagatna', state: 'GU', zip: '96910', department: { id: 3, name: 'Kitchen' },
    w4_digital_enabled: digital, w4_editions: editions, current_w4_election: election, w4_elections: [election],
    intake_readiness: { profile_incomplete: false, missing_fields: [], exception: null },
    default_payroll_adjustments: [], default_custom_earnings: [], wage_rates: [], deductions: [],
    payment_delivery_method: 'paper_check', contact_revision: 'rev-1',
    created_at: '2025-01-06T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  };
}

const timing = {
  first_w4: false, fixed_effective_on: false, predictable: true, received_on: '2026-12-19', signed_on: '2026-12-18', due_on: '2027-01-18',
  apply_by: { pay_date: '2027-01-22', effective_on: '2027-01-04', recalculation_needed: false, all_open_drafts: true,
    runs: [{ id: null, start_date: '2027-01-04', end_date: '2027-01-17', pay_date: '2027-01-22', status: 'predicted', run_purpose: 'regular', predicted: true }] },
  default_effective_on: '2026-12-21',
  targets: [{ pay_date: '2027-01-08', effective_on: '2026-12-21', recalculation_needed: false, all_open_drafts: true,
    runs: [{ id: 102, start_date: '2026-12-21', end_date: '2027-01-03', pay_date: '2027-01-08', status: 'draft', run_purpose: 'regular', predicted: false }] }],
  conflict: null, editions,
  original_holders: [{ value: 'client_office', label: 'Client office' }, { value: 'cornerstone_file', label: 'Cornerstone file' }],
};

const base = {
  form: 'w4', due_on: null, request_line: null, has_email: true, masked_email: 'a••••@example.test', app_state: 'not_invited',
  no_email: false, never_received: false, redo_needed: false, send_block: null, open_request_on: null, awaiting_worker: false,
  review_id: null, default_selected: false, wording: 'optional_update', search: null,
};
const trackerRows = [
  { ...base, employee_id: 1, name: 'Avery Synthetic', status: 'missing', status_label: 'Missing', wording: 'please_complete',
    next_action: 'Send W-4 invite, print a code, sign in person, or upload paper', never_received: true },
  { ...base, employee_id: 2, name: 'Blake Synthetic', status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper',
    next_action: 'Upload the paper, or mark Searched, not found',
    search: { id: 5, reason: 'Office files and the old payroll box', recorded_at: '2026-12-18T01:00:00Z', recorded_by: 'Sample Manager' } },
  { ...base, employee_id: 3, name: 'Casey Synthetic', status: 'paper_on_file', status_label: 'Paper on file', review_id: 41,
    request_line: 'Signed, ready to review', send_block: 'Signed, ready to review', next_action: 'Review the signed W-4' },
  // Requests out: one whose emailed W-4 link bounced (still counted as open), one waiting in an app they haven't
  // signed up for yet, and one still going out.
  { ...base, employee_id: 7, name: 'Devon Synthetic', status: 'missing', status_label: 'Missing', wording: 'please_complete',
    awaiting_worker: true, w4_turn: 'not_delivered', request_line: 'Bounced', open_request_on: '2026-12-19',
    next_action: 'Waiting on them. Send again if they need a new link; the old one stops working.' },
  { ...base, employee_id: 8, name: 'Emery Synthetic', status: 'missing', status_label: 'Missing', wording: 'please_complete', app_state: 'invited',
    awaiting_worker: true, w4_turn: 'app_not_signed_up', request_line: 'Sent Dec 19', open_request_on: '2026-12-19',
    next_action: 'Waiting on them. Send again if they need a new link; the old one stops working.' },
  { ...base, employee_id: 9, name: 'Finley Synthetic', status: 'missing', status_label: 'Missing', wording: 'please_complete',
    awaiting_worker: true, w4_turn: 'sending', request_line: 'Sending…', open_request_on: '2026-12-21',
    next_action: 'Waiting on them. Send again if they need a new link; the old one stops working.' },
];

const rolloutPerson = (id: number, name: string, state: string, overrides: Record<string, unknown> = {}) => ({
  id, name, email: `${name.split(' ')[0].toLowerCase()}@example.test`, contact_revision: 'rev-1', state, access_id: null,
  email_problem: null, email_review_required: false, invite_expires_at: null, invite_expired: false, invite_delivery: null,
  reset_pending: false, can_invite: state === 'not_invited', can_resend: false, needs_attention: false, own_record: false, ...overrides,
});

const appStatusRow = (id: number, name: string, status: string, label: string) => ({
  id, name, department: null, role: null,
  account: { status, label, signed_up: status === 'active', invite_sent_at: null, signed_up_at: null, last_opened_at: null },
  terms: { version: null, accepted_at: null, current: false },
  pay_statements: { answer: 'not_answered', answered_at: null }, w2gu: { answer: 'not_answered', answered_at: null },
});

function json(route: Route, body: unknown, status = 200) {
  return route.fulfill({ status, json: body });
}

export async function mockPaperW4App(page: Page, {
  role, digital = true, lifecycle = 'approval_first', legacy = false, runningGroup = false, readOnly = false,
}: FixtureOptions): Promise<Calls> {
  const calls: Calls = { updates: [], invites: [], groupPolls: 0 };
  const audience = role === 'staff' ? 'admin' : 'client';
  const company = {
    id: companyId, name: 'Harbor Synthetic Co', active: true, payroll_environment: 'live', pay_frequency: 'biweekly',
    organization_id: 1, organization_name: firmName, workspace_can_write: !readOnly, w4_digital_enabled: digital, w4_editions: editions,
    employee_lifecycle_mode: lifecycle, client_view_only: role === 'viewer', client_capabilities: ['manage_client_configuration'],
  };
  const user = role === 'staff'
    ? { id: 1, role: 'manager', name: 'Staff Sample', email: 'staff@example.test', company_id: companyId, home_company_id: companyId,
      assigned_company_ids: [companyId], organization_id: 1, organization_name: firmName,
      capabilities: ['payroll_operations', 'manage_client_configuration'] }
    : { id: 9, role: 'client', client_access_level: role === 'viewer' ? 'viewer' : 'manager', name: 'Sample Manager',
      email: 'manager@example.test', company_id: companyId, home_company_id: companyId, assigned_company_ids: [companyId],
      organization_id: 1, organization_name: firmName, capabilities: [] };

  let inviteDone = false;
  // The group already going out when the page opened (runningGroup), until its first check.
  let earlierGroupRunning = runningGroup;
  const group = () => ({
    id: 70, operation: 'invite', state: inviteDone ? 'finished' : 'running', total: 1, done: inviteDone ? 1 : 0, sent: inviteDone ? 1 : 0,
    problems: 0, started_at: '2026-12-21T01:00:00Z', finished_at: inviteDone ? '2026-12-21T01:01:00Z' : null, started_by: user.name,
    results: inviteDone ? [{ id: 1, name: 'Avery Synthetic', outcome: 'sent' }] : [],
  });

  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace('/api/v1', '');
    const method = request.method();
    if (path === '/auth/me') return json(route, { user });
    if (path === '/companies') return json(route, { companies: [company], current_company_id: companyId, can_switch_company: false });
    if (path === '/cable_ticket') return route.fulfill({ status: 204 });

    const employeeMatch = path.match(new RegExp(`^/${audience}/employees/(\\d+)$`));
    if (employeeMatch) {
      const id = Number(employeeMatch[1]);
      if (method === 'PATCH' || method === 'PUT') {
        const body = request.postDataJSON() as Record<string, unknown>;
        calls.updates.push({ path, body });
        return json(route, role === 'staff'
          ? { data: worker(id, true, { digital, legacy }) }
          : { data: worker(id, false, { digital, legacy }), w4_request: { id: 300, status: 'pending', request_kind: 'w4' }, message: `Sent to ${firmName} to check.` });
      }
      return json(route, { data: worker(id, role === 'staff', { digital, legacy }) });
    }
    if (/\/employees\/\d+\/w4_paper_entry\/timing$/.test(path) || path.endsWith('/w4_paper_entry/timing')) return json(route, { data: timing });
    if (path === `/${audience}/forms_tracker/${companyId}`) {
      return json(route, { data: {
        company_id: companyId, rows: trackerRows,
        counts: { w4: trackerRows.length, w9: 0, missing: 4, no_email: 0, never_received: 1, never_received_searched: 0, redo_needed: 0,
          open_request: trackerRows.filter((row) => row.awaiting_worker).length, by_status: {} },
        setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: true, online_w4_open: true, w4_form_year: 2027,
        max_batch_size: 50, daily_remaining: 200,
        permissions: { view_only: role === 'viewer', can_send: role !== 'viewer', can_record_search: role !== 'viewer',
          can_change_setting: role === 'staff', can_print_codes: false, staff: role === 'staff', can_review_w4: role === 'staff', can_review_w9: role === 'staff' },
      } });
    }
    if (path === `/${audience}/employee_app_rollout/${companyId}/invite`) {
      calls.invites.push({ path, body: request.postDataJSON() as Record<string, unknown> });
      return json(route, { data: group() }, 202);
    }
    if (path === `/${audience}/employee_app_rollout/${companyId}/batches/60`) {
      calls.groupPolls += 1;
      earlierGroupRunning = false;
      return json(route, { data: { ...group(), id: 60, total: 4, state: 'finished', done: 4, sent: 4, results: [] } });
    }
    if (path === `/${audience}/employee_app_rollout/${companyId}/batches/70`) {
      calls.groupPolls += 1;
      inviteDone = true;
      return json(route, { data: group() });
    }
    if (path === `/${audience}/employee_app_rollout/${companyId}`) {
      const started = calls.invites.length > 0;
      return json(route, { data: {
        enabled: true, can_manage_invites: role !== 'viewer', can_print_codes: false, max_wave_size: 25, max_batch_size: 5000,
        counts: { ready_to_invite: started ? 1 : 2, needs_info: 0, invited: started ? 2 : 1, active: 1, needs_contact_details: 1, locked: 0, former: 1 },
        candidates: [], todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }, lock_alert: null,
        people: [
          rolloutPerson(1, 'Avery Synthetic', started ? 'invited' : 'not_invited'),
          rolloutPerson(2, 'Blake Synthetic', 'not_invited'),
          rolloutPerson(3, 'Casey Synthetic', 'invited', { access_id: 5, can_resend: true, invite_delivery: 'email', invite_expires_at: '2027-01-04T00:00:00Z' }),
          rolloutPerson(4, 'Devon Synthetic', 'missing_email', { email: null, email_problem: 'missing', needs_attention: true }),
          rolloutPerson(5, 'Emery Synthetic', 'set_up'),
          rolloutPerson(6, 'Former Synthetic', 'turned_off'),
        ],
        invite_batch: started ? group() : earlierGroupRunning ? { ...group(), id: 60, total: 4, state: 'running' } : null,
      } });
    }
    if (path === `/${audience}/employee_app_status/${companyId}` || path.startsWith(`/${audience}/employee_app_status`)) {
      return json(route, { data: {
        enabled: true, delivery_consent_enabled: false, current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25',
        summary: { total: 3, signed_up: 1, opened: 1, not_signed_up: 2, signed_up_no_opens: 0, invite_expired: 0, terms_not_accepted: 0,
          no_paperless_answer: 0, kept_paper: 0 },
        departments: [], roles: [],
        employees: [appStatusRow(1, 'Avery Synthetic', 'not_invited', 'Not invited'), appStatusRow(3, 'Casey Synthetic', 'invited', 'Invited'),
          appStatusRow(5, 'Emery Synthetic', 'active', 'Signed up')],
      } });
    }
    if (/\/employees\/\d+\/withholding_letters$/.test(path)) return json(route, { data: { locked: false, letters: [] } });
    if (path.endsWith('/employee_intake_settings')) return json(route, { data: { enabled: false } });
    if (path.endsWith('/admin/payroll_fields')) return json(route, { payroll_fields: [] });
    if (path.endsWith('/payroll_fields')) return json(route, { employee_payroll_fields: [] });
    if (path.endsWith('/document_requirements')) {
      return json(route, { data: [], readiness: { total: 0, required: 0, satisfied: 0, ready_for_payroll: true } });
    }
    if (path.endsWith('/employee_pay_history')) return json(route, { report: { history: [], summary: {} } });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 }, pay_stubs: [], report: { history: [], summary: {} } });
  });
  return calls;
}

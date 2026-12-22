import { expect, test, type Page } from '@playwright/test';

// Forms walkthrough follow-ups (Dec 22): the "No W-4 ever received" card for new hires,
// a contractor's Time clock line, W-9 invite dates on the Guam day, the demo W-9 notice
// without its one-time link, and an Employees page load with W-9 requests off.
// Mocked API, fictional people only. Set E2E_SCREENSHOT_DIR to save the 390px and 1280px evidence.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 98;
const contractorId = 41;

const company = {
  id: companyId, name: 'Harbor Synthetic Co', active: true, payroll_environment: 'live', organization_id: 1,
  organization_name: 'Synthetic Payroll Partners', workspace_can_write: true, w9_digital_enabled: true, w4_digital_enabled: true,
  client_capabilities: ['manage_client_configuration', 'manage_client_administration'],
};

const base = {
  form: 'w4', due_on: null, request_line: null, has_email: true, masked_email: 'w••••@example.test', app_state: 'not_invited',
  no_email: false, redo_needed: false, send_block: null, open_request_on: null, awaiting_worker: false, review_id: null,
  default_selected: true, wording: 'please_complete', search: null, status: 'missing', status_label: 'Missing', never_received: true,
  next_action: 'Send W-4 invite, print a code, sign in person, or upload paper',
};
const trackerRows = [
  { ...base, employee_id: 1, name: 'Avery Synthetic' },
  { ...base, employee_id: 2, name: 'Blake Synthetic' },
];

const contractor = {
  id: contractorId, company_id: companyId, first_name: 'Contractor', middle_name: null, last_name: 'Synthetic',
  employment_type: 'contractor', tax_classification: '1099', contractor_type: 'individual', contractor_pay_type: 'flat_fee',
  status: 'active', pay_rate: 500, pay_frequency: 'biweekly', hire_date: '2026-12-14', email: 'contractor@example.test',
  phone: null, address_line1: null, city: null, state: 'GU', zip: null, contact_revision: 'rev-1', wage_rates: [], deductions: [],
  contact_details_status: { needs_contact_details: false, missing_fields: [] },
  configuration_review_items: [], configuration_review_resolutions: [], payment_delivery_method: 'paper_check',
  created_at: '2026-12-14T00:00:00Z', updated_at: '2026-12-14T00:00:00Z',
};

// Sent at 00:30 on Dec 22 in Guam, which is still Dec 21 in UTC.
const w9Overview = {
  employee_id: contractorId, w9_on_file: false, recipient_email_default: 'contractor@example.test', delivery_blocked: false,
  delivery_blocked_status: null, delivery_blocked_at: null, paper_uploads_enabled: false, can_invite: true, ceremony_gate_blocked: false,
  can_upload_paper: false, can_download_paper: false, paper_retention_notice: '', submissions: [],
  invites: [{
    id: 70, status: 'pending', masked_email: 'c***t@example.test', email_binding_confirmed_at: '2026-12-21T14:30:00Z',
    expires_at: '2027-01-04T14:30:00Z', completed_at: null, access_events_count: 0, revoke_reason: null, delivery_status: 'delivered',
    delivery_status_at: '2026-12-21T14:31:00Z', bounce_type: null, blocks_current_email: false, created_at: '2026-12-21T14:30:00Z',
  }],
};

async function mockApi(page: Page) {
  const seen = { permissions: 0, failed: [] as string[] };
  page.on('response', (response) => {
    if (response.status() >= 400 && response.url().includes('/api/v1/')) seen.failed.push(`${response.status()} ${new URL(response.url()).pathname}`);
  });
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname;
    const method = route.request().method();
    const respond = (json: unknown) => route.fulfill({ json });
    if (path.endsWith('/auth/me')) return respond({ user: {
      id: 1, role: 'manager', name: 'Staff Synthetic', email: 'staff@example.test', company_id: companyId, home_company_id: companyId,
      assigned_company_ids: [companyId], organization_id: 1,
      capabilities: ['payroll_operations', 'manage_client_configuration', 'manage_client_administration'],
    } });
    if (path.endsWith('/companies')) return respond({ companies: [company], current_company_id: companyId });
    if (path.endsWith(`/forms_tracker/${companyId}`)) return respond({ data: {
      company_id: companyId, rows: trackerRows,
      counts: { w4: 2, w9: 0, missing: 2, no_email: 0, never_received: 2, never_received_searched: 0, redo_needed: 0, open_request: 0, by_status: {} },
      setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: true, online_w4_open: true, w4_form_year: 2027,
      max_batch_size: 50, daily_remaining: 200,
      permissions: { view_only: false, can_send: true, can_record_search: true, can_change_setting: true, can_print_codes: true, staff: true,
        can_review_w4: true, can_review_w9: true },
    } });
    // W-9 requests (hr.form_requests) off: "not available", answered with 200.
    if (path.endsWith('/admin/onboarding_permissions')) {
      seen.permissions += 1;
      return respond({ data: { add_contractor: false, close_intake: false, cancel_request: false, request_w9_first: false,
        engage: false, quarantine: false }, available: false });
    }
    if (path === `/api/v1/admin/employees/${contractorId}`) return respond({ data: contractor });
    if (path === `/api/v1/admin/employees/${contractorId}/w9` && method === 'GET') return respond({ data: w9Overview });
    if (path === `/api/v1/admin/employees/${contractorId}/w9/invites` && method === 'POST') {
      return route.fulfill({ status: 201, json: { data: { ...w9Overview.invites[0], id: 71, masked_email: 'c***t@example.test',
        delivery_status: 'sent', demo: true } } });
    }
    if (path.endsWith(`/companies/${companyId}/module_switches`)) {
      return respond({ practice_copy: false, guam_today: '2026-12-22', modules: [{ key: 'timekeeping.phone_clock', on: true }] });
    }
    if (path.endsWith('/admin/timekeeping_kiosks')) return respond({
      company_id: companyId, module_open: true, sites: [], devices: [], settings: { identification_mode: 'pin_only', break_types: [] },
      workers: [{ employee_id: String(contractorId), full_name: 'Contractor Synthetic', status: 'active', credential: null,
        assigned_sites: [], employee_app_status: 'not_invited', employment_type: 'contractor', pay_type: 'flat_fee', pay_rate: '500' }],
      pin_only_limit: 100, pin_only_warning_at: 90, active_credential_count: 0,
    });
    if (path.endsWith('/admin/timekeeping_kiosk_pins')) return respond({
      scope: 'company', module_open: true, can_reset: true, identification_mode: 'pin_only', locked_count: 0,
      kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, review_groups_assigned: true,
      workers: [{ employee_id: String(contractorId), full_name: 'Contractor Synthetic', worker_code: '1101', locked_until: null,
        pin_self_set_pending: false, contractor: true }],
    });
    if (path.endsWith('/admin/timekeeping_assignments')) return respond({
      company_id: companyId, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 1,
      sites: [], review_groups: [], work_categories: [], schedules: [], workers: [],
    });
    if (path.endsWith('/cable_ticket')) return route.fulfill({ status: 204 });
    return respond({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 }, pay_stubs: [], report: { history: [], summary: {} } });
  });
  return seen;
}

async function shot(page: Page, name: string, width: number) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png` });
}

for (const width of [390, 1280]) {
  test.describe(`forms walkthrough follow-ups at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize({ width, height: 844 }); });

    test('the No W-4 ever received card says new hires just haven\'t turned one in', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/forms`);
      const heading = page.getByText('No W-4 ever received: 2');
      await expect(heading).toBeVisible();
      const card = heading.locator('..');
      await expect(card).toContainText("no W-4 on record yet, for example new hires who haven't turned one in");
      await expect(card).not.toContainText('no paper was found');
      await card.scrollIntoViewIfNeeded();
      await shot(page, '01-never-received-card', width);
    });

    test('a contractor\'s Time clock card points to setting the PIN, not an Employee app card', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/${contractorId}/overview`);
      const line = page.getByTestId('time-clock-app-readiness');
      await expect(line).toHaveText("Employee app: Not used. Contractors don't get the employee app, so set their PIN here.");
      await line.scrollIntoViewIfNeeded();
      await shot(page, '02-contractor-time-clock', width);

      // Contractors don't get the employee app, so there's no self-set choice.
      const choices = page.getByRole('group', { name: 'PIN choice' });
      await expect(choices.getByRole('radio')).toHaveCount(2);
      await expect(choices.getByLabel("I'll type one")).toBeChecked();
      await expect(choices.getByLabel('Generate one')).toBeVisible();
      await expect(page.getByLabel('Let them set it in the app')).toHaveCount(0);
      await page.getByRole('button', { name: 'Save PIN' }).scrollIntoViewIfNeeded();
      await shot(page, '05-contractor-pin-choices', width);
    });

    test('Time clocks → Workers offers a contractor no self-set PIN choice', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/timekeeping-kiosks?tab=workers`);
      await page.getByRole('button', { name: 'Assign PIN', exact: true }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByRole('radio')).toHaveCount(2);
      await expect(dialog.getByLabel("I'll type one")).toBeChecked();
      await expect(dialog.getByLabel('Generate one')).toBeVisible();
      await expect(dialog.getByLabel('Let them set it in the app')).toHaveCount(0);
      // Let the dialog (a sliding sheet on phones) finish opening so the screenshot shows it settled.
      // Finite animations only: a spinner elsewhere on the page loops forever.
      await page.evaluate(() => Promise.all(document.getAnimations()
        .filter((animation) => animation.effect?.getTiming().iterations !== Infinity)
        .map((animation) => animation.finished.catch(() => undefined))));
      await shot(page, '06-workers-panel-contractor-pin', width);
    });

    test('Time clock PINs offers a contractor no self-set PIN choice', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/timekeeping-kiosks?tab=workers`);
      await page.getByRole('button', { name: 'Give Contractor Synthetic a new PIN' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByRole('radio')).toHaveCount(2);
      await expect(dialog.getByLabel("I'll type one")).toBeChecked();
      await expect(dialog.getByLabel('Generate one')).toBeVisible();
      await expect(dialog.getByLabel('Let them set it in the app')).toHaveCount(0);
      // Finite animations only: a spinner elsewhere on the page loops forever.
      await page.evaluate(() => Promise.all(document.getAnimations()
        .filter((animation) => animation.effect?.getTiming().iterations !== Infinity)
        .map((animation) => animation.finished.catch(() => undefined))));
      await shot(page, '07-pin-help-contractor-pin', width);
    });

    test('W-9 invites show the Guam day, and a demo send shows no one-time link', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/${contractorId}/pay-setup`);
      const invite = page.getByText(/Sent Dec 22, 2026 · Expires Jan 5, 2027 · Updated Dec 22, 2026/);
      await expect(invite).toBeVisible();
      await expect(page.getByText(/Dec 21, 2026/)).toHaveCount(0);
      await invite.scrollIntoViewIfNeeded();
      await shot(page, '03-w9-invite-guam-date', width);

      await page.getByRole('checkbox', { name: /confirmed/i }).check();
      await page.getByRole('button', { name: 'Send digital W-9 request' }).click();
      const notice = page.getByText(/This is a demo company, so the email goes out only to addresses listed in Demo access/);
      await expect(notice).toBeVisible();
      await expect(notice).not.toContainText('Demo link');
      await expect(notice).not.toContainText('/w9#t=');
      await notice.scrollIntoViewIfNeeded();
      await shot(page, '04-w9-demo-notice', width);
    });

    test('the Employees page loads with no failing call while W-9 requests are off', async ({ page }) => {
      const seen = await mockApi(page);
      await page.goto(`/companies/${companyId}/employees`);
      await expect(page.getByRole('heading', { name: /Employees/ }).first()).toBeVisible();
      await expect.poll(() => seen.permissions).toBeGreaterThan(0);
      await expect(page.getByRole('button', { name: 'W-9 requested' })).toHaveCount(0);
      expect(seen.failed).toEqual([]);
    });
  });
}

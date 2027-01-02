import { expect, test, type Page, type Route } from '@playwright/test';

// Batch 6b, client portal, at 390 and 1280 px with every API call mocked and a
// made-up firm, restaurant and people: "nothing owed" on a sent payday, where
// to report someone left, Upload kept in view, Messages and Change requests
// linked both ways, the contact card's Edit contact, and the staff W-2s card.
//
// CAPTURE_EVIDENCE=1 writes screenshots to evidence/batch6-client-worker/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/batch6-client-worker';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';
const NOTHING_OWED = 'You don’t owe us anything for this payday.';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  employee_lifecycle_mode: 'approval_first', payroll_environment: 'live', test_workspace: false, practice_portal: false,
  workspace_can_write: true, workspace_write_permissions: null, employee_portal_enabled: true,
};

const sent = {
  ref: '10', id: 10, label: '', start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-02', opens_on: '2026-12-27',
  accepts_files: true, status: 'submitted', status_label: 'Sent to Tasa Bookkeeping', client_state: 'files_sent', client_payroll_status: 'preparing',
  open_for_files: true, current_revision: 1, last_submitted_at: '2026-12-28T01:00:00Z', status_changed_at: null, pay_date_expected: false,
  schedule_note: '', thread_id: 77, allowed_actions: ['submit', 'message'], drafts: [], history: [], standing_changes: [], file_requests: [],
  submissions: [{
    id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-12-28T01:00:00Z', submitted_by_name: 'Wren Example',
    acknowledged_at: null, acknowledged_by_name: null, no_changes: true, notes: null, changes_link_url: null, changes: [],
    documents: [{ role: 'revel_payroll', file_name: 'revel-dec-14-27.pdf', file_size: 2048, document: null }],
  }],
};

const worker = {
  id: 501, company_id: 97, first_name: 'Rowan', last_name: 'Fixture', employment_type: 'hourly', status: 'active',
  pay_rate: 15, pay_frequency: 'biweekly', payment_delivery_method: 'paper_check', department: { id: 3, name: 'Kitchen' },
  hire_date: '2026-01-05', termination_date: null, email: 'rowan@example.com', phone: '6715550120',
};

const request = {
  id: 31, status: 'pending', request_kind: 'update', employee_id: 501, employee_name: 'Rowan Fixture', requested_by_id: 41,
  requested_by_name: 'Wren Example', created_at: '2026-12-27T00:00:00Z', proposed_changes: { pay_rate: '16.00' }, original_values: { pay_rate: '15.00' },
};

async function mockClient(page: Page, { lastWord = 'client', viewer = false }: { lastWord?: 'client' | 'staff'; viewer?: boolean } = {}): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-29T02:00:00Z'));
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {}, pay_stubs: [] }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: viewer ? 'viewer' : 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: { enabled: false } }));
  await page.route('**/api/v1/client/firm_contact**', route => json(route, { firm_name: FIRM, company_name: company.name, support_phone: '(671) 555-0100', support_email: 'payroll@tasa.example' }));
  await page.route('**/api/v1/client/payroll_submission_periods', route => json(route, { data: [sent], meta: { derives_from_schedule: true } }));
  await page.route('**/api/v1/client/payroll_submission_periods/10', route => json(route, { data: sent }));
  await page.route(url => url.pathname === '/api/v1/client/pay_periods', route => json(route, { pay_periods: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 100 } }));
  await page.route('**/api/v1/client/employees/501', route => json(route, { data: {
    ...worker,
    people_requests: viewer ? undefined : { available: true, own_record: false, today: '2026-12-29', employee_lifecycle_mode: 'approval_first', waiting_request: null,
      main_rate: { label: 'Kitchen', other_rates: 0 }, not_started: false },
  } }));
  await page.route(url => url.pathname === '/api/v1/client/employees', route => json(route, {
    data: [{ id: 501, first_name: 'Rowan', last_name: 'Fixture', status: 'active' }], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 200 },
  }));
  await page.route(url => url.pathname === '/api/v1/client/employee_change_requests', route => json(route, {
    data: [request], meta: { current_page: 1, total_pages: 1, total_count: 1, profile_requests_enabled: false },
  }));
  await page.route('**/api/v1/client/employee_change_requests/31', route => json(route, { data: request }));
  await page.route('**/api/v1/client/portal_threads**', route => json(route, { data: [], meta: { has_more: false, total_count: 0 } }));
  // Registered after the list route, so it answers first for this thread.
  await page.route('**/api/v1/client/portal_threads/77', route => json(route, { data: {
    id: 77, company_id: 97, subject: 'Payroll Dec 14 – 27', status: 'open', unread: false, created_at: '2026-12-28T01:00:00Z', updated_at: '2026-12-28T02:00:00Z',
    latest_message: { id: 5, thread_id: 77, body: lastWord === 'staff' ? 'Did Rowan work Christmas Day?' : 'Thanks, got it.', author_audience: lastWord, author_name: lastWord === 'staff' ? 'Ana Staff' : 'Wren Example', created_at: '2026-12-28T02:00:00Z' },
    messages: [],
  } }));
}

for (const viewport of VIEWPORTS) {
  test.describe(`Client batch 6b at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light', reducedMotion: 'reduce' });

    test('a sent payday says nothing is owed, and stays quiet while a question from the firm waits', async ({ page }) => {
      await mockClient(page);
      await page.goto('/payroll-files/10');
      await expect(page.getByRole('heading', { name: 'What you sent', exact: true })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, 'payday-nothing-owed', viewport.width);
      if (!after) return;
      const status = page.getByRole('region', { name: 'Status' });
      await expect(status).toContainText(NOTHING_OWED);
      await noSidewaysScroll(page);

      await page.unrouteAll({ behavior: 'ignoreErrors' });
      await mockClient(page, { lastWord: 'staff' });
      await page.goto('/payroll-files/10');
      await expect(page.getByRole('heading', { name: 'What you sent', exact: true })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await expect(page.getByRole('region', { name: 'Status' })).not.toContainText(NOTHING_OWED);
      await shot(page, 'payday-question-waiting', viewport.width);
    });

    test('Change requests says where to report someone left and where message replies are, by keyboard too', async ({ page }) => {
      await mockClient(page);
      await page.goto('/change-requests');
      await expect(page.getByText('Request #31')).toBeVisible();
      await shot(page, 'change-requests-links', viewport.width);
      if (!after) return;
      await expect(page.getByText(/Someone left\?/)).toContainText(`Their page has the step to tell ${FIRM} their last day.`);
      await expect(page.getByText(/Asked .* something in a message\?/)).toContainText('Replies are in Messages.');
      await noSidewaysScroll(page);
      const messages = page.getByRole('main').getByRole('link', { name: 'Messages', exact: true });
      await messages.focus();
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/messages$/);
      await expect(page.getByText(/Asked for a change to an employee/)).toContainText('See where it stands in Change requests.');
      await shot(page, 'messages-link', viewport.width);
      await page.getByRole('main').getByRole('link', { name: 'Change requests', exact: true }).click();
      await expect(page).toHaveURL(/\/change-requests$/);
      await page.getByRole('main').getByRole('link', { name: 'Employees', exact: true }).click();
      await expect(page).toHaveURL(/\/employees$/);
    });

    test('a view-only login sees the Messages link but no Someone left step', async ({ page }) => {
      await mockClient(page, { viewer: true });
      await page.goto('/change-requests');
      await expect(page.getByText('Request #31')).toBeVisible();
      if (!after) return;
      await expect(page.getByText(/Someone left\?/)).toHaveCount(0);
      await expect(page.getByText(/Replies are in Messages/)).toBeVisible();
      await page.goto('/payroll-files/10');
      await page.waitForLoadState('networkidle');
      await expect(page.getByRole('region', { name: 'Status' })).toContainText(NOTHING_OWED);
    });

    test('Documents keeps Upload in view once a file is picked', async ({ page }) => {
      await mockClient(page);
      await page.goto('/documents');
      await expect(page.getByRole('heading', { name: after ? `Send a file to ${FIRM}` : 'Upload document' })).toBeVisible();
      await page.locator('input[type="file"]').setInputFiles({ name: 'signed-w4-rowan.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 sample') });
      await expect(page.getByText('signed-w4-rowan.pdf')).toBeVisible();
      const upload = page.getByRole('button', { name: /Upload document/ });
      // The page scrolls smoothly; wait for it to settle (main has no such scroll).
      if (after) await expect(upload).toBeInViewport({ ratio: 1 });
      else await page.waitForTimeout(800);
      await shot(page, 'documents-after-pick', viewport.width);
      if (!after) return;
      await noSidewaysScroll(page);
    });

    test('an employee page names what each Edit button edits', async ({ page }) => {
      await mockClient(page);
      await page.goto('/companies/97/employees/501/overview');
      await expect(page.getByRole('heading', { name: 'Contact' })).toBeVisible();
      await page.getByRole('heading', { name: 'Contact' }).scrollIntoViewIfNeeded();
      await shot(page, 'employee-edit-buttons', viewport.width);
      if (!after) return;
      await expect(page.getByRole('link', { name: 'Edit employee' })).toBeVisible();
      const contact = page.getByRole('button', { name: 'Edit contact for Rowan Fixture' });
      await expect(contact).toHaveText('Edit contact');
      await contact.focus();
      await page.keyboard.press('Enter');
      await expect(page.getByLabel('Email for Rowan Fixture')).toBeVisible();
    });

    test('Reports says W-2s come only for a year with W-2 employees', async ({ page }) => {
      await mockClient(page);
      await page.goto('/reports#staff-w2s');
      const card = page.locator('#staff-w2s');
      await expect(card.getByRole('heading', { name: 'Your staff’s W-2s' })).toBeVisible();
      await card.scrollIntoViewIfNeeded();
      await expect(page.getByRole('alert')).toHaveCount(0);
      await shot(page, 'reports-staff-w2s', viewport.width);
      if (!after) return;
      await expect(card).toContainText('W-2s are made only for a year when you had W-2 employees. Contractors get a 1099-NEC instead.');
      await noSidewaysScroll(page);
    });
  });
}

import { expect, test, type Page, type Route } from '@playwright/test';

// Piece 4b of the wave 6 retest at 390 and 1280 px, every API call mocked with
// a made-up firm and restaurant: typed work kept on an outside tap, send-by and
// approve-by days with the firm's tools off, search words, staff W-2s in
// Reports, and the reminder note on Notifications.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to evidence/p26b/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/p26b';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 3, total_employees: 3, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
  employee_portal_enabled: true,
};

const openPeriod = {
  label: '', accepts_files: true, status_changed_at: null, schedule_note: '', thread_id: null,
  allowed_actions: ['submit', 'message'], drafts: [], history: [], standing_changes: [], pay_date_expected: false, client_payroll_status: 'preparing',
  ref: '10', id: 10, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-02', opens_on: '2026-12-27',
  status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', open_for_files: true,
  current_revision: null, last_submitted_at: null, submissions: [],
};

async function mockClient(page: Page): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-29T02:00:00Z'));
  // Anything else the screens load answers empty. Registered first, so the routes below take precedence.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  // payroll.firm_ops off: no send-by or approve-by days in the app.
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: { enabled: false } }));
  await page.route('**/api/v1/client/documents**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 1 } }));
  await page.route('**/api/v1/client/reports/dashboard', route => json(route, { stats: { total_employees: 3, active_employees: 3, recent_payrolls: [] } }));
  await page.route('**/api/v1/client/pay_periods?**', route => json(route, {
    pay_periods: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25, statuses: {}, sources: {}, years: [] }, open_period: null,
  }));
  await page.route('**/api/v1/client/payroll_submission_periods', route => json(route, { data: [openPeriod], meta: { derives_from_schedule: true } }));
  await page.route('**/api/v1/client/payroll_submission_periods/10', route => json(route, { data: openPeriod }));
  await page.route('**/api/v1/client/firm_contact**', route => json(route, { firm_name: FIRM, company_name: company.name, support_phone: '(671) 555-0100', support_email: 'payroll@tasa.example' }));
  await page.route('**/api/v1/notification_settings', route => json(route, { data: {
    email_delivery_enabled: true, digest_time_label: '7:00 AM Chamorro Time', recent_alerts: [],
    categories: [{ key: 'payroll_finalized', label: 'Payroll finalized', description: 'A payroll you can see is final.', delivery_mode: 'immediate', default_mode: 'immediate' }],
  } }));
  await page.route('**/api/v1/client/portal_threads**', route => json(route, { data: [], meta: { has_more: false, total_count: 0 } }));
}

async function find(page: Page, words: string): Promise<void> {
  await page.getByRole('button', { name: /^Find a page…?$/ }).first().click();
  await page.getByRole('textbox', { name: 'Find a page' }).fill(words);
}

for (const viewport of VIEWPORTS) {
  test.describe(`Client retest fixes (4b) at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('a small form keeps typed work when someone taps outside it; Cancel still closes it', async ({ page }) => {
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: "import { mountTypedWorkDialogHarness } from '/e2e/fixtures/dialog-harness.tsx'; mountTypedWorkDialogHarness();" });
      const dialog = page.getByRole('dialog', { name: 'Ask for a raise for Rosa Example' });
      await expect(dialog).toBeVisible();
      await dialog.getByRole('textbox', { name: 'New hourly rate' }).fill('14.00');
      // A tap on the dark area above the window.
      await page.mouse.click(viewport.width / 2, 20);
      // Let the window's fade settle so the picture shows where it ends up.
      await page.waitForFunction(() => document.getAnimations().every(animation => animation.playState !== 'running'));
      await shot(page, 'typed-work-outside-tap', viewport.width);
      if (!after) return;
      await expect(dialog).toBeVisible();
      await expect(dialog.getByRole('textbox', { name: 'New hourly rate' })).toHaveValue('14.00');
      await expect(dialog).toBeFocused();
      await dialog.getByRole('button', { name: 'Cancel' }).click();
      await expect(page.getByTestId('typed-work-state')).toHaveText('Window closed');
    });

    test('send-by and approve-by days: Pay period files, the payday and the dashboard say the firm has not put them here', async ({ page }) => {
      await mockClient(page);
      await page.goto('/payroll-files');
      await expect(page.getByRole('link', { name: /Payroll Dec 14/ })).toBeVisible();
      await shot(page, 'pay-period-files-no-days', viewport.width, true);
      if (after) {
        const note = page.getByRole('region', { name: 'Send-by and approve-by days' });
        await expect(note).toContainText(`${FIRM} hasn’t put send-by or approve-by days here.`);
        // Keyboard: the Ask button is reachable and opens a ready message.
        const ask = note.getByRole('button', { name: `Ask ${FIRM}` });
        await ask.focus();
        await page.keyboard.press('Enter');
        await expect(page).toHaveURL(/\/messages\?compose=1/);
      }

      await page.goto('/payroll-files/10');
      await expect(after ? page.getByRole('region', { name: 'Send-by and approve-by days' }) : page.getByRole('heading', { name: 'What you sent' })).toBeVisible();
      if (after) await page.getByRole('region', { name: 'Send-by and approve-by days' }).scrollIntoViewIfNeeded();
      await shot(page, 'payday-no-days', viewport.width);

      await page.goto('/app');
      await expect(after ? page.getByRole('region', { name: 'Send-by and approve-by days' }) : page.getByRole('heading', { name: 'Needs your attention' })).toBeVisible();
      if (after) await page.getByRole('region', { name: 'Send-by and approve-by days' }).scrollIntoViewIfNeeded();
      await shot(page, 'dashboard-no-days', viewport.width);
    });

    test('search: deadline words find Pay period files, and W-2 finds where the staff W-2s are', async ({ page }) => {
      await mockClient(page);
      await page.goto('/app');
      await expect(after ? page.getByRole('region', { name: 'Send-by and approve-by days' }) : page.getByRole('heading', { name: 'Needs your attention' })).toBeVisible();
      await find(page, 'deadline');
      await shot(page, 'search-deadline', viewport.width);
      if (after) await expect(page.getByRole('button', { name: /Pay period files/ }).first()).toBeVisible();
      await page.getByRole('textbox', { name: 'Find a page' }).fill('W-2');
      await shot(page, 'search-w2', viewport.width);
      if (!after) {
        await page.keyboard.press('Escape');
        await page.goto('/reports');
        await expect(page.getByRole('heading', { level: 1, name: 'Reports' })).toBeVisible();
        await shot(page, 'reports-staff-w2s', viewport.width);
        return;
      }
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/reports#staff-w2s/);
      const card = page.locator('#staff-w2s');
      await expect(card.getByRole('heading', { name: 'Your staff’s W-2s' })).toBeVisible();
      // Search moves keyboard focus to the card, not only the scroll.
      await expect(card).toBeFocused();
      await expect(card).toBeInViewport();
      await expect(card).toContainText(`${FIRM} prepares them from the payroll it runs for you, unless you agreed on something else.`);
      await expect(card).toContainText('The 2026 forms are due to your staff by');
      await expect(card).toContainText('In the employee app, under Tax forms, if your company shows tax forms there.');
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
      await shot(page, 'reports-staff-w2s', viewport.width);
    });

    test('Notifications says only the firm sets a reminder before files are due', async ({ page }) => {
      await mockClient(page);
      await page.goto('/app/notifications');
      await expect(page.getByText('Payroll finalized')).toBeVisible();
      await shot(page, 'notifications-reminder', viewport.width, true);
      if (!after) return;
      await expect(page.getByText('Reminder before files are due')).toBeVisible();
      await expect(page.getByRole('button', { name: `Ask ${FIRM}` })).toBeVisible();
    });
  });
}

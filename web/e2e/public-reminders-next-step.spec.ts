import { expect, test, type Page } from '@playwright/test';

// Firm tools retest follow-ups, with every API call mocked and made-up names:
// the staff Client overview's next step after the client asked for a change,
// and the Checks tab line above "Record all as issued". Set
// E2E_SCREENSHOT_DIR to save shots; E2E_BEFORE=1 answers the overview the way
// main did and expects main's checks line, for the "before" pictures (run it
// with main's ChecksPanel.tsx).
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';
const companyId = 3;
const company = { id: companyId, name: 'Coral Lantern Kitchen', organization_name: 'Tasa Bookkeeping', pay_frequency: 'biweekly', active: true, payroll_environment: 'live',
  client_capabilities: ['manage_client_configuration'] };

async function mockApi(page: Page, bodies: Record<string, unknown>): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    const key = Object.keys(bodies).find((suffix) => path.endsWith(suffix));
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: { id: 2, email: 'staff@example.test', name: 'Sample Staff', organization_id: 1, company_id: companyId, role: 'super_admin',
        capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration'], assigned_company_ids: [companyId], home_company_id: companyId } };
    } else if (path.endsWith('/companies')) body = { companies: [company], current_company_id: companyId, can_switch_company: false };
    else if (key) body = bodies[key];
    await route.fulfill({ json: body });
  });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

const paycheck = (index: number, status: 'prepared' | 'printed') => ({
  id: 100 + index, pay_period_id: 8, employee_id: index + 1, employee_name: `Sample Worker ${index + 1}`, check_number: String(4185 + index),
  check_status: status, reconciliation_status: status, check_print_count: status === 'printed' ? 1 : 0,
  check_printed_at: status === 'printed' ? '2026-12-31T00:00:00Z' : null, check_prepared_at: '2026-12-30T22:00:00Z',
  voided: false, voided_at: null, void_reason: null, reprint_of_check_number: null, gross_pay: 1200, net_pay: 960, events: [],
});

const reminderRecipients = ['payroll@tasa-books.example', 'off.manager@coral-lantern.example', 'viewer@coral-lantern.example',
  'bookkeeper@outside.example', 'kaiowner@gmail.example'];
const reminderNotes = [
  { email: 'off.manager@coral-lantern.example', note: 'This login is turned off, so it gets no reminders.', gets_nothing: true },
  { email: 'viewer@coral-lantern.example', note: "View-only login, so it gets no Files due or Approve by emails: it can't send files or approve payroll.", gets_nothing: true },
  { email: 'bookkeeper@outside.example', note: 'No login uses this address, so its reminders leave out company names and details.', gets_nothing: false },
];

for (const width of [390, 1280]) {
  test(`the reminder settings say next to each address what it gets at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 1100 });
    await mockApi(page, {
      '/admin/payroll_reminder_config': { payroll_reminder_config: {
        id: 1, enabled: true, recipients: reminderRecipients, days_before_due: 2, send_overdue_alerts: true, firm_ops_enabled: true,
        created_at: null, updated_at: null, ...(before ? {} : { recipient_notes: reminderNotes }),
      } },
    });
    await page.goto('/payroll-reminders');
    const list = before ? page.getByText('payroll@tasa-books.example') : page.getByRole('list', { name: 'Reminder recipients' });
    await expect(list).toBeVisible();
    if (!before) {
      for (const { note } of reminderNotes) await expect(page.getByText(note)).toBeVisible();
    }
    await expectNoSidewaysScroll(page);
    await page.getByText('Recipients', { exact: true }).scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-reminder-settings.png` });
  });

  test(`the reminder settings say at the top when nobody gets reminders at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    const warning = 'Nobody on this list can get reminders, so none are sent. Add the address of someone who can open this company.';
    await mockApi(page, {
      '/admin/payroll_reminder_config': { payroll_reminder_config: {
        id: 1, enabled: true, recipients: ['off.manager@coral-lantern.example', 'elsewhere@harbor-cafe.example'], days_before_due: 2,
        send_overdue_alerts: true, firm_ops_enabled: false, created_at: null, updated_at: null,
        // 149bf98 already noted each address; the warning at the top is new.
        recipient_notes: [
          { email: 'off.manager@coral-lantern.example', note: 'This login is turned off, so it gets no reminders.', gets_nothing: true },
          { email: 'elsewhere@harbor-cafe.example', note: "This login can't open this company, so it gets no reminders.", gets_nothing: true },
        ],
        ...(before ? {} : { reach_warning: warning }),
      } },
    });
    await page.goto('/payroll-reminders');
    await expect(page.getByText('off.manager@coral-lantern.example')).toBeVisible();
    if (!before) await expect(page.getByRole('status').filter({ hasText: warning })).toBeVisible();
    await expectNoSidewaysScroll(page);
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-reminder-settings-nobody.png` });
  });

  test(`the client's pay run page says the firm is on it, with no Approve, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await page.route('**/api/v1/**', async (route) => {
      const path = new URL(route.request().url()).pathname;
      let body: unknown = { data: [] };
      if (path.endsWith('/auth/me')) {
        body = { user: { id: 7, email: 'owner@coral-lantern.example', name: 'Sample Owner', role: 'client', organization_id: 1,
          organization_name: 'Tasa Bookkeeping', company_id: companyId, company_name: company.name, home_company_id: companyId, assigned_company_ids: [companyId] } };
      } else if (path.endsWith('/companies')) {
        body = { companies: [{ ...company, client_payroll_approval_required: true }], current_company_id: companyId, can_switch_company: false };
      } else if (path.endsWith('/client/pay_periods/702')) {
        body = { pay_period: {
          id: 702, company_id: companyId, start_date: '2026-11-29', end_date: '2026-12-12', pay_date: '2026-12-18', status: 'approved',
          run_purpose: 'regular', employee_count: 2, total_gross: '2400.00', total_net: '1920.00', client_payroll_approval_required: true,
          payroll_review: { id: 91, revision: 1, schema_version: 'v1', status: 'pending', published_at: '2026-12-14T01:30:00Z',
            checksum_short: 'aaaaaaaaaaaa', generated_at: '2026-12-14T01:00:00Z', acknowledgement: 'I approve this exact payroll review revision for processing.' },
          // 149bf98 offered Approve for a run whose clock time changed after staff approved; this change says the firm is on it.
          can_decide_payroll_review: before, waiting_on_firm: !before,
          payroll_items: [1, 2].map((index) => ({ id: 800 + index, employee_id: index, employee_name: `Sample Worker ${index}`, employment_type: 'hourly',
            total_hours: '80.0', hours_worked: '80.0', pay_rate: '15.00', gross_pay: '1200.00', withholding_tax: '120.00', social_security_tax: '74.40',
            medicare_tax: '17.40', additional_medicare_tax: '0.00', state_withheld: '0.00', total_deductions: '280.00', net_pay: '960.00' })),
        } };
      }
      await route.fulfill({ json: body });
    });
    await page.goto(`/companies/${companyId}/pay-runs/702/overview`);
    await expect(page.getByRole('heading', { name: 'Draft payroll' })).toBeVisible();
    if (before) await expect(page.getByRole('button', { name: 'Approve this payroll' })).toBeVisible();
    else {
      await expect(page.getByText('Tasa Bookkeeping needs to check this payroll again before you can approve it.')).toBeVisible();
      await expect(page.getByText('Tasa Bookkeeping is on it. You don’t need to do anything yet.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Approve this payroll' })).toHaveCount(0);
      await expect(page.getByText('Ready for your review')).toHaveCount(0);
    }
    await expectNoSidewaysScroll(page);
    await page.getByRole('heading', { name: 'Draft payroll' }).scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-client-pay-run.png` });
  });

  test(`the Client overview's next step follows the client's change request at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, {
      '/admin/client_inbox/counts': { data: { waiting_count: 1, unread_count: 0 } },
      '/admin/reports/dashboard': { stats: {
        active_employees: 25, total_employees: 25, ytd_totals: { net_pay: 0, gross_pay: 0, payroll_count: 0 }, recent_payrolls: [],
        current_pay_period: { id: 77, period_description: 'Dec 14 – 27, 2026', pay_date: '2026-12-31', status: 'approved', run_purpose: 'regular',
          next_action: before ? 'Commit approved payroll' : 'Unapprove to make changes', blocker: null, employee_count: 25, total_gross: 32378.57, total_net: 28013.06 },
      } },
    });
    await page.goto('/app');
    await expect(page.getByText(before ? 'Next: Commit approved payroll' : 'Next: Unapprove to make changes')).toBeVisible();
    await expectNoSidewaysScroll(page);
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-client-overview-next.png` });
  });

  for (const [name, statuses] of [['prepared', Array(14).fill('prepared')], ['mixed', [...Array(3).fill('printed'), ...Array(11).fill('prepared')]]] as const) {
    test(`the Checks tab says only what is true about ${name} checks at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height: 844 });
      const checks = statuses.map((status, index) => paycheck(index, status));
      const printed = checks.filter((item) => item.check_status === 'printed').length;
      await mockApi(page, {
        '/admin/pay_periods/8/checks': { checks, direct_deposit_items: [], meta: { total: 14, unprinted: 0, prepared: 14 - printed, printed, delivered: 0, voided: 0, direct_deposit_count: 0, check_stock_type: 'bottom_check' } },
      });
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: `import { mountChecksPanelHarness } from '/e2e/fixtures/checks-panel-issue-line-harness.tsx'; mountChecksPanelHarness();` });
      const line = before ? '14 printed checks are ready to record as issued.' : name === 'prepared'
        ? "14 checks are saved for printing. Record a check as issued only after it's printed and handed out."
        : "14 checks: 3 printed, 11 saved for printing. Record a check as issued only after it's printed and handed out.";
      const shown = page.getByText(line);
      await expect(shown).toBeVisible();
      if (!before) await expect(page.getByText(/printed checks are ready/)).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      await shown.scrollIntoViewIfNeeded();
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-checks-${name}.png` });
    });
  }
}

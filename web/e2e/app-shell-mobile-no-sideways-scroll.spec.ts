import { expect, test, type Locator, type Page } from '@playwright/test';

// On a phone no staff page or dialog may scroll sideways. A dialog wider than the
// screen pans left and right and cuts its labels off, so every page here and every
// dialog opened on it must fit the width it is given. Every API call is mocked and
// every person and company is made up.
//
// iOS Safari draws date inputs natively, wider than a phone column; WebKit emulation
// can't draw that control, so index.css's iOS rule is checked by its result on a
// real device. These checks catch every other overflow.

const VIEWPORTS = [{ width: 390, height: 844 }, { width: 320, height: 700 }];

const employee = {
  id: 31, company_id: 1, first_name: 'Demo', last_name: 'Worker', full_name: 'Demo Worker',
  employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly', filing_status: 'single',
  allowances: 0, additional_withholding: 0, w4_dependent_credit: 0, w4_form_version: 2025, w4_step2_multiple_jobs: false,
  w4_step4a_other_income: 0, w4_step4b_deductions: 0, hire_date: '2026-01-05', retirement_rate: 0, roth_retirement_rate: 0,
};

const draftPeriod = {
  key: 'native:88', record_type: 'native', id: 88, company_id: 1,
  start_date: '2026-11-23', end_date: '2026-12-06', pay_date: '2026-12-11',
  status: 'draft', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
  employee_count: 3, total_gross: 0, total_net: 0, processed_at: null, processed_by_name: null,
  source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
  capabilities: { view: true, edit: true, delete: true, enter_hours: true, run: false, approve: false, commit: false },
};

async function mockApi(page: Page): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path === '/auth/me') {
      body = {
        user: {
          id: 3, email: 'owner@example.test', name: 'Demo Owner', role: 'super_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 1, company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1],
          capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration', 'manage_client_administration'],
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      };
    } else if (path === '/companies') {
      body = {
        companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 3, total_employees: 3, payroll_environment: 'live', client_capabilities: ['manage_client_configuration', 'manage_employee_status'] }],
        current_company_id: 1, can_switch_company: false, can_manage_clients: true,
      };
    } else if (path === '/employees/31') {
      body = { data: employee };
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
    } else if (path === '/admin/timekeeping_reviews') {
      body = {
        company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [],
        summary: { total_shifts: 0, pending_count: 0, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0 },
        shifts: [], pagination: { next_cursor: null },
      };
    } else if (path === '/admin/timekeeping_workforce_exports') {
      const hours = Object.fromEntries(['worked', 'regular', 'overtime', 'paid_break', 'unpaid_break', 'approved', 'pending', 'needs_correction', 'denied']
        .flatMap((key) => [[`${key}_seconds`, 0], [`${key}_hours`, '0.00']]));
      body = {
        company: { id: 1, name: 'Demo Bakery Co', demo: true },
        scope: { from_date: '2026-12-01', to_date: '2026-12-14', review_groups: [], unassigned_included: true, employee_id: null, timezone: 'Pacific/Guam' },
        audience: 'staff', formats: [{ key: 'hours_summary_pdf', label: 'Hours summary' }, { key: 'detailed_csv', label: 'Detailed shifts' }],
        review_group_options: [], pay_periods: [], rows: [], open_shifts: [], workers: [],
        totals: { shift_count: 0, denied_shift_count: 0, ...hours }, notes: [], reference: 'EXP-20261214', generated_at: '2026-12-10T00:00:00Z',
      };
    } else if (path === '/tax_practice/context') {
      body = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' };
    } else if (path === '/tax_practice/daily_tasks') {
      const date = url.searchParams.get('date') ?? '2026-12-10';
      body = { daily_tasks: [], meta: { from: date, to: date, scope: 'mine', today: '2026-12-10' }, statuses: [], done_statuses: [], priorities: [] };
    } else if (path === '/tax_practice/clients') {
      body = { clients: [], meta: { page: 1, per_page: 8, total: 0 } };
    } else if (path.endsWith('payroll_fields')) {
      body = { employee_payroll_fields: [] };
    }
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

/**
 * The page fits the screen, and each open dialog, and every box inside it that scrolls
 * up and down, fits its own width. Lists what sticks out when it fails.
 */
async function expectNoSidewaysScroll(page: Page, where: string): Promise<void> {
  // Let a dialog's open transition finish (its scale would shift the measurements).
  await page.waitForTimeout(250);
  const result = await page.evaluate(() => {
    const name = (el: Element) => el.getAttribute('aria-label') || el.getAttribute('aria-labelledby') && document.getElementById(el.getAttribute('aria-labelledby')!)?.textContent || el.tagName.toLowerCase();
    const describe = (el: Element) => `${el.tagName.toLowerCase()}${el.id ? `#${el.id}` : ''} "${(el.textContent ?? '').trim().slice(0, 40)}"`;
    const problems: string[] = [];
    if (document.documentElement.scrollWidth > window.innerWidth) {
      problems.push(`page is ${document.documentElement.scrollWidth}px wide in a ${window.innerWidth}px window`);
    }
    for (const dialog of document.querySelectorAll<HTMLElement>('[role="dialog"]')) {
      if (dialog.getClientRects().length === 0) continue;
      const scrollers = [dialog, ...dialog.querySelectorAll<HTMLElement>('*')]
        .filter((el) => el === dialog || ['auto', 'scroll'].includes(getComputedStyle(el).overflowY));
      for (const box of scrollers) {
        if (box.scrollWidth <= box.clientWidth) continue;
        const edge = box.getBoundingClientRect();
        const wide = [...box.querySelectorAll('*')]
          .filter((el) => { const r = el.getBoundingClientRect(); return r.width > 0 && (r.right > edge.right + 0.5 || r.left < edge.left - 0.5); })
          .slice(0, 3).map(describe);
        problems.push(`dialog "${name(dialog)}": ${describe(box).split(' ')[0]} is ${box.scrollWidth}px of content in ${box.clientWidth}px (${wide.join('; ')})`);
      }
    }
    return problems;
  });
  expect(result, where).toEqual([]);
}

async function openDialog(page: Page, opener: Locator, name: string | RegExp): Promise<Locator> {
  await opener.click();
  const dialog = page.getByRole('dialog', { name });
  await expect(dialog).toBeVisible();
  return dialog;
}

for (const viewport of VIEWPORTS) {
  test.describe(`nothing scrolls sideways at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await mockApi(page);
    });

    test('Payroll, HR and time pages', async ({ page }) => {
      const pages: Array<[string, RegExp]> = [
        ['/app', /./],
        ['/companies/1/employees', /^Employees$/],
        ['/companies/1/employees/new', /Employee|Contractor/],
        ['/companies/1/employees/31/edit', /Demo Worker|Edit/],
        ['/companies/1/pay-runs', /^Pay periods$/],
        ['/companies/1/timekeeping-review', /^Review shifts$/],
        ['/companies/1/timekeeping-workforce-exports', /^Hours exports$/],
        ['/reports', /Reports/],
        ['/settings/users', /^Users & access$/],
        ['/app/notifications', /Notifications/],
      ];
      for (const [path, heading] of pages) {
        await page.goto(path);
        await expect(page.getByRole('heading', { level: 1, name: heading }).first(), path).toBeVisible();
        await expectNoSidewaysScroll(page, path);
      }
    });

    test('pay period dialogs', async ({ page }) => {
      await page.goto('/companies/1/pay-runs');
      await expect(page.getByRole('heading', { level: 1, name: 'Pay periods' })).toBeVisible();
      const create = await openDialog(page, page.getByRole('button', { name: 'New Pay Period' }), 'New Pay Period');
      await expectNoSidewaysScroll(page, 'New Pay Period');
      await create.getByRole('button', { name: 'Cancel' }).click();
      await expect(create).toBeHidden();

      await openDialog(page, page.getByRole('button', { name: 'Edit', exact: true }).filter({ visible: true }).first(), /Edit Pay Period/i);
      await expectNoSidewaysScroll(page, 'Edit Pay Period');
    });

    test('inviting a user', async ({ page }) => {
      await page.goto('/settings/users');
      await page.getByRole('button', { name: 'Invite User' }).click();
      await expect(page.getByRole('button', { name: 'Send Invitation' })).toBeVisible();
      await expectNoSidewaysScroll(page, 'Invite User form');
    });

    test('a legacy tax year modal', async ({ page }) => {
      await page.goto('/settings/tax-config');
      await openDialog(page, page.getByRole('button', { name: 'Add tax year' }).first(), 'Create New Tax year');
      await expectNoSidewaysScroll(page, 'Create New Tax year');
    });

    test('the Tax Practice Daily board and Add a task', async ({ page }) => {
      await page.goto('/tax/daily-tasks?date=2026-12-09');
      const previous = page.getByRole('button', { name: 'Previous day' });
      const next = page.getByRole('button', { name: 'Next day' });
      const field = page.getByLabel('Board date (Guam, ChST)');
      await expect(field).toBeVisible();
      await expectNoSidewaysScroll(page, 'Daily board');

      // The day arrows and the date field are one row of equal-height controls that don't overlap.
      const [before, input, after] = await Promise.all([previous.boundingBox(), field.boundingBox(), next.boundingBox()]);
      expect(before!.height).toBe(input!.height);
      expect(after!.height).toBe(input!.height);
      expect(before!.y).toBe(input!.y);
      expect(after!.y).toBe(input!.y);
      expect(before!.x + before!.width).toBeLessThan(input!.x);
      expect(input!.x + input!.width).toBeLessThan(after!.x);
      expect(after!.x + after!.width).toBeLessThanOrEqual(viewport.width - 16);

      await openDialog(page, page.getByRole('button', { name: 'Add a task' }).first(), 'Add a task');
      await expectNoSidewaysScroll(page, 'Add a task');
    });
  });
}

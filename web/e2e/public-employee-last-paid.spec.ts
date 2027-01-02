import { expect, test, type Page, type Route } from '@playwright/test';

// "Last paid" and "Not paid in 60 days" on the firm's employee list and the
// client portal's, at 390 and 1280 px, with every API call mocked and a
// made-up firm, restaurant and people.
//
// CAPTURE_EVIDENCE=1 writes screenshots to evidence/employee-last-paid/.
// CAPTURE_PREFIX=before- with this spec run against main's screens only takes
// the pictures of the two lists.
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/employee-last-paid';
const PREFIX = process.env.CAPTURE_PREFIX ?? '';
const before = PREFIX === 'before-';
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number, fullPage = true): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForLoadState('networkidle');
  // A full-page picture taken while scrolled draws the fixed bar mid-page.
  if (fullPage) await page.evaluate(() => window.scrollTo(0, 0));
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage, animations: 'disabled' });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

const people = ([
  ['Rowan', 'Fixture', '2026-12-31'], ['Marisol', 'Sample-Longlastname', '2027-01-15'], ['Teo', 'Example', '2026-10-02'], ['Wren', 'Placeholder', null],
] as const).map(([first_name, last_name, last_paid_on], index) => ({
  id: 501 + index, company_id: 97, first_name, last_name, employment_type: 'hourly', status: 'active', pay_rate: 15 + index, pay_frequency: 'biweekly',
  payment_delivery_method: 'paper_check', department_id: 3, department: { id: 3, name: 'Kitchen' }, hire_date: '2025-01-06', termination_date: null,
  email: `${first_name.toLowerCase()}@example.com`, last_paid_on, wage_rates: [], default_custom_earnings: [], default_payroll_adjustments: [],
}));

type Login = 'staff' | 'manager' | 'viewer';
async function mock(page: Page, login: Login, { empty = false } = {}): Promise<URLSearchParams[]> {
  const asked: URLSearchParams[] = [];
  const client = login !== 'staff';
  await page.clock.setFixedTime(new Date('2027-01-05T02:00:00Z'));
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/cable_ticket') return json(route, { error: 'Not available in this test' }, 503);
    if (path === '/auth/me') return json(route, { user: {
      id: 41, email: 'reader@example.com', name: 'Ana Reader', role: client ? 'client' : 'admin', organization_id: 4, organization_name: FIRM,
      ...(client ? { client_access_level: login === 'viewer' ? 'viewer' : 'manager' } : { capabilities: ['payroll_operations', 'manage_client_configuration', 'manage_employee_status'] }),
      company_id: 97, company_name: 'Harbor Finch Kitchen', home_company_id: 97, assigned_company_ids: [97],
    } });
    if (path === '/companies') return json(route, {
      companies: [{ id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true, pay_frequency: 'biweekly',
        employee_lifecycle_mode: 'approval_first', payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true,
        client_capabilities: client ? [] : ['manage_client_configuration', 'manage_employee_status'], client_view_only: login === 'viewer' }],
      can_manage_clients: !client, can_switch_company: false, current_company_id: 97,
    });
    if (path === '/admin/employees' || path === '/client/employees') {
      asked.push(url.searchParams);
      const quiet = empty ? [] : people.filter((person) => !person.last_paid_on || person.last_paid_on < '2026-11-06');
      const data = url.searchParams.get('not_paid_recently') === 'true' ? quiet : people;
      return json(route, { data, meta: { current_page: 1, total_pages: 1, total_count: data.length, per_page: 500, needs_contact_details_count: 0, not_paid_recently_count: quiet.length } });
    }
    const person = people.find(({ id }) => path === `/admin/employees/${id}` || path === `/client/employees/${id}`);
    if (person) return json(route, { data: { ...person, ...(login === 'manager' ? { people_requests: { available: true, own_record: false, today: '2027-01-05',
      employee_lifecycle_mode: 'approval_first', waiting_request: null, main_rate: null, not_started: false } } : {}) } });
    if (path.endsWith('/employee_pay_history')) return json(route, { report: { history: [], summary: {} } });
    if (path.endsWith('/departments')) return json(route, { data: [{ id: 3, name: 'Kitchen', active: true, employee_count: people.length }] });
    if (path.endsWith('/employee_intake_settings')) return json(route, { data: { enabled: false, can_manage: false } });
    if (path.endsWith('/wage_rates')) return json(route, { wage_rates: [] });
    if (path.endsWith('/payroll_fields')) return json(route, { payroll_fields: [], employee_payroll_fields: [] });
    return json(route, { data: [], pay_stubs: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 } });
  });
  return asked;
}

const list = '/companies/97/employees';
const chips = (page: Page) => page.getByRole('group', { name: 'People to show' });
const chip = (page: Page) => chips(page).getByRole('button', { name: /^Not paid in 60 days/ });

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`Employee last paid at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light', reducedMotion: 'reduce' });
    const { width } = viewport;

    for (const login of ['staff', 'manager'] as const) {
      const name = login === 'staff' ? 'staff' : 'client';

      test(`${name} list shows last paid, filters by keyboard, and leads to the step on the person’s page`, async ({ page }) => {
        const asked = await mock(page, login);
        await page.goto(list);
        await expect(page.getByRole('button', { name: 'Rowan Fixture' }).locator('visible=true')).toBeVisible();
        await shot(page, `${name}-list`, width);
        if (before) return;

        await expect(page.getByText('Dec 31, 2026').locator('visible=true')).toBeVisible();
        // That payday hasn't come yet on Jan 5: it says Payday, not that they were paid.
        const ahead = page.getByText('Jan 15, 2027').locator('visible=true');
        await expect(ahead).toBeVisible();
        if (width === 1280) await expect(ahead.locator('..')).toHaveText(/^Payday\s*Jan 15, 2027$/);
        else await expect(ahead).toHaveText('Payday Jan 15, 2027');
        await expect(page.getByText('Not paid yet').locator('visible=true')).toBeVisible();
        await noSidewaysScroll(page);
        expect(asked.at(-1)?.get('include_last_paid')).toBe('true');

        // One line at any width, with the count on the chip.
        await expect(chip(page)).toHaveText('Not paid in 60 days2');
        expect((await chips(page).boundingBox())!.height).toBeLessThan(70);
        await chip(page).focus();
        await page.keyboard.press('Enter');
        await expect(chip(page)).toHaveAttribute('aria-pressed', 'true');
        await expect(page.getByText('These people may have left')).toBeVisible();
        await expect(page.getByRole('button', { name: 'Rowan Fixture' })).toHaveCount(0);
        await expect(page.getByText('2 employees total')).toBeVisible();
        // Every column fits, the person's Open button included, however far down the page the table starts.
        if (width === 1280) {
          await expect(page.getByRole('button', { name: 'Open', exact: true }).first()).toBeVisible();
          expect(await page.getByRole('table').locator('visible=true').first()
            .evaluate((table) => table.offsetWidth - table.parentElement!.clientWidth)).toBeLessThanOrEqual(0);
        }
        await noSidewaysScroll(page);
        await shot(page, `${name}-not-paid`, width);

        await page.getByRole('button', { name: 'Teo Example' }).locator('visible=true').click();
        if (login === 'staff') {
          const terminate = page.getByRole('button', { name: 'Terminate Employee' });
          await expect(terminate).toBeInViewport();
          // Still in view once the sections above have loaded, between the pinned header and the Save bar.
          await page.waitForLoadState('networkidle');
          await expect.poll(() => terminate.evaluate((button) => {
            const { x, y, width: w, height: h } = button.getBoundingClientRect();
            return [y + 1, y + h - 1].every((edge) => button.contains(document.elementFromPoint(x + w / 2, edge)));
          })).toBe(true);
          await shot(page, 'staff-end-employment-step', width, false);
        } else {
          await expect(page.getByRole('button', { name: 'Someone left' })).toBeVisible();
          await expect(page.getByText('Last paid Oct 2, 2026')).toBeVisible();
          await noSidewaysScroll(page);
          await shot(page, 'client-person', width);
        }
      });

      test(`${name} list says when there is no one to check`, async ({ page }) => {
        test.skip(before);
        await mock(page, login, { empty: true });
        await page.goto(`${list}?not_paid_recently=true`);
        await expect(page.getByText('No one to check')).toBeVisible();
        await expect(page.getByText('These people may have left')).toHaveCount(0);
        await noSidewaysScroll(page);
        await shot(page, `${name}-no-one`, width);
      });
    }

    test('a view-only client reads the list and is told who can act', async ({ page }) => {
      test.skip(before);
      await mock(page, 'viewer');
      await page.goto(`${list}?not_paid_recently=true`);
      await expect(page.getByText(/Your login can look but not change anything/)).toContainText(`a manager at your company can tell ${FIRM}`);
      await noSidewaysScroll(page);
      await shot(page, 'client-view-only-not-paid', width);
    });

    test('the person’s page shows staff when they were last paid', async ({ page }) => {
      test.skip(before);
      await mock(page, 'staff');
      await page.goto(`${list}/501/overview`);
      await expect(page.getByRole('region', { name: 'Employee identity' })).toContainText('Last paid Dec 31, 2026');
      await noSidewaysScroll(page);
      await shot(page, 'staff-person', width, false);
      await page.goto(`${list}/502/overview`);
      await expect(page.getByRole('region', { name: 'Employee identity' })).toContainText('Payday Jan 15, 2027');
      await expect(page.getByRole('region', { name: 'Employee identity' })).not.toContainText('Last paid');
      await noSidewaysScroll(page);
      await shot(page, 'staff-person-payday-ahead', width, false);
    });
  });
}

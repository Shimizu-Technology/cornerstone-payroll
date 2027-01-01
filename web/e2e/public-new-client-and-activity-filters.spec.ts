import { expect, test, type Page, type Route } from '@playwright/test';

// A firm owner adds a client with its paydays in one save, and filters Activity
// history by client and worker. Every API call is mocked; all names are made up.

type Capacity = {
  count: number; limit: number | null; unlimited: boolean; remaining: number | null;
  at_limit: boolean; can_raise_limit: boolean; message: string; next_step: string | null;
};

const ONE_UNDER: Capacity = {
  count: 9, limit: 10, unlimited: false, remaining: 1, at_limit: false, can_raise_limit: false,
  message: 'Your firm has 9 of 10 clients. You can add 1 more.', next_step: null,
};
const AT_LIMIT: Capacity = {
  count: 10, limit: 10, unlimited: false, remaining: 0, at_limit: true, can_raise_limit: false,
  message: 'Client limit reached: your firm has 10 of 10 clients, the most its plan allows.',
  next_step: 'Shimizu Technology, your platform administrator, sets your firm’s client limit: ask them to raise it. Or mark a client you no longer run payroll for as inactive. Demos, practice copies and inactive clients don’t count.',
};

// What the server's payday rule answers for every two weeks, first payday Jan 15 2027, paid 6 days after.
const PREVIEW = {
  summary: 'Every two weeks, pay periods ending every other Saturday, paid 6 days after the pay period ends.',
  first_period_start: '2026-12-27',
  paydays: [
    { period_start: '2026-12-27', period_end: '2027-01-09', pay_date: '2027-01-15', scheduled_on: '2027-01-15', moved: false, needs_decision: false, reason: null },
    { period_start: '2027-01-10', period_end: '2027-01-23', pay_date: '2027-01-29', scheduled_on: '2027-01-29', moved: false, needs_decision: false, reason: null },
    { period_start: '2027-01-24', period_end: '2027-02-06', pay_date: '2027-02-12', scheduled_on: '2027-02-12', moved: false, needs_decision: false, reason: null },
  ],
};

const owner = { id: 1, email: 'owner@example.test', name: 'Marisol Owner', role: 'org_admin', organization_id: 1, company_id: 7, capabilities: ['payroll_operations', 'manage_users'] };

function client(id: number, name: string) {
  return { id, name, active: true, pay_frequency: 'biweekly', active_employees: 4, total_employees: 6, payroll_environment: 'live',
    workspace_can_write: true, client_capabilities: ['manage_client_configuration', 'manage_employee_status'] };
}

interface Fixture {
  capacity: Capacity;
  refuseCreate?: boolean;
  creates: Array<Record<string, unknown>>;
  previews: Array<Record<string, unknown>>;
  auditQueries: URLSearchParams[];
}

const json = (route: Route, body: unknown, status = 200) => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });

async function mockApi(page: Page, fixture: Fixture) {
  const companies = [client(7, 'Harbor Bakery'), client(8, 'Reef Kitchen')];
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');
    const method = route.request().method();
    if (path === '/auth/me') return json(route, { user: owner });
    if (path === '/companies') return json(route, { companies, current_company_id: 7, can_switch_company: true });
    if (path === '/admin/companies/new_client') return json(route, { client_capacity: fixture.capacity });
    if (path === '/admin/companies/payday_preview') {
      fixture.previews.push(route.request().postDataJSON());
      return json(route, { payday_preview: PREVIEW });
    }
    if (path === '/admin/companies' && method === 'POST') {
      const body = route.request().postDataJSON();
      fixture.creates.push(body);
      if (fixture.refuseCreate) {
        return json(route, { error: `${AT_LIMIT.message} ${AT_LIMIT.next_step}`, code: 'client_limit_reached', client_capacity: AT_LIMIT }, 422);
      }
      const created = client(44, body.company.name);
      companies.push(created);
      // The server answers with what it saved, so the confirmation never waits on the preview.
      const saved = body.pay_schedule ? { frequency: body.pay_schedule.frequency, first_period_start: PREVIEW.first_period_start, paydays: PREVIEW.paydays } : null;
      return json(route, { company: created, pay_schedule: saved, repeated: false }, 201);
    }
    if (path === '/admin/audit_logs/workers') {
      return json(route, { data: [
        { id: 31, name: 'Bo Tamura', status: 'active', left_on: null, record_ids: [30, 31], note: '2 records: employee, then contractor' },
        { id: 12, name: 'Lev Aguon', status: 'terminated', left_on: '2026-10-03', record_ids: [12], note: 'Left Oct 3, 2026' },
        { id: 11, name: 'Ada Perez', status: 'active', left_on: null, record_ids: [11], note: null },
      ] });
    }
    if (path === '/admin/audit_logs') {
      fixture.auditQueries.push(url.searchParams);
      const employee = url.searchParams.get('employee_id');
      const companyId = Number(url.searchParams.get('company_id')) || null;
      const data = [
        { id: 101, action: 'employee#compensation_changed', display_action: 'Changed pay', display_subject: 'Bo Tamura', summary: 'Pay changed',
          record_type: 'Employee', record_id: 31, user_id: 1, user_name: 'Marisol Owner', actor_email: 'owner@example.test', actor_role: 'org_admin',
          event_category: 'change', subject_name: 'Bo Tamura', organization_id: 1, organization_name: 'Sample Firm', company_id: 7, company_name: 'Harbor Bakery',
          metadata: { before: { pay_rate: '18.0' }, after: { pay_rate: '20.0' }, effective_on: '2026-12-01' }, ip_address: null, user_agent: null, request_id: null, created_at: '2026-12-20T02:00:00Z' },
        { id: 102, action: 'employee#updated', display_action: 'Updated employee details and their mailing address for year-end forms', display_subject: 'Ada Perez', summary: 'Updated',
          record_type: 'Employee', record_id: 11, user_id: 1, user_name: 'Marisol Owner', actor_email: 'owner@example.test', actor_role: 'org_admin',
          event_category: 'change', subject_name: 'Ada Perez', organization_id: 1, organization_name: 'Sample Firm', company_id: 7, company_name: 'Harbor Bakery',
          metadata: { changed_fields: ['address_line1', 'city'] }, ip_address: null, user_agent: null, request_id: null, created_at: '2026-12-19T02:00:00Z' },
        { id: 103, action: 'companies#update', display_action: 'Updated client settings', display_subject: 'Reef Kitchen', summary: 'Updated',
          record_type: 'Company', record_id: 8, user_id: 1, user_name: 'Marisol Owner', actor_email: 'owner@example.test', actor_role: 'org_admin',
          event_category: 'change', subject_name: 'Reef Kitchen', organization_id: 1, organization_name: 'Sample Firm', company_id: 8, company_name: 'Reef Kitchen',
          metadata: { changed_fields: ['phone'] }, ip_address: null, user_agent: null, request_id: null, created_at: '2026-12-18T02:00:00Z' },
      ].filter((log) => (!companyId || log.company_id === companyId) && (!employee || (employee === '31' || employee === '30' ? log.record_id === 31 : String(log.record_id) === employee)));
      const worker = employee ? { id: Number(employee), name: employee === '12' ? 'Lev Aguon' : 'Bo Tamura', company_id: 7, record_ids: employee === '12' ? [12] : [30, 31] } : undefined;
      return json(route, { data, meta: { current_page: 1, total_pages: 1, total_count: data.length, per_page: 50, ...(worker ? { worker } : {}) } });
    }
    if (path === '/admin/users') return json(route, { data: [{ id: 1, name: 'Marisol Owner', email: 'owner@example.test', role: 'org_admin', active: true }] });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
}

function newFixture(capacity: Capacity = ONE_UNDER): Fixture {
  return { capacity, creates: [], previews: [], auditQueries: [] };
}

async function expectNoSidewaysScroll(page: Page) {
  const { scrollWidth, innerWidth } = await page.evaluate(() => ({ scrollWidth: document.documentElement.scrollWidth, innerWidth: window.innerWidth }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth);
}

for (const width of [1280, 390]) {
  test.describe(`at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    });

    test('a firm owner adds a client with its paydays in one save, and the first three paydays are the ones shown', async ({ page }) => {
      const fixture = newFixture();
      await mockApi(page, fixture);
      await page.goto('/settings/clients');
      await page.getByRole('button', { name: 'Add New Client' }).click();
      await expect(page.getByText('Your firm has 9 of 10 clients. You can add 1 more.')).toBeVisible();

      await page.getByRole('textbox', { name: /^Client Name/ }).fill('Lagoon Café');
      await page.getByLabel('First payday').fill('2027-01-15');
      await page.getByRole('combobox', { name: 'Payday falls' }).selectOption('6');
      const shown = page.getByRole('region', { name: 'First three paydays' });
      await expect(shown.getByRole('listitem')).toHaveCount(3);
      await expect(shown).toContainText('Fri, Jan 15, 2027');
      await expect(shown).toContainText('Fri, Jan 29, 2027');
      await expect(shown).toContainText('Fri, Feb 12, 2027');
      await expectNoSidewaysScroll(page);

      await page.getByRole('button', { name: 'Create Client' }).click();
      await expect(page.getByText('Lagoon Café added')).toBeVisible();
      await expect(page.getByText('First paydays: Jan 15, 2027, Jan 29, 2027, Feb 12, 2027.')).toBeVisible();
      expect(fixture.creates).toHaveLength(1);
      expect(fixture.creates[0]).toMatchObject({
        company: { name: 'Lagoon Café' },
        pay_schedule: { frequency: 'biweekly', first_pay_date: '2027-01-15', pay_date_offset_days: 6 },
      });
      expect(String(fixture.creates[0].request_key)).toMatch(/^[A-Za-z0-9_-]{8,100}$/);
      expect(fixture.previews.at(-1)).toEqual({ pay_schedule: { frequency: 'biweekly', first_pay_date: '2027-01-15', pay_date_offset_days: 6 } });
      await expect(page.getByRole('status').getByRole('button', { name: 'Open Lagoon Café' })).toBeVisible();
      await expectNoSidewaysScroll(page);
    });

    test('at the limit it says so, with the number and who to ask, before anything is typed', async ({ page }) => {
      const fixture = newFixture(AT_LIMIT);
      await mockApi(page, fixture);
      await page.goto('/settings/clients');
      await page.getByRole('button', { name: 'Add New Client' }).click();
      const alert = page.getByRole('alert').filter({ hasText: '10 of 10 clients' });
      await expect(alert).toBeVisible();
      await expect(alert).toContainText('Shimizu Technology, your platform administrator');
      await expect(page.getByRole('textbox', { name: /^Client Name/ })).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Create Client' })).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      expect(fixture.creates).toHaveLength(0);
    });

    test('one under the limit, a limit reached while the form is open keeps everything typed', async ({ page }) => {
      const fixture = newFixture();
      fixture.refuseCreate = true;
      await mockApi(page, fixture);
      await page.goto('/settings/clients');
      await page.getByRole('button', { name: 'Add New Client' }).click();
      await expect(page.getByText('Your firm has 9 of 10 clients. You can add 1 more.')).toBeVisible();
      await page.getByRole('textbox', { name: /^Client Name/ }).fill('Lagoon Café');
      await page.getByRole('textbox', { name: 'City' }).fill('Hagåtña');
      await page.getByLabel('First payday').fill('2027-01-15');
      await expect(page.getByRole('region', { name: 'First three paydays' })).toBeVisible();
      await page.getByRole('button', { name: 'Create Client' }).click();
      await expect(page.getByRole('alert').filter({ hasText: '10 of 10 clients' })).toBeVisible();
      await expect(page.getByRole('textbox', { name: /^Client Name/ })).toHaveValue('Lagoon Café');
      await expect(page.getByRole('textbox', { name: 'City' })).toHaveValue('Hagåtña');
      await expect(page.getByLabel('First payday')).toHaveValue('2027-01-15');
      expect(fixture.creates).toHaveLength(1);
    });

    test('with paydays skipped, the client is saved without a schedule and its paydays are still to do', async ({ page }) => {
      const fixture = newFixture();
      await mockApi(page, fixture);
      await page.goto('/settings/clients');
      await page.getByRole('button', { name: 'Add New Client' }).click();
      await page.getByRole('textbox', { name: /^Client Name/ }).fill('Lagoon Café');
      await page.getByRole('radio', { name: 'I don’t know yet' }).check();
      await expect(page.getByText(/saved without paydays/)).toBeVisible();
      await page.getByRole('button', { name: 'Create Client' }).click();
      await expect(page.getByText('Lagoon Café added')).toBeVisible();
      await expect(page.getByText(/Paydays are still to do/)).toBeVisible();
      expect(fixture.creates).toHaveLength(1);
      expect(fixture.creates[0]).not.toHaveProperty('pay_schedule');
      expect(fixture.previews).toHaveLength(0);
    });

    test('Activity history filters by client and worker, keeps them in the link, and fits the screen', async ({ page }) => {
      const fixture = newFixture();
      await mockApi(page, fixture);
      // A link a coworker sent: the client and the worker's older record.
      await page.goto('/settings/audit-logs?company_id=7&employee_id=30');
      await expect(page.getByLabel('Client', { exact: true })).toHaveValue('7');
      await expect(page.getByLabel('Worker', { exact: true })).toHaveValue('31');
      await expect.poll(() => fixture.auditQueries.at(-1)?.get('employee_id')).toBe('30');
      expect(fixture.auditQueries.at(-1)?.get('company_id')).toBe('7');
      await expect(page.getByText('Pay rate: $18.00 → $20.00 · starts Dec 1, 2026').filter({ visible: true }).first()).toBeVisible();

      await page.getByLabel('Worker', { exact: true }).selectOption('12');
      await expect(page).toHaveURL(/employee_id=12/);
      await expect(page).toHaveURL(/company_id=7/);
      await page.getByLabel('Worker', { exact: true }).selectOption('');
      await expect(page).not.toHaveURL(/employee_id=/);
      await expect(page.getByText('Updated employee details and their mailing address for year-end forms').filter({ visible: true }).first()).toBeVisible();

      if (width === 1280) {
        const table = page.getByRole('table');
        await expect(table).toBeVisible();
        for (const column of ['When and who', 'What happened', 'Client']) {
          await expect(table.getByRole('columnheader', { name: column })).toBeVisible();
        }
        const clipped = await table.evaluate((element) => {
          const scroller = element.parentElement!;
          return scroller.scrollWidth > scroller.clientWidth;
        });
        expect(clipped).toBe(false);
      } else {
        await expect(page.getByRole('table')).toBeHidden();
        await expect(page.getByText('Ada Perez').filter({ visible: true }).first()).toBeVisible();
      }
      await expectNoSidewaysScroll(page);

      // Changing the client clears the worker; the link follows.
      await page.getByLabel('Client', { exact: true }).selectOption('8');
      await expect(page).toHaveURL(/company_id=8/);
      await expect(page.getByText('Updated client settings').filter({ visible: true }).first()).toBeVisible();
    });
  });
}

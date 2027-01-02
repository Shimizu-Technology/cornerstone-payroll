import { expect, test, type Page, type Route } from '@playwright/test';

// The activity log says what changed, who did it, when, and from where, without
// opening an entry. Every API call is mocked; all names and amounts are made up.
// ACTIVITY_LOG_SHOTS=<folder> also saves pictures of each width.

const owner = { id: 1, email: 'owner@example.test', name: 'Marisol Owner', role: 'org_admin', organization_id: 1, company_id: 7, capabilities: ['payroll_operations', 'manage_users', 'view_audit_history'] };
const companies = [{
  id: 7, name: 'Harbor Bakery', active: true, pay_frequency: 'biweekly', active_employees: 4, total_employees: 6, payroll_environment: 'live',
  workspace_can_write: true, client_capabilities: ['manage_client_configuration', 'manage_employee_status'],
}];

const base = {
  record_type: 'employees', record_id: 31, user_id: 1, user_name: 'Marisol Owner', actor_email: 'owner@example.test', actor_role: 'org_admin',
  actor_type: 'staff_user', event_category: 'activity', subject_name: null, organization_id: 1, organization_name: 'Sample Firm', company_id: 7,
  company_name: 'Harbor Bakery', user_agent: 'Sample browser', written_from: null, ip_address: '192.0.2.10',
};
const line = (label: string, before: string | null, after: string | null, hidden = false) => ({ label, before, after, hidden });

const LOGS = [
  { ...base, id: 201, action: 'employee_wage_rates#update', display_action: 'Marisol Owner updated employee wage rates', display_subject: 'Bo Tamura', summary: '',
    request_id: 'request-201', created_at: '2026-12-31T02:05:00Z', metadata: { changed_fields: ['rate'], response_status: 200 },
    changes: { groups: [{ record: 'Bo Tamura · Pay rate Regular', event: 'Changed', changes: [line('Pay rate', '15.00', '16.00')] }], notes: [] } },
  { ...base, id: 202, action: 'employees#update', display_action: 'Marisol Owner updated Ada Perez', display_subject: 'Ada Perez', summary: '', record_id: 11,
    request_id: 'request-202', created_at: '2026-12-31T01:40:00Z', metadata: { changed_fields: ['department_id', 'city', 'ssn_encrypted'], response_status: 200 },
    changes: { groups: [{ record: 'Employee Ada Perez', event: 'Changed', changes: [
      line('Department', 'Kitchen', 'Front desk'), line('City', 'Hagåtña', 'Dededo'), line('Hire date', 'Jan 5, 2026', 'Feb 9, 2026'),
      line('Phone', 'blank', '671-555-0100'), line('Social Security number', null, null, true)] }], notes: [] } },
  { ...base, id: 203, action: 'client_documents#destroy', display_action: 'Marisol Owner deleted a file', display_subject: 'Sample lease', summary: '', record_type: 'client_documents',
    request_id: 'request-203', created_at: '2026-12-30T23:15:00Z', metadata: { response_status: 204 },
    changes: { groups: [{ record: 'File Sample lease', event: 'Removed', changes: [line('Title', 'Sample lease', null), line('Category', 'Other', null)] }], notes: [] } },
  { ...base, id: 204, action: 'pay_periods#commit', display_action: 'Payroll job processed payroll for Dec 13 – Dec 26, 2026', display_subject: 'Dec 13 – Dec 26, 2026', summary: '',
    record_type: 'pay_periods', user_id: null, user_name: 'Payroll job', actor_type: 'system_job', actor_role: null, actor_email: null, request_id: null,
    written_from: 'Background work started by Marisol Owner', created_at: '2026-12-30T22:00:00Z', metadata: {},
    changes: { groups: [{ record: 'Pay period no. 18', event: 'Changed', changes: [line('Status', 'Approved', 'Committed')] }], notes: ['Recalculated: 142 paychecks'] } },
  { ...base, id: 205, action: 'timekeeping_worker_assignment#assign', display_action: 'Release operator set up a worker', display_subject: 'Bo Tamura', summary: '', user_id: null,
    user_name: 'Release operator', actor_type: 'operator', actor_role: 'operator', actor_email: null, ip_address: null, user_agent: null, request_id: null,
    written_from: 'Run by an operator, not from the app', created_at: '2026-12-30T21:00:00Z', metadata: {},
    changes: { groups: [{ record: 'Bo Tamura · Schedule and site setup', event: 'Added', changes: [line('Schedule', null, 'Early shift')] }], notes: [] } },
  { ...base, id: 206, action: 'pay_periods#recalculate', display_action: 'Marisol Owner recalculated payroll', display_subject: 'Dec 13 – Dec 26, 2026', summary: '',
    record_type: 'pay_periods', ip_address: null, request_id: null, created_at: '2026-12-30T20:00:00Z', metadata: {}, changes: { groups: [], notes: ['Recalculated: 45 paychecks'] } },
];

const json = (route: Route, body: unknown) => route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify(body) });

async function mockApi(page: Page) {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/auth/me') return json(route, { user: owner });
    if (path === '/companies') return json(route, { companies, current_company_id: 7, can_switch_company: true });
    if (path === '/admin/audit_logs') return json(route, { data: LOGS, meta: { current_page: 1, total_pages: 1, total_count: LOGS.length, per_page: 50 } });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
}

for (const width of [1280, 390]) {
  test(`every entry says what changed, who, when and from where at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    await mockApi(page);
    await page.goto('/settings/audit-logs?company_id=7');
    const entry = (text: string) => page.getByRole('listitem').filter({ has: page.getByRole('button', { name: text }) });
    const open = async (text: string) => { await entry(text).getByRole('button', { name: text }).click(); return entry(text); };

    const rate = entry('updated employee wage rates');
    await expect(rate).toBeVisible();
    if (process.env.ACTIVITY_LOG_SHOTS) {
      await rate.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${process.env.ACTIVITY_LOG_SHOTS}/${width}-log.png`, fullPage: true });
      if (process.env.ACTIVITY_LOG_SHOTS_ONLY) return;
    }

    // Nothing is opened: the line itself says who did what, and the change.
    await expect(rate).toContainText('Marisol Owner');
    await expect(rate).toContainText(/Pay rate: 15\.00.*16\.00/);
    await expect(rate).not.toContainText('IP 192.0.2.10');
    // Opened, it also says for whom, when and from where.
    await open('updated employee wage rates');
    await expect(rate).toContainText('Bo Tamura · Pay rate Regular');
    await expect(rate).toContainText('IP 192.0.2.10');
    await expect(rate).toContainText('Dec 31, 2026');

    const employee = entry('updated Ada Perez');
    await expect(employee).toContainText(/Department: Kitchen.*Front desk/);
    await expect(await open('deleted a file')).toContainText('Sample lease');
    const processed = await open('processed payroll');
    await expect(processed).toContainText('Background work started by Marisol Owner · IP 192.0.2.10');
    await expect(processed).toContainText('Recalculated: 142 paychecks');
    await expect(await open('set up a worker')).toContainText('Run by an operator, not from the app');
    const recalculated = await open('recalculated payroll');
    await expect(recalculated).toContainText('Recalculated: 45 paychecks');
    await expect(recalculated).toContainText('Origin not recorded');

    // Opening one shows the rest, private values only named.
    await open('updated Ada Perez');
    const details = employee.getByRole('region', { name: 'What changed' });
    await expect(details).toContainText('Social Security number changed');
    await expect(details).toContainText(/Phone: blank.*671-555-0100/);
    if (process.env.ACTIVITY_LOG_SHOTS) await page.screenshot({ path: `${process.env.ACTIVITY_LOG_SHOTS}/${width}-entry-open.png`, fullPage: true });

    const { scrollWidth, innerWidth } = await page.evaluate(() => ({ scrollWidth: document.documentElement.scrollWidth, innerWidth: window.innerWidth }));
    expect(scrollWidth).toBeLessThanOrEqual(innerWidth);
  });
}

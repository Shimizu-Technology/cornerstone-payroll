import { expect, test, type Page, type Route } from '@playwright/test';
import { w4FieldHelp as w4Help } from '../src/lib/w4-field-help';

// Lane 3 (payroll usability): an approval-first client adds a new hire with a
// payment method, sees who has it, and finds a former employee's dates. All
// data is fictional and every API call is mocked.
const companyId = 98;
const firm = 'Tasa Bookkeeping';
const employeesPath = `/companies/${companyId}/employees`;

function json(route: Route, body: unknown, status = 200) {
  return route.fulfill({ status, json: body });
}

const person = (id: number, first: string, last: string, extra: Record<string, unknown> = {}) => ({
  id, company_id: companyId, first_name: first, last_name: last, employment_type: 'hourly', salary_type: 'annual',
  status: 'active', pay_frequency: 'biweekly', pay_rate: 12.5, payment_delivery_method: 'paper_check',
  hire_date: '2025-03-01', termination_date: null, wage_rates: [], ...extra,
});

const staff = [
  person(601, 'Wren', 'Okabe', { status: 'inactive', portal_pending_approval: true, new_hire_approval_state: 'waiting', pay_rate: 0, payment_delivery_method: null }),
  person(604, 'Sage', 'Rivera', { status: 'inactive', portal_pending_approval: true, new_hire_approval_state: 'not_approved', pay_rate: 0, payment_delivery_method: null }),
  person(605, 'Ione', 'Rest', { status: 'inactive' }),
  person(602, 'Noel', 'Tamar'),
  person(603, 'Mia', 'Larkspur', { status: 'terminated', termination_date: '2026-11-27', last_worked_on: '2026-11-24' }),
  ...['Ari', 'Bex', 'Cato', 'Dov', 'Esme', 'Fynn', 'Gale', 'Hollis', 'Ines', 'Jory', 'Kit', 'Lume', 'Mavi', 'Nico']
    .map((first, index) => person(610 + index, first, 'Sample')),
];

async function newHireFixture(page: Page, onCreate?: (employee: Record<string, unknown>) => void) {
  const company = { id: companyId, name: 'Harbor Finch Kitchen', organization_name: firm, active: true, pay_frequency: 'biweekly',
    employee_lifecycle_mode: 'approval_first', payroll_environment: 'live', workspace_can_write: true, portal_payroll_files_enabled: true };
  await page.route('**/api/v1/**', (route) => json(route, { data: [], pay_stubs: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 50 } }));
  await page.route('**/api/v1/cable_ticket', (route) => json(route, { ticket: 'synthetic-ticket', expires_in: 60 }));
  await page.routeWebSocket(/\/cable\?ticket=/, (socket) => {
    socket.send(JSON.stringify({ type: 'welcome' }));
    socket.onMessage((payload) => {
      const message = JSON.parse(payload.toString());
      if (message.command === 'subscribe') socket.send(JSON.stringify({ type: 'confirm_subscription', identifier: message.identifier }));
    });
  });
  await page.route('**/api/v1/auth/me**', (route) => json(route, { user: {
    id: 51, email: 'manager@example.test', name: 'Sloane Fixture', role: 'client', client_access_level: 'manager',
    company_id: companyId, company_name: company.name, organization_name: firm, home_company_id: companyId, assigned_company_ids: [companyId],
  } }));
  await page.route('**/api/v1/companies', (route) => json(route, { companies: [company], current_company_id: companyId }));
  await page.route('**/api/v1/client/employee_intake_settings**', (route) => json(route, { data: { enabled: false } }));
  // The new hire's request, which Change requests opens after the save.
  await page.route('**/api/v1/client/employee_change_requests/77', (route) => json(route, { data: {
    id: 77, status: 'pending', request_kind: 'create', employee_id: staff[0].id, employee_name: 'Wren Okabe',
    requested_by_id: 51, requested_by_name: 'Sloane Fixture', created_at: '2026-12-30T00:00:00Z', updated_at: '2026-12-30T00:00:00Z',
  } }));
  await page.route('**/api/v1/client/employees**', (route) => {
    const url = new URL(route.request().url());
    if (route.request().method() === 'POST') {
      const { employee } = route.request().postDataJSON();
      onCreate?.(employee);
      return json(route, {
        data: { ...staff[0], first_name: employee.first_name, last_name: employee.last_name },
        change_request: { id: 77, status: 'pending', request_kind: 'create' },
        message: `${employee.first_name} ${employee.last_name} is saved and waiting for approval. ${firm} has it now and will approve it. There's nothing else you need to do.`,
      }, 201);
    }
    const match = url.pathname.match(/employees\/(\d+)$/);
    if (match) return json(route, { data: staff.find((row) => row.id === Number(match[1])) });
    const search = (url.searchParams.get('search') || '').toLowerCase();
    // Same rule as the real API: status=active means active only, unless the
    // Employees page asks for new hires too (include_new_hires=true).
    const status = url.searchParams.get('status');
    const withNewHires = status === 'active' && url.searchParams.get('include_new_hires') === 'true';
    const data = staff.filter((row) => (!status || row.status === status
      || (withNewHires && row.status === 'inactive' && row.portal_pending_approval))
      && `${row.first_name} ${row.last_name}`.toLowerCase().includes(search));
    return json(route, { data, meta: { current_page: 1, total_pages: 1, total_count: data.length, per_page: 50 } });
  });
}

test('an approval-first new hire sends its payment method and says who has it', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  let sent: Record<string, unknown> | undefined;
  await newHireFixture(page, (employee) => { sent = employee; });
  await page.goto(`${employeesPath}/new`);

  const method = page.getByLabel('How this employee is paid');
  await expect(method).toBeEnabled();
  await expect(page.getByText(`Sent to ${firm} with the rest of this new hire for approval.`)).toBeVisible();
  await expect(page.getByLabel('Salary Type')).toHaveCount(0);
  await method.selectOption('paper_check');

  const box = (name: RegExp) => page.getByRole('textbox', { name });
  await box(/^First Name/).fill('Wren');
  await box(/^Last Name/).fill('Okabe');
  await box(/^Social Security Number/).fill('900112233');
  await box(/^Re-enter Social Security Number/).fill('900112233');
  await box(/^Date of Birth/).fill('1994-02-03');
  await box(/^Hire Date/).fill('2026-12-20');
  const rateLabel = box(/^Rate Label/);
  if (await rateLabel.count()) await rateLabel.fill('Regular');
  await box(/^Hourly Rate|^Pay Rate/).first().fill('9.25');
  await box(/^Address Line 1/).fill('12 Sample Way');
  await box(/^City/).fill('Hagåtña');
  await box(/^State/).fill('GU');
  await box(/^ZIP Code/).fill('96910');
  await box(/^Effective date/).fill('2026-12-20');
  await expect(page.getByText(w4Help.filing_status)).toBeVisible();
  await page.getByRole('button', { name: /Create Employee|Save employee/ }).click();

  // In the page, in place of the server's "nothing else you need to do": a hire who worked needs their hours sent.
  const saved = page.locator('[data-new-hire-saved]');
  await expect(saved).toHaveText(`Wren Okabe was saved for ${firm} to review. If they already worked, their hours still need to be sent.Open Pay period files`);
  await expect(page.getByText(/nothing else you need to do/)).toHaveCount(0);
  await expect(saved.getByRole('link', { name: 'Open Pay period files' })).toHaveAttribute('href', '/payroll-files');
  // Said once: no notification with the same words.
  await expect(page.getByText(/Wren Okabe was saved for/)).toHaveCount(1);
  expect(sent).toMatchObject({ first_name: 'Wren', employment_type: 'hourly', payment_delivery_method: 'paper_check' });
});

test('the Employees list says who is waiting, keeps every letter, and its header stays solid', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 720 });
  await newHireFixture(page);
  await page.goto(employeesPath);

  const table = page.getByRole('table');
  await expect(table.getByText('Waiting for approval')).toBeVisible();
  await expect(table.getByText('Not approved')).toBeVisible();
  await expect(table.getByText('Inactive')).toHaveCount(0);
  await expect(table.getByRole('button', { name: 'Ione Rest' })).toHaveCount(0);

  const headerBackgrounds = await table.locator('thead th').evaluateAll((cells) => cells.map((cell) => getComputedStyle(cell).backgroundColor));
  expect(headerBackgrounds.every((color) => color !== 'rgba(0, 0, 0, 0)' && color !== 'transparent')).toBe(true);
  const headerTops = await table.locator('thead th').evaluateAll((cells) => cells.map((cell) => Math.round(cell.getBoundingClientRect().top)));
  expect(new Set(headerTops).size).toBe(1);
  const labelCenters = await table.locator('thead th > *').evaluateAll((labels) => labels.map((label) => {
    const box = label.getBoundingClientRect();
    return Math.round(box.top + box.height / 2);
  }));
  expect(Math.max(...labelCenters) - Math.min(...labelCenters)).toBeLessThanOrEqual(1);

  const search = page.getByRole('textbox', { name: 'Search employees' });
  await search.pressSequentially('Noel Tamar', { delay: 15 });
  await expect(search).toHaveValue('Noel Tamar');
  await expect(page).toHaveURL(/search=Noel\+Tamar/);
  await expect(table.getByRole('button', { name: 'Noel Tamar' })).toBeVisible();
  await expect(search).toHaveValue('Noel Tamar');
});

test('a former employee shows their dates and an active one shows how to report a leaver', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await newHireFixture(page);

  await page.goto(`${employeesPath}/603/overview`);
  await expect(page.getByText(/Employment ended\s*Nov 27, 2026/)).toBeVisible();
  await expect(page.getByText(/Last day worked\s*Nov 24, 2026/)).toBeVisible();
  await expect(page.getByText('Someone left?')).toHaveCount(0);

  await page.goto(`${employeesPath}/604/overview`);
  await expect(page.getByText('Not approved', { exact: true })).toBeVisible();
  await expect(page.getByText(`${firm} didn't approve this new hire.`, { exact: false })).toBeVisible();
  await expect(page.getByRole('link', { name: 'See why in Change requests' })).toHaveAttribute('href', '/change-requests');

  await page.goto(`${employeesPath}/601/overview`);
  await expect(page.getByText('Waiting for approval', { exact: true })).toBeVisible();
  await expect(page.getByText(`${firm} has this new hire and will approve it. There's nothing else you need to do.`)).toBeVisible();

  await page.goto(`${employeesPath}/602/overview`);
  await expect(page.getByRole('link', { name: `Message ${firm} with their last day.` })).toHaveAttribute('href', '/messages');
  await expect(page.getByText('Employment ended')).toHaveCount(0);
});

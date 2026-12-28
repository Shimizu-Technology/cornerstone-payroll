import { expect, test, type Page } from '@playwright/test';
import { serveFonts } from './helpers/google-fonts';

// Saved payees & templates (Checks & payments Phase D) against a mocked API with
// made-up data: list, add (including a name that is already saved), deactivate
// refusals, templates grouped by payee, and a phone layout with no sideways scroll.

type Payee = { id: number; name: string; default_check_type: string | null; active: boolean; deactivated_at: string | null; lock_version: number; created_at: string; updated_at: string };
type Template = {
  id: number; name: string; check_payee_id: number; check_type: string; payment_period_type: string;
  memo_pattern: string | null; default_description: string | null; active: boolean; deactivated_at: string | null; lock_version: number;
};

const stamp = '2026-12-01T00:00:00Z';
// The template form's memo example uses today's Guam date: pin it so "the last full month" is always November 2026.
const GUAM_NOW = new Date('2026-12-18T09:00:00+10:00');

async function mockApi(page: Page, { canManage = true } = {}) {
  await page.clock.setFixedTime(GUAM_NOW);
  await serveFonts(page);
  const payees: Payee[] = [
    { id: 1, name: 'Treasurer of Guam', default_check_type: 'grt', active: true, deactivated_at: null, lock_version: 0, created_at: stamp, updated_at: stamp },
    { id: 2, name: 'Island Power Co', default_check_type: 'vendor', active: true, deactivated_at: null, lock_version: 0, created_at: stamp, updated_at: stamp },
    { id: 3, name: 'Old Harbor Supply', default_check_type: null, active: false, deactivated_at: '2026-11-02T00:00:00Z', lock_version: 0, created_at: stamp, updated_at: stamp },
  ];
  const templates: Template[] = [
    { id: 10, name: 'GRT monthly', check_payee_id: 1, check_type: 'grt', payment_period_type: 'month', memo_pattern: '{Month} {Year} GRT', default_description: 'Gross receipts tax', active: true, deactivated_at: null, lock_version: 0 },
  ];
  const calls: { method: string; path: string; body: unknown }[] = [];
  const templatePayload = (template: Template) => {
    const payee = payees.find((item) => item.id === template.check_payee_id)!;
    return {
      ...template, payee_name: payee.name, payee_active: payee.active,
      memo_example: template.memo_pattern?.replace('{Month}', 'November').replace('{Quarter}', 'Q3').replace('{Year}', '2026') ?? null,
      created_at: stamp, updated_at: stamp,
    };
  };
  const payeePayload = (payee: Payee) => ({
    ...payee, active_template_count: templates.filter((template) => template.active && template.check_payee_id === payee.id).length,
  });

  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const body = method === 'GET' ? null : request.postDataJSON();
    if (path.includes('check_pay')) calls.push({ method, path, body });

    if (path === '/auth/me') {
      return route.fulfill({ json: { user: {
        id: 3, email: 'staff@example.test', name: 'Example Staff', role: 'admin', organization_id: 1, organization_name: 'Example Firm',
        company_id: 1, company_name: 'Example Client Co', home_company_id: 1, assigned_company_ids: [1],
        capabilities: ['payroll_operations', 'use_printer_profiles', ...(canManage ? ['manage_client_check_settings'] : [])],
      }, roles: { staff: true, client: false, employee_links_count: 0 } } });
    }
    if (path === '/companies') {
      return route.fulfill({ json: {
        companies: [{ id: 1, name: 'Example Client Co', active: true, pay_frequency: 'biweekly', active_employees: 4, total_employees: 4, payroll_environment: 'live',
          client_capabilities: canManage ? ['manage_client_check_settings'] : [] }],
        current_company_id: 1, can_switch_company: false,
      } });
    }
    if (path === '/admin/check_payees' && method === 'GET') {
      return route.fulfill({ json: { check_payees: payees.map(payeePayload), can_manage: canManage } });
    }
    if (path === '/admin/check_payees' && method === 'POST') {
      const name = String((body as { check_payee: { name: string } }).check_payee.name).replace(/\s+/g, ' ').trim();
      const existing = payees.find((payee) => payee.name.toLowerCase() === name.toLowerCase());
      if (existing?.active) return route.fulfill({ json: { check_payee: payeePayload(existing), existing: true } });
      if (existing) return route.fulfill({ status: 422, json: { errors: ['Name belongs to a deactivated saved payee; reactivate it instead'] } });
      const created = { id: 100 + payees.length, name, default_check_type: (body as { check_payee: { default_check_type: string | null } }).check_payee.default_check_type, active: true, deactivated_at: null, lock_version: 0, created_at: stamp, updated_at: stamp };
      payees.push(created);
      return route.fulfill({ status: 201, json: { check_payee: payeePayload(created), existing: false } });
    }
    const payeeUpdate = path.match(/^\/admin\/check_payees\/(\d+)$/);
    if (payeeUpdate && method === 'PATCH') {
      const payee = payees.find((item) => item.id === Number(payeeUpdate[1]))!;
      const input = (body as { check_payee: Partial<Payee> }).check_payee;
      if (input.lock_version !== payee.lock_version) {
        return route.fulfill({ status: 409, json: { code: 'stale_object', error: 'Someone else changed this saved payee since you opened it. Nothing was saved. Review the latest saved details before trying again.', check_payee: payeePayload(payee) } });
      }
      Object.assign(payee, input, { lock_version: payee.lock_version + 1 });
      return route.fulfill({ json: { check_payee: payeePayload(payee) } });
    }
    const payeeAction = path.match(/^\/admin\/check_payees\/(\d+)\/(deactivate|reactivate)$/);
    if (payeeAction) {
      const payee = payees.find((item) => item.id === Number(payeeAction[1]))!;
      const lockVersion = (body as { lock_version?: number } | null)?.lock_version;
      if (lockVersion !== payee.lock_version) {
        return route.fulfill({ status: 409, json: { code: 'stale_object', error: 'Someone else changed this saved payee since you opened it. Nothing was saved. Review the latest saved details before trying again.', check_payee: payeePayload(payee) } });
      }
      const using = templates.filter((template) => template.active && template.check_payee_id === payee.id);
      if (payeeAction[2] === 'deactivate' && using.length) {
        return route.fulfill({ status: 422, json: { errors: [`Deactivate the templates that use this payee first: ${using.map((t) => t.name).join(', ')}`] } });
      }
      payee.active = payeeAction[2] === 'reactivate';
      payee.deactivated_at = payee.active ? null : '2026-12-18T00:00:00Z';
      payee.lock_version += 1;
      return route.fulfill({ json: { check_payee: payeePayload(payee) } });
    }
    if (path === '/admin/check_payment_templates' && method === 'GET') {
      return route.fulfill({ json: { check_payment_templates: templates.map(templatePayload), memo_placeholders: ['{Month}', '{Quarter}', '{Year}'], can_manage: canManage } });
    }
    if (path === '/admin/check_payment_templates' && method === 'POST') {
      const input = (body as { check_payment_template: Omit<Template, 'id' | 'active' | 'deactivated_at' | 'lock_version'> }).check_payment_template;
      const created: Template = { ...input, id: 200 + templates.length, active: true, deactivated_at: null, lock_version: 0, memo_pattern: input.memo_pattern || null, default_description: input.default_description || null };
      templates.push(created);
      return route.fulfill({ status: 201, json: { check_payment_template: templatePayload(created) } });
    }
    const prefill = path.match(/^\/admin\/check_payment_templates\/(\d+)\/prefill$/);
    if (prefill) {
      const template = templates.find((item) => item.id === Number(prefill[1]))!;
      const payee = payees.find((item) => item.id === template.check_payee_id)!;
      const params = new URL(request.url()).searchParams;
      const month = Number(params.get('tax_month') || 11);
      const year = Number(params.get('tax_year') || 2026);
      const monthName = new Date(Date.UTC(year, month - 1, 1)).toLocaleString('en-US', { month: 'long', timeZone: 'UTC' });
      return route.fulfill({ json: { prefill: {
        check_payment_template_id: template.id, check_payee_id: payee.id, payable_to: payee.name, check_type: template.check_type,
        payment_period_type: template.payment_period_type, tax_year: year, tax_month: month, tax_quarter: null,
        memo: template.memo_pattern?.replace('{Month}', monthName).replace('{Year}', String(year)) ?? null,
        description: template.default_description, period_defaulted: !params.get('tax_month'),
      } } });
    }
    return route.fulfill({ json: {} });
  });
  return calls;
}

test('staff manage saved payees and templates', async ({ page }) => {
  const calls = await mockApi(page);
  await page.goto('/checks-payments/saved-payees');
  await expect(page.getByRole('heading', { name: 'Saved payees & templates' })).toBeVisible();
  const list = page.getByRole('region', { name: 'Saved payees' });
  await expect(list.getByText('Treasurer of Guam')).toBeVisible();
  await expect(list.getByText('Old Harbor Supply')).toHaveCount(0);

  // A name that is already saved selects the existing payee instead of adding a second one.
  await page.getByRole('button', { name: 'Add payee' }).click();
  await page.getByRole('dialog').getByLabel('Name').fill('treasurer of guam');
  await page.getByRole('dialog').getByRole('button', { name: 'Add payee' }).click();
  await expect(page.getByText('“Treasurer of Guam” is already a saved payee, so nothing new was added.', { exact: false })).toBeVisible();
  await expect(page.getByRole('dialog')).toHaveCount(0);

  // A payee its templates still use can't be deactivated: the dialog says why, offers no Deactivate, and links to them.
  await page.getByRole('button', { name: 'Deactivate Treasurer of Guam' }).click();
  const inUse = page.getByRole('dialog');
  await expect(inUse.getByText('You can’t deactivate this payee yet. 1 active template uses it.', { exact: false })).toBeVisible();
  await expect(inUse.getByRole('button', { name: 'Deactivate' })).toBeDisabled();
  await inUse.getByRole('button', { name: 'Close' }).click();
  await expect(page.getByRole('dialog')).toHaveCount(0);
  expect(calls.filter((call) => call.path.endsWith('/deactivate'))).toHaveLength(0);
  // Its link goes to that payee's templates, and focus lands on the Templates tab.
  await page.getByRole('button', { name: 'Deactivate Treasurer of Guam' }).click();
  await page.getByRole('dialog').getByRole('button', { name: 'Show the template' }).click();
  await expect(page.getByRole('dialog')).toHaveCount(0);
  await expect(page.getByRole('tab', { name: /Templates/ })).toBeFocused();
  await expect(page.getByRole('combobox', { name: /^Payee/ })).toHaveValue('1');
  await page.getByRole('combobox', { name: /^Payee/ }).selectOption('');
  await page.getByRole('tab', { name: /Payees/ }).click();
  // The template count goes to that payee's templates.
  await list.getByRole('button', { name: 'Show 1 template for Treasurer of Guam' }).click();
  await expect(page).toHaveURL(/view=templates/);
  await expect(page.getByRole('combobox', { name: /^Payee/ })).toHaveValue('1');
  await expect(page.getByText('GRT monthly')).toBeVisible();
  await page.getByRole('tab', { name: /Payees/ }).click();

  // Deactivated payees show on request and can come back.
  await page.getByRole('button', { name: 'Show deactivated' }).click();
  await page.getByRole('button', { name: 'Reactivate Old Harbor Supply' }).click();
  await expect(page.getByText('Old Harbor Supply reactivated.')).toBeVisible();

  // Templates: grouped by payee, memo pattern and its example shown; add one with an inline new payee.
  await page.getByRole('tab', { name: /Templates/ }).click();
  await expect(page).toHaveURL(/view=templates/);
  await expect(page.getByText('{Month} {Year} GRT')).toBeVisible();
  await expect(page.getByText('→ November 2026 GRT')).toBeVisible();
  await page.getByRole('button', { name: 'Add template' }).click();
  const dialog = page.getByRole('dialog');
  await dialog.getByLabel('Template name').fill('Water bill');
  await dialog.getByRole('combobox', { name: 'Payee' }).fill('Harbor Water Works');
  await dialog.getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }).click();
  await expect(dialog.getByText('Added “Harbor Water Works” to saved payees.')).toBeVisible();
  await dialog.getByLabel('Payment type').selectOption('vendor');
  // The payee keeps the type it was added with; the form says so instead of changing it.
  await expect(dialog.getByText('Harbor Water Works keeps the default type it was added with (GRT). Change it on the Payees tab if needed.')).toBeVisible();
  await dialog.getByLabel('Period').selectOption('month');
  // Placeholders go in with the Insert chips; the rest is typed.
  await dialog.getByRole('button', { name: 'Insert {Month}' }).click();
  await dialog.getByRole('button', { name: 'Insert {Year}' }).click();
  await expect(dialog.getByLabel('Memo pattern')).toBeFocused();
  await page.keyboard.type(' water');
  await expect(dialog.getByLabel('Memo pattern')).toHaveValue('{Month} {Year} water');
  await expect(dialog.getByText('Example for November: November 2026 water')).toBeVisible();
  await dialog.getByRole('button', { name: 'Add template' }).click();
  await expect(page.getByText('Saved template Water bill.')).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Harbor Water Works' })).toBeVisible();

  const created = calls.find((call) => call.method === 'POST' && call.path === '/admin/check_payment_templates');
  expect(created?.body).toMatchObject({ check_payment_template: { name: 'Water bill', check_type: 'vendor', payment_period_type: 'month', memo_pattern: '{Month} {Year} water' } });
  // The payee added from the form was saved with the type shown then, and saving the template never wrote to it.
  const addedPayee = calls.find((call) => call.method === 'POST' && call.path === '/admin/check_payees' && JSON.stringify(call.body).includes('Harbor Water Works'));
  expect(addedPayee?.body).toEqual({ check_payee: { name: 'Harbor Water Works', default_check_type: 'grt' } });
  expect(calls.filter((call) => call.method === 'PATCH' && call.path.startsWith('/admin/check_payees/'))).toHaveLength(0);
});

test('read-only staff see the lists without write controls', async ({ page }) => {
  await mockApi(page, { canManage: false });
  await page.goto('/checks-payments/saved-payees');
  await expect(page.getByText('Treasurer of Guam')).toBeVisible();
  await expect(page.getByText('Changing them needs client check settings access.')).toBeVisible();
  await expect(page.getByRole('button', { name: /Add payee|Edit |Deactivate / })).toHaveCount(0);
});

test('the phone layout fits 390px with the filters on one scrolling line', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await mockApi(page);
  await page.goto('/checks-payments/saved-payees?view=templates');
  await expect(page.getByText('GRT monthly')).toBeVisible();
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
  const search = await page.getByPlaceholder('Search templates or memos').boundingBox();
  const toggle = await page.getByRole('button', { name: 'Show deactivated' }).boundingBox();
  // One row: the toggle sits beside the search (scrolled into reach), never wrapped below it.
  expect(Math.abs((toggle?.y ?? 0) - (search?.y ?? 0))).toBeLessThan(8);
  await page.getByRole('button', { name: 'Add template' }).click();
  await expect(page.getByRole('dialog')).toBeVisible();
  const dialogOverflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(dialogOverflow).toBeLessThanOrEqual(0);
  await page.getByRole('dialog').getByRole('button', { name: 'Cancel' }).click();
  await expect(page.getByRole('dialog')).toHaveCount(0);

  // Row actions are 44px touch targets on a phone.
  for (const name of ['Edit GRT monthly', 'Deactivate GRT monthly']) {
    const box = await page.getByRole('button', { name }).boundingBox();
    expect(box?.height ?? 0).toBeGreaterThanOrEqual(44);
  }
});

test('the sidebar marks only Saved payees as the current page', async ({ page }) => {
  await mockApi(page);
  await page.goto('/checks-payments/saved-payees');
  await expect(page.getByRole('heading', { name: 'Saved payees & templates' })).toBeVisible();
  const sidebar = page.getByRole('navigation').filter({ has: page.getByRole('link', { name: 'Saved payees & templates' }) }).first();
  await expect(sidebar.getByRole('link', { name: 'Saved payees & templates' })).toHaveAttribute('aria-current', 'page');
  await expect(sidebar.getByRole('link', { name: 'Payments & check register', exact: true })).not.toHaveAttribute('aria-current', 'page');
});

test('a keyboard user gets focus back on the button that opened a form', async ({ page }) => {
  await mockApi(page);
  await page.goto('/checks-payments/saved-payees');
  const add = page.getByRole('button', { name: 'Add payee' });
  await add.focus();
  await page.keyboard.press('Enter');
  await expect(page.getByRole('dialog').getByLabel('Name')).toBeFocused();
  await page.keyboard.press('Escape');
  await expect(page.getByRole('dialog')).toHaveCount(0);
  await expect(add).toBeFocused();
});

test('the payment pickers fill in from a template and add a payee inline', async ({ page }) => {
  await mockApi(page);
  await page.goto('/');
  await page.addScriptTag({ type: 'module', content: "import { mountPaymentPickersHarness } from '/e2e/fixtures/payment-pickers-harness.tsx'; mountPaymentPickersHarness();" });
  await page.getByLabel('Start from a template').selectOption({ label: 'GRT monthly' });
  await expect(page.getByTestId('harness-memo')).toHaveText('Memo: November 2026 GRT');
  await expect(page.getByRole('combobox', { name: 'Payable to' })).toHaveValue('Treasurer of Guam');
  await page.getByLabel('Month').selectOption({ label: 'October' });
  await expect(page.getByTestId('harness-memo')).toHaveText('Memo: October 2026 GRT');
  // A cleared year stays cleared and the memo waits for a new one.
  await page.getByLabel('Year').fill('');
  await page.getByLabel('Year').blur();
  await expect(page.getByLabel('Year')).toHaveValue('');
  await expect(page.getByTestId('harness-memo')).toHaveText('Memo: —');
  await expect(page.getByText('Enter the month and a 4-digit year to fill in the memo.')).toBeVisible();
  await page.getByLabel('Year').fill('2025');
  await expect(page.getByTestId('harness-memo')).toHaveText('Memo: October 2025 GRT');

  const payee = page.getByRole('combobox', { name: 'Payable to' });
  await payee.fill('Harbor Fuel');
  await page.getByRole('option', { name: 'Add “Harbor Fuel” as a new payee' }).click();
  await expect(page.getByText('Added “Harbor Fuel” to saved payees.')).toBeVisible();
  await expect(page.getByTestId('harness-payee')).toHaveText('Payable to: Harbor Fuel');
});

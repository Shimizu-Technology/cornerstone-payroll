import { expect, test, type Page } from '@playwright/test';

const before = process.env.PERSON_PAGES_BEFORE === '1';
const evidenceDir = process.env.PERSON_PAGES_EVIDENCE;
const companyId = 97;
const employeeId = 81;
const employeePath = `/companies/${companyId}/employees/${employeeId}`;
const displayName = 'Rowan Fixture';
const ssn = '900-70-0144';
const person = {
  id: employeeId, company_id: companyId, first_name: 'Rowan', last_name: 'Fixture', employment_type: 'hourly',
  status: 'active', pay_rate: 16.00, salary_type: 'annual', pay_frequency: 'biweekly', ssn_last_four: '0144',
  hire_date: '2025-01-01', address_line1: '100 Example Way', city: 'Hagatna', state: 'GU', zip: '96910',
  filing_status: 'single', payment_delivery_method: 'direct_deposit', w4_form_version: 2020,
  w4_effective_on: '2025-01-01', w4_source_reference: 'Synthetic W-4',
  wage_rates: [{ id: 42, employee_id: employeeId, label: 'Regular', rate: 16.00, is_primary: true, active: true }],
  default_custom_earnings: [], default_payroll_adjustments: [],
  compensation_history: {
    revision: 'fixture-rate', pay_rate_changes: [], wage_rate_versions: [],
    effective_dates: { today: '2027-01-05', next_uncommitted_period: '2027-01-04', open_payrolls: [] },
  },
};

const paydays = ['2026-12-31', '2026-12-17'].map((pay_date, index) => ({
  key: `native-${index}`, record_type: 'native', pay_date, pay_period_id: 36 + index, payroll_item_id: 70 + index,
  period_description: index ? '11/30/2026 - 12/13/2026' : '12/14/2026 - 12/27/2026',
  hours_worked: 80, overtime_hours: 5, holiday_hours: 0, pto_hours: 0,
  gross_pay: 12500, net_pay: 10200, total_deductions: 2300, payment_method: 'direct_deposit',
  source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
}));

const field = { id: 123, company_id: companyId, owner_employee_id: employeeId, name: 'Uniform allowance', kind: 'addition',
  category: 'other', amount_type: 'fixed', default_amount: 25, tax_treatment: 'taxable_addition', active: true };
const assignment = { id: 99, employee_id: employeeId, payroll_field_definition_id: field.id, payroll_field: field, active: true };

async function mockStaff(page: Page, viewer = false, reveals: unknown[] = []) {
  const writes: { kind: 'employee' | 'pay-item'; payload: unknown }[] = [];
  await page.clock.setFixedTime(new Date('2027-01-05T02:00:00Z'));
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace('/api/v1', '');
    const json = (data: unknown) => route.fulfill({ json: data });
    if (path === '/auth/me') return json({ user: { id: 1, role: viewer ? 'client' : 'manager', name: 'Payroll Fixture',
      company_id: companyId, home_company_id: companyId, assigned_company_ids: [companyId], organization_id: 1,
      client_access_level: viewer ? 'viewer' : null, capabilities: viewer ? [] : ['payroll_operations', 'manage_client_configuration', 'manage_payroll_fields'] } });
    if (path === '/companies') return json({ companies: [{ id: companyId, name: 'Fixture Kitchen', organization_id: 1,
      organization_name: 'Fixture Payroll', active: true, pay_frequency: 'biweekly', workspace_can_write: true,
      client_view_only: viewer, employee_lifecycle_mode: 'approval_first' }], current_company_id: companyId });
    if (path === '/admin/employee_intake_settings') return json({ data: { enabled: false } });
    if (path === `/admin/employees/${employeeId}`) {
      if (request.method() === 'PATCH') writes.push({ kind: 'employee', payload: request.postDataJSON() });
      return json({ data: before ? { ...person, ssn } : person });
    }
    if (path === `/admin/employees/${employeeId}/reveal_tax_id`) {
      reveals.push(request.postDataJSON());
      return json({ data: { field: 'ssn', tax_id: ssn.replace(/\D/g, '') } });
    }
    if (path === `/client/employees/${employeeId}`) return json({ data: person });
    if (path === '/admin/reports/employee_pay_history') return json({ report: {
      history: paydays, summary: { payroll_count: 2, gross_pay: 25000, net_pay: 20400 },
    } });
    if (path === '/admin/payroll_fields') return json({ payroll_fields: [field] });
    if (path === `/admin/employees/${employeeId}/payroll_fields`) return json({ employee_payroll_fields: [assignment] });
    if (path === `/admin/employees/${employeeId}/payroll_fields/${assignment.id}` && request.method() === 'DELETE') {
      writes.push({ kind: 'pay-item', payload: null });
      return json({ employee_payroll_field: { ...assignment, active: false } });
    }
    if (path === `/admin/forms_tracker/${companyId}`) return json({ data: {
      company_id: companyId, rows: [{ employee_id: employeeId, name: displayName, form: 'w4', status: 'paper_on_file',
        status_label: 'Paper on file', review_id: 71, request_line: 'Signed, ready to review', send_block: 'Signed, ready to review' }],
      counts: { w4: 1, w9: 0, never_received: 0 }, setting: { redo_all: false }, app_enabled: true, online_w4_open: false,
      permissions: { staff: true, can_review_w4: true },
    } });
    if (path === '/cable_ticket') return route.fulfill({ status: 503, json: {} });
    return json({ data: [], pay_stubs: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return writes;
}

async function shot(page: Page, name: string) {
  if (!evidenceDir) return;
  await page.screenshot({ path: `${evidenceDir}/${before ? 'before' : 'after'}-${page.viewportSize()?.width}-${name}.png`, animations: 'disabled' });
}

async function noSidewaysScroll(page: Page) {
  const overflow = await page.evaluate(() => Math.max(
    document.documentElement.scrollWidth - window.innerWidth,
    document.querySelector('main')!.scrollWidth - document.querySelector('main')!.clientWidth,
  ));
  expect(overflow).toBeLessThanOrEqual(0);
}

for (const width of [390, 1280]) {
  test.describe(`person pages at ${width}px`, () => {
    test.use({ viewport: { width, height: 900 }, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

    test('pay history keeps the net amount and the record link in view', async ({ page }) => {
      await mockStaff(page);
      await page.goto(`${employeePath}/pay-history`);
      const record = page.getByRole('link', { name: /Open payroll item for Dec 31/ });
      await expect(record).toBeVisible();
      if (width === 390) await record.evaluate((link) => link.scrollIntoView({ block: 'center' }));
      await shot(page, 'staff-pay-history');
      if (before) return;
      await noSidewaysScroll(page);
      const net = page.getByText('$10,200.00', { exact: true }).filter({ visible: true }).first();
      const row = width === 1280 ? page.getByRole('row').filter({ has: record }) : page.getByRole('group', { name: 'Pay history for Dec 31, 2026' });
      if (width === 1280) {
        await expect(page.getByRole('columnheader', { name: 'Hours', exact: true })).toHaveCount(1);
        expect(await page.getByRole('table').evaluate((table) => table.scrollWidth <= table.parentElement!.clientWidth)).toBe(true);
      }
      for (const [control, amount] of [[net, true], [row.getByRole('link', { name: /Open payroll item/ }), false]] as const) {
        const result = await control.evaluate((element, amount) => {
          const range = document.createRange();
          range.selectNodeContents(element);
          const bounds = amount ? range.getBoundingClientRect() : element.getBoundingClientRect();
          const parent = element.closest('table')?.parentElement ?? document.querySelector('main')!;
          const frame = parent.getBoundingClientRect();
          return { text: element.textContent, left: bounds.left, right: bounds.right, frameLeft: frame.left,
            frameRight: Math.min(frame.right, innerWidth), lines: amount ? range.getClientRects().length : 1 };
        }, amount);
        expect(result.left, `${result.text} left edge`).toBeGreaterThanOrEqual(result.frameLeft);
        expect(result.right, `${result.text} right edge`).toBeLessThanOrEqual(result.frameRight);
        expect(result.lines, `${result.text} line count`).toBe(1);
      }
    });

    test('the overview dates its totals and pay setup names the hourly unit', async ({ page }) => {
      await mockStaff(page);
      await page.goto(employeePath);
      await expect(page.getByText('Paid since Dec 17, 2026')).toBeVisible();
      await page.getByText('Paid since Dec 17, 2026').evaluate((label) => label.scrollIntoView({ block: 'center' }));
      await shot(page, 'staff-person');
      if (!before) await expect(page.getByText('Before taxes and deductions, through Dec 31, 2026', { exact: true })).toHaveCount(1);
      await page.getByRole('link', { name: 'Pay setup', exact: true }).click();
      const setup = page.getByText('Payroll setup', { exact: true });
      await setup.evaluate((label) => label.scrollIntoView({ block: 'center' }));
      await shot(page, 'staff-pay-setup');
      if (before) return;
      await expect(page.getByText('$16.00 an hour', { exact: true })).toBeVisible();
      await expect(page.getByText('Salary treatment', { exact: true })).toHaveCount(0);
      await noSidewaysScroll(page);
    });

    test('employee details wait for Update and pay items save in their own section', async ({ page }) => {
      const reveals: unknown[] = [];
      const writes = await mockStaff(page, false, reveals);
      await page.goto(`${employeePath}/edit`);
      const taxId = page.locator('#employee-field-4');
      await expect(taxId).toBeVisible();
      await shot(page, 'staff-edit');
      if (!before) {
        await expect(page.getByRole('heading', { level: 1, name: `Edit ${displayName}` })).toBeVisible();
        await expect(taxId).toHaveValue('•••-••-0144');
        await page.getByRole('button', { name: 'Show Social Security number' }).focus();
        expect(reveals).toEqual([]);
        await page.keyboard.press('Enter');
        await expect(taxId).toHaveValue(ssn);
        const hide = page.getByRole('button', { name: 'Hide Social Security number' });
        await expect(hide).toBeFocused();
        await shot(page, 'staff-edit-number-shown');
        await hide.press('Enter');
        await expect(taxId).toHaveValue('•••-••-0144');
        expect(reveals).toEqual([{ field: 'ssn' }]);
      }
      const rate = page.getByLabel('Hourly Rate', { exact: false }).first();
      await rate.fill('18');
      await rate.press('Tab');
      const timing = page.getByTestId('pay-change-effective-date');
      await expect(timing).toBeVisible();
      await timing.scrollIntoViewIfNeeded();
      await shot(page, 'staff-rate-date');
      if (!before) {
        await expect(timing.getByText('Starting when?', { exact: false })).toBeVisible();
        await expect(timing.getByText('Regular · $16.00 → $18.00')).toBeVisible();
        await timing.getByRole('radio', { name: /Start on Jan 4/ }).check();
        await timing.getByLabel('Reason for this pay change').fill('Reviewed raise');
      }
      const items = page.getByRole('heading', { name: 'Additions and deductions', exact: true });
      await items.evaluate((heading) => heading.scrollIntoView({ block: 'center' }));
      await shot(page, 'staff-pay-items');
      if (before) return;
      const section = page.getByRole('region', { name: 'Pay items that save immediately' });
      await expect(section.getByText(/Each pay item saves here immediately/)).toBeVisible();
      expect(await section.evaluate((element) => element.closest('form'))).toBeNull();
      expect(writes).toEqual([]);
      await section.getByRole('button', { name: 'Stop', exact: true }).press('Enter');
      await expect(section.getByText('Stopped. Saved.')).toBeVisible();
      expect(writes).toEqual([{ kind: 'pay-item', payload: null }]);
      await page.getByRole('button', { name: 'Save employee' }).click();
      expect(writes[1]).toMatchObject({ kind: 'employee', payload: { employee: { pay_rate: 18, compensation_effective_on: '2027-01-04' } } });
    });

    test('a business contractor who is really an individual can lose the saved EIN', async ({ page }) => {
      test.skip(before, 'The before run only captures evidence');
      await mockStaff(page);
      const contractor = { ...person, employment_type: 'contractor', contractor_type: 'business', contractor_pay_type: 'flat_fee',
        business_name: 'Synthetic Fixture LLC', contractor_ein_last_four: '4321' };
      let saved: unknown;
      await page.route((url) => url.pathname.endsWith(`/admin/employees/${employeeId}`), async (route) => {
        if (route.request().method() === 'PATCH') saved = route.request().postDataJSON();
        await route.fulfill({ json: { data: contractor } });
      });
      await page.goto(`${employeePath}/edit`);
      await expect(page.locator('#employee-field-15')).toHaveValue('••-•••4321');
      await page.locator('[name="contractor_type"]').selectOption('individual');
      const remove = page.getByRole('checkbox', { name: 'Remove the saved EIN ending in 4321' });
      await expect(remove).not.toBeChecked();
      await remove.press('Space');
      await shot(page, 'staff-edit-remove-ein');
      await noSidewaysScroll(page);
      await page.locator('form#employee-form').evaluate((form: HTMLFormElement) => form.requestSubmit());
      await expect.poll(() => saved).toMatchObject({ employee: { contractor_type: 'individual', remove_contractor_ein: true } });
    });

    test('a Social Security number being changed stays in view until someone keeps the saved one', async ({ page }) => {
      test.skip(before, 'The before run only captures evidence');
      const reveals: unknown[] = [];
      const writes = await mockStaff(page, false, reveals);
      await page.goto(`${employeePath}/edit`);
      const taxId = page.locator('#employee-field-4');
      await page.getByRole('button', { name: 'Change Social Security number' }).press('Enter');
      await expect(taxId).toBeFocused();
      for (const typed of ['900-70', '', '900-70-0155']) {
        await taxId.fill(typed);
        await expect(page.getByRole('button', { name: /(Show|Hide) Social Security number/ })).toHaveCount(0);
        await expect(taxId).toHaveValue(typed);
        await expect(taxId).toBeEditable();
      }
      await expect(page.locator('[name="ssn_confirmation"]')).toHaveAttribute('required', '');
      await shot(page, 'staff-edit-number-change');
      await noSidewaysScroll(page);
      await page.getByRole('button', { name: 'Keep the saved number' }).press('Enter');
      await expect(taxId).toBeFocused();
      await expect(taxId).toHaveValue('•••-••-0144');
      await expect(taxId).not.toBeEditable();
      expect(reveals).toEqual([]);
      const sections = page.getByRole('navigation', { name: 'Employee form sections' }).getByRole('link');
      await expect(sections).toHaveText(['Personal', 'Employment', 'W-4', 'Address', 'Pay items', 'Documents']);
      expect(writes).toEqual([]);
    });

    test('a new person needs a rate and sees the rule for a missing W-4', async ({ page }) => {
      const writes = await mockStaff(page);
      await page.goto(`/companies/${companyId}/employees/new`);
      const rate = page.getByLabel('Hourly Rate', { exact: false }).first();
      // The row is drawn again once the new person's defaults are in.
      await expect(async () => { await rate.scrollIntoViewIfNeeded({ timeout: 1000 }); }).toPass();
      await shot(page, 'staff-new-rate');
      const w4 = page.getByText('W-4 Tax Withholding', { exact: true });
      await w4.evaluate((label) => label.scrollIntoView({ block: 'center' }));
      await shot(page, 'staff-new-w4');
      if (before) return;
      await expect(rate).toHaveValue('');
      await expect(rate).toHaveJSProperty('required', true);
      await expect(page.getByText(/Until a W-4 is on file, payroll takes out income tax as if the employee were single with no adjustments/)).toBeVisible();
      await page.getByRole('button', { name: 'Create Employee' }).click();
      await expect(page.getByText('Each hourly pay rate must be greater than 0')).toBeVisible();
      expect(writes).toEqual([]);
    });

    test('staff see the signed W-4 in the list before the filter explanation', async ({ page }) => {
      await mockStaff(page);
      await page.goto(`/companies/${companyId}/employees/forms`);
      const list = page.getByRole('list', { name: 'Workers and their forms' });
      await expect(list.getByText(displayName)).toBeVisible();
      await shot(page, 'staff-forms');
      if (before) return;
      await expect(list.getByText('Signed, needs your review')).toHaveCount(1);
      await expect(list.getByRole('link', { name: 'Review W-4' })).toHaveAttribute('href', `/companies/${companyId}/employees/w4-reviews/71`);
      const explanation = page.getByText(/Online W-4 signing isn't on for this company yet/);
      expect(await explanation.evaluate((node) => Boolean(node.compareDocumentPosition(
        document.querySelector('[aria-label="Workers and their forms"]')!,
      ) & Node.DOCUMENT_POSITION_PRECEDING))).toBe(true);
      await noSidewaysScroll(page);
    });
  });
}

test('an employee edit link stays read-only for a view-only client', async ({ page }) => {
  test.skip(before, 'The before run only captures evidence');
  const writes = await mockStaff(page, true);
  await page.goto(`${employeePath}/edit`);
  await expect(page.getByRole('heading', { name: 'Employee details are read-only' })).toBeVisible();
  await expect(page.getByRole('button', { name: /Show Social Security number|Save employee/ })).toHaveCount(0);
  expect(writes).toEqual([]);
});

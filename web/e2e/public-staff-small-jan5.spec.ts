import { expect, test, type Locator, type Page } from '@playwright/test';

// Staff pages at phone and computer widths, every API call mocked with made-up
// people and round pay: the Paychecks tab in check order before checks are
// numbered, and a changed payment method or deduction that says it's saved.
// EVIDENCE_DIR=<folder> saves a picture of each; with BEFORE=1 it only takes
// the pictures, for the screens as they were.
const before = process.env.BEFORE === '1';
const people = [['Ana', 'Zabala'], ['Ben', 'Reyes'], ['Cai', 'Aguon'], ['Dee', 'Cruz'], ['Abe', 'Cruz']];
const items = people.map(([first, last], index) => ({ id: 31 + index, employee_id: 31 + index, employee_first_name: first, employee_last_name: last, employee_name: `${first} ${last}`, company_id: 1,
  employment_type: 'hourly', pay_rate: 10, hours_worked: 40, overtime_hours: 0, gross_pay: 400, net_pay: 300, total_deductions: 100, withholding_tax: 50, effective_payment_delivery_method: 'paper_check' }));
const run = { id: 2, company_id: 1, start_date: '2027-01-03', end_date: '2027-01-16', pay_date: '2027-01-21', status: 'calculated', cycle: 'regular', run_purpose: 'regular', payroll_items: items };
const field = { id: 7, name: 'Uniform deduction', kind: 'deduction', active: true, amount_type: 'fixed', default_amount: '25.00', tax_treatment: 'post_tax', category: 'other', owner_employee_id: 31 };
const employee = { id: 31, company_id: 1, first_name: 'Ana', last_name: 'Zabala', full_name: 'Ana Zabala', employment_type: 'hourly', status: 'active', pay_rate: 10, pay_frequency: 'biweekly', filing_status: 'single', payment_delivery_method: 'paper_check' };

async function mockApi(page: Page): Promise<void> {
  let active = true;
  let method = 'paper_check';
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname;
    const verb = route.request().method();
    const missing = path.endsWith('/comparison') ? 404 : path.endsWith('/cable_ticket') ? 403 : null;
    if (missing) { await route.fulfill({ status: missing, contentType: 'application/json', body: JSON.stringify({ error: 'Not in this fixture' }) }); return; }
    let body: unknown = { data: [], meta: { total_pages: 1, current_page: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'staff@example.test', name: 'Review Accountant', role: 'accountant', organization_id: 1, company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations', 'manage_client_configuration'] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, organization_id: 1, name: 'Harbor Finch Kitchen', active: true, payroll_environment: 'live', pay_frequency: 'biweekly',
      client_capabilities: ['payroll_operations', 'manage_client_configuration', 'manage_employee_status'] }], can_manage_clients: false, can_switch_company: false, current_company_id: 1 };
    else if (path.endsWith('/admin/pay_periods/2')) body = { pay_period: run };
    else if (path.endsWith('/non_employee_checks')) body = { non_employee_checks: [] };
    else if (path.endsWith('/supplemental_pay_periods')) body = { supplemental_pay_periods: [] };
    else if (path.endsWith('/payroll_field_inputs')) body = { payroll_field_inputs: { fields: [], assignments: [] } };
    else if (path.endsWith('/timecards')) body = [];
    else if (path.endsWith('/employees/31')) {
      if (verb !== 'GET') method = 'direct_deposit';
      body = { data: { ...employee, payment_delivery_method: method } };
    } else if (path.endsWith('/admin/payroll_fields')) body = { payroll_fields: [field] };
    else if (/\/employees\/31\/payroll_fields/.test(path)) {
      if (verb === 'DELETE') active = false;
      const row = { id: 70, employee_id: 31, payroll_field_id: 7, payroll_field_definition_id: 7, active, amount: '25.00', percentage: null, start_date: null, end_date: null, notes: null, employee_loan_id: null, payroll_field: field };
      body = verb === 'DELETE' ? { employee_payroll_field: row } : { employee_payroll_fields: [row] };
    }
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  const shot = async (page: Page, name: string, target: Locator): Promise<void> => {
    await target.evaluate(element => element.scrollIntoView({ block: 'center' }));
    expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0);
    if (!process.env.EVIDENCE_DIR) return;
    await page.waitForTimeout(150);
    await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${viewport.width}-${name}.png`, animations: 'disabled' });
  };

  test(`the Paychecks tab lists people by last name before checks are numbered at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockApi(page);
    await page.goto('/companies/1/pay-runs/2/checks');
    const links = page.getByRole('link', { name: new RegExp(`^(${items.map(item => item.employee_name).join('|')})$`) }).filter({ visible: true });
    await expect(links).toHaveCount(5, { timeout: 15_000 });
    if (!before) {
      const byLastName = ['Cai Aguon', 'Abe Cruz', 'Dee Cruz', 'Ben Reyes', 'Ana Zabala'];
      await expect(links).toHaveText(byLastName);
      const change = page.getByRole('region', { name: 'Payment methods for this pay period' }).getByRole('button', { name: /^Change payment method for/ });
      await expect(change).toHaveCount(5);
      expect(await change.evaluateAll(buttons => buttons.map(button => button.getAttribute('aria-label')))).toEqual(byLastName.map(name => `Change payment method for ${name}`));
    }
    await shot(page, 'paychecks-order', links.nth(2));
  });

  test(`a changed payment method and a stopped deduction say they're saved at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockApi(page);
    await page.goto('/companies/1/employees/31/pay-setup');
    const method = page.locator('#payment-method');
    await method.getByRole('button', { name: 'Change how they’re paid from now on' }).click({ timeout: 15_000 });
    await method.getByLabel('How they’re paid from now on').selectOption('direct_deposit');
    await method.getByRole('button', { name: 'Save payment method' }).click();
    const notice = page.locator('[data-feedback-portal]').getByText(/paid by direct deposit from now on/);
    await expect(notice).toBeVisible();
    if (!before) await expect(notice).toHaveText('Saved. Ana Zabala will be paid by direct deposit from now on. Payrolls already started keep the method they have.');
    await shot(page, 'payment-method-saved', method);

    await page.goto('/companies/1/employees/31/edit#employee-pay-items');
    await page.getByTestId('pay-item-70').getByRole('button', { name: 'Stop' }).click({ timeout: 15_000 });
    const stopped = page.getByText(/ecalculate/).filter({ visible: true }).first();
    await expect(stopped).toBeVisible();
    if (!before) await expect(stopped).toHaveText('Saved. Uniform deduction was stopped for Ana Zabala. If an unfinished payroll was already calculated, recalculate it to include this change.');
    await shot(page, 'deduction-stopped', stopped);
  });
}

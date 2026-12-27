import { expect, test, type Page, type Route } from '@playwright/test';

async function fulfillJson(route: Route, body: unknown, status = 200): Promise<void> {
  await route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

async function mockShell(page: Page): Promise<void> {
  await page.route('**/api/v1/auth/me', (route) => fulfillJson(route, {
    user: {
      id: 1,
      email: 'admin@example.test',
      name: 'Payroll Admin',
      role: 'admin',
      organization_id: 1,
      organization_name: 'Test Organization',
      company_id: 1,
      company_name: 'MoSa',
      home_company_id: 1,
      assigned_company_ids: [1],
    },
  }));
  await page.route('**/api/v1/companies', (route) => fulfillJson(route, {
    companies: [{
      id: 1,
      name: 'MoSa',
      active: true,
      active_employees: 2,
      total_employees: 2,
      pay_frequency: 'biweekly',
      historical_payroll_enabled: true,
    }],
    can_manage_clients: true,
    can_view_client_management: true,
    can_switch_company: false,
    current_company_id: 1,
  }));
}

const capabilities = {
  view: true,
  edit: false,
  delete: false,
  enter_hours: false,
  run: false,
  approve: false,
  commit: false,
};

test('shows locked QuickBooks payroll beside native payroll and keeps the imported detail read-only', async ({ page }) => {
  await mockShell(page);
  let listRequestUrl = '';
  await page.route('**/api/v1/admin/payroll_history**', async (route) => {
    listRequestUrl = route.request().url();
    await fulfillJson(route, {
      data: [
        {
          key: 'imported:77', record_type: 'imported', id: 77, company_id: 1,
          start_date: '2024-01-01', end_date: '2024-01-14', pay_date: '2024-01-19',
          status: 'locked', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
          employee_count: 1, total_gross: 1200.5, total_net: 925.25,
          processed_at: '2024-01-20T00:00:00Z', processed_by_name: 'Payroll Admin',
          source: { system: 'quickbooks_online', label: 'QuickBooks import', detail: 'MoSa Jan 1–14', locked: true },
          capabilities,
        },
        {
          key: 'native:88', record_type: 'native', id: 88, company_id: 1,
          start_date: '2024-01-15', end_date: '2024-01-28', pay_date: '2024-02-02',
          status: 'committed', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
          employee_count: 1, total_gross: 1400, total_net: 1050,
          processed_at: '2024-02-03T00:00:00Z', processed_by_name: 'Payroll Admin',
          source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: true },
          capabilities,
        },
      ],
      meta: {
        current_page: 1, per_page: 50, total_count: 2, total_pages: 1,
        statuses: { locked: 1, committed: 1 }, sources: { quickbooks_online: 1, cornerstone: 1 }, years: [2024],
      },
    });
  });
  await page.route('**/api/v1/admin/imported_pay_periods/77**', (route) => fulfillJson(route, {
    data: {
      key: 'imported:77', record_type: 'imported', id: 77, company_id: 1,
      start_date: '2024-01-01', end_date: '2024-01-14', pay_date: '2024-01-19',
      status: 'locked', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
      employee_count: 1, total_gross: 1200.5, total_net: 925.25,
      source: {
        system: 'quickbooks_online', label: 'QuickBooks import', detail: 'MoSa Jan 1–14', locked: true,
        import_batch_id: 12, importer_version: 'quickbooks-online-payroll-v5', locked_by_name: 'Payroll Admin',
      },
      capabilities,
      paychecks: [{
        id: 901, employee_id: 10, employee_name: 'Avery Example', source_employee_name: 'Example, Avery',
        check_number: '1501', payment_method: 'check', source_status: 'paid', reconciliation_status: 'matched',
        hours_total: '80.0', gross_pay: '1200.5', adjusted_gross: '1200.5', pretax_deductions: '0.0',
        employee_taxes: '200.0', federal_income_tax: '100.0', social_security_tax: '75.0', medicare_tax: '25.0',
        after_tax_deductions: '75.25', net_pay: '925.25', employer_taxes: '100.0', employer_contributions: '0.0',
        total_payroll_cost: '1300.5', hours_breakdown: [], earnings_breakdown: [], pretax_deduction_breakdown: [],
        after_tax_deduction_breakdown: [], employee_tax_breakdown: [], employer_tax_breakdown: [], employer_contribution_breakdown: [],
      }],
    },
    meta: { current_page: 1, per_page: 50, total_count: 1, total_pages: 1 },
  }));

  await page.goto('/companies/1/pay-runs?source=quickbooks&year=2024');

  await expect(page.getByRole('heading', { name: 'Pay periods' })).toBeVisible();
  await page.getByRole('button', { name: /^This client's setup/ }).click();
  await expect(page.getByRole('link', { name: 'Import old payroll', exact: true })).toBeVisible();
  const importedRow = page.getByRole('row').filter({ hasText: 'QuickBooks import' });
  await expect(importedRow).toContainText('Locked');
  await expect(importedRow.getByRole('button', { name: 'View' })).toBeVisible();
  await expect(importedRow.getByRole('button', { name: /More actions for/ })).toHaveCount(0);
  expect(listRequestUrl).toContain('source=quickbooks');
  expect(listRequestUrl).toContain('year=2024');

  await importedRow.getByRole('button', { name: 'View' }).click();
  await expect(page).toHaveURL(/\/companies\/1\/pay-runs\/imported\/77/);
  await expect(page.getByText('Locked source record')).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Payroll records' })).toBeVisible();
  await expect(page.getByRole('table').getByText('Avery Example')).toBeVisible();
  await expect(page.getByText('quickbooks-online-payroll-v5')).toBeVisible();
  await expect(page.getByRole('button', { name: /edit|delete|approve|commit|recalculate/i })).toHaveCount(0);

  await page.getByRole('button', { name: 'Back to Payroll' }).click();
  await expect(page).toHaveURL('/companies/1/pay-runs?source=quickbooks&year=2024');
});

test('shows an explicit error instead of an empty imported payroll when detail loading fails', async ({ page }) => {
  await mockShell(page);
  await page.route('**/api/v1/admin/imported_pay_periods/77**', (route) => fulfillJson(route, {
    error: 'Synthetic imported payroll failure',
  }, 500));

  await page.goto('/companies/1/pay-runs/imported/77');

  await expect(page.getByText('Synthetic imported payroll failure')).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Payroll records' })).toHaveCount(0);
  await expect(page.getByText('Locked source record')).toHaveCount(0);
});

test('keeps an imported run visible when a native run with the same numeric id is deleted', async ({ page }): Promise<void> => {
  await mockShell(page);
  let nativeDeleted = false;
  await page.route('**/api/v1/admin/payroll_history**', async (route): Promise<void> => {
    if (nativeDeleted) {
      await fulfillJson(route, { error: 'Synthetic refresh failure' }, 500);
      return;
    }

    await fulfillJson(route, {
      data: [
        {
          key: 'imported:77', record_type: 'imported', id: 77, company_id: 1,
          start_date: '2024-01-01', end_date: '2024-01-14', pay_date: '2024-01-19',
          status: 'locked', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
          employee_count: 1, total_gross: 1200.5, total_net: 925.25,
          processed_at: '2024-01-20T00:00:00Z', processed_by_name: 'Payroll Admin',
          source: { system: 'quickbooks_online', label: 'QuickBooks import', detail: 'MoSa Jan 1–14', locked: true },
          capabilities,
        },
        {
          key: 'native:77', record_type: 'native', id: 77, company_id: 1,
          start_date: '2024-01-15', end_date: '2024-01-28', pay_date: '2024-02-02',
          status: 'draft', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
          employee_count: 0, total_gross: 0, total_net: 0,
          processed_at: null, processed_by_name: null,
          source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
          capabilities: { ...capabilities, edit: true, delete: true, enter_hours: true, run: true },
        },
      ],
      meta: {
        current_page: 1, per_page: 50, total_count: 2, total_pages: 1,
        statuses: { locked: 1, draft: 1 }, sources: { quickbooks_online: 1, cornerstone: 1 }, years: [2024],
      },
    });
  });
  await page.route('**/api/v1/admin/pay_periods/77**', (route): Promise<void> => {
    // The delete dialog loads the run's details first; only DELETE removes it.
    if (route.request().method() !== 'DELETE') {
      return fulfillJson(route, {
        pay_period: {
          id: 77, company_id: 1, start_date: '2024-01-15', end_date: '2024-01-28', pay_date: '2024-02-02',
          status: 'draft', employee_count: 0, total_gross: 0, payroll_items: [],
        },
      });
    }
    nativeDeleted = true;
    return fulfillJson(route, {});
  });

  await page.goto('/companies/1/pay-runs');

  const nativeRow = page.getByRole('row').filter({ hasText: 'Cornerstone' });
  await nativeRow.getByRole('button', { name: 'More actions for Jan 15 – 28, 2024' }).click();
  await page.getByRole('dialog', { name: 'Pay period actions' }).getByRole('button', { name: 'Delete', exact: true }).click();
  await page.getByRole('dialog').getByRole('button', { name: 'Delete pay run' }).click();

  await expect(page.getByRole('row').filter({ hasText: 'QuickBooks import' })).toBeVisible();
  await expect(page.getByText('Synthetic refresh failure')).toBeVisible();
});
for (const width of [1440, 390]) {
  test(`replaces deletion success with a later refusal at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await mockShell(page);
    const runs = [77, 78].map((id) => ({
      key: `native:${id}`, record_type: 'native', id, company_id: 1,
      start_date: id === 77 ? '2024-01-15' : '2024-02-01',
      end_date: id === 77 ? '2024-01-28' : '2024-02-14',
      pay_date: id === 77 ? '2024-02-02' : '2024-02-16',
      status: 'draft', run_purpose: 'regular', includes_base_salary: true, correction_status: null,
      employee_count: 0, total_gross: 0, total_net: 0, processed_at: null, processed_by_name: null,
      source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
      capabilities: { ...capabilities, delete: true },
    }));
    let deleted = false;
    const deleteRequests: number[] = [];
    await page.route('**/api/v1/admin/payroll_history**', (route) => fulfillJson(route, {
      data: deleted ? [runs[1]] : runs,
      meta: {
        current_page: 1, per_page: 50, total_count: deleted ? 1 : 2, total_pages: 1,
        statuses: { draft: deleted ? 1 : 2 }, sources: { cornerstone: deleted ? 1 : 2 }, years: [2024],
      },
    }));
    await page.route(/\/api\/v1\/admin\/pay_periods\/(77|78)(\?|$)/, (route) => {
      const id = Number(new URL(route.request().url()).pathname.split('/').at(-1));
      if (route.request().method() !== 'DELETE') {
        return fulfillJson(route, { pay_period: { ...runs.find((run) => run.id === id), payroll_items: [] } });
      }
      deleteRequests.push(id);
      if (id === 78) return fulfillJson(route, { error: 'This run was approved before. Keep it and correct it instead.' }, 422);
      deleted = true;
      return fulfillJson(route, {});
    });
    await page.goto('/companies/1/pay-runs');
    const run = (date: string) => width === 390
      ? page.getByRole('group', { name: `Pay period ${date}` })
      : page.getByRole('row').filter({ hasText: date });
    const openDelete = async (date: string) => {
      if (width === 390) {
        await run(date).getByRole('button', { name: 'Delete', exact: true }).click();
        return;
      }
      await run(date).getByRole('button', { name: `More actions for ${date}` }).click();
      await page.getByRole('dialog', { name: 'Pay period actions' }).getByRole('button', { name: 'Delete', exact: true }).click();
    };
    await openDelete('Jan 15 – 28, 2024');
    await page.getByRole('dialog').getByRole('button', { name: 'Delete pay run' }).click();
    const success = page.getByText(/^Deleted MoSa/);
    await expect(success).toBeVisible();
    await success.hover();
    await expect(run('Jan 15 – 28, 2024')).toHaveCount(0);
    await openDelete('Feb 1 – 14, 2024');
    await expect(success).toHaveCount(0);
    await page.getByRole('dialog').getByRole('button', { name: 'Delete pay run' }).click();
    await expect(page.getByText('This run was approved before. Keep it and correct it instead.')).toBeVisible();
    await expect(success).toHaveCount(0);
    await page.screenshot({ path: `${process.env.ROUND2_EVIDENCE_DIR || 'test-results'}/delete-refusal-${width}.png`, fullPage: true });
    await page.getByRole('dialog').getByRole('button', { name: 'Cancel' }).click();
    await expect(run('Feb 1 – 14, 2024')).toBeVisible();
    await page.reload();
    await expect(run('Feb 1 – 14, 2024')).toBeVisible();
    expect(deleteRequests).toEqual([77, 78]);
  });
}

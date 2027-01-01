import { expect, test, type Locator } from '@playwright/test';

// Staff pages at phone and computer widths, every API call mocked with made-up
// people and pay: who can decide a client's raises, how someone is paid from
// now on, and a stopped deduction saying it's saved.
// EVIDENCE_DIR=<folder> saves a picture of each; with BEFORE=1 it only takes
// the pictures, for the screens as they were.
const before = process.env.BEFORE === '1';
const period = {
  ref: '88', id: 88, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18', accepts_files: true, status: 'received', status_label: 'Received',
  open_for_files: true, opens_on: '2026-12-13', current_revision: 1, last_submitted_at: '2026-12-14T02:00:00Z', status_changed_at: '2026-12-14T03:00:00Z', source: 'pay_period', pay_period_id: 2,
  schedule_note: '', thread_id: null, allowed_actions: ['start_review'], file_requests: [], standing_changes: [], drafts: [], history: [], raises_waiting: 1,
  submissions: [{ id: 20, revision: 1, current: true, superseded: false, submitted_at: '2026-12-14T02:00:00Z', submitted_by_name: 'Pat Manager', acknowledged_at: '2026-12-14T03:00:00Z', acknowledged_by_name: 'Review Admin',
    imports: [], workbook_choice: 'none', no_changes: false, notes: null, documents: [], changes: [{ kind: 'wage_change', label: 'Raise', employee_id: 31, employee_name: 'Ana Reyes', new_wage: '17', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-11-30' }] }],
};
const raises = { rows: [{ key: 'raise-31', employee_id: 31, employee_name: 'Ana Reyes', state: 'waiting', new_pay: '17.00', per: 'hour', requested_on: '2026-11-30', starts_on: '2026-11-30',
  raise_plan: { revision: 'plan-31', main: { label: 'Hourly rate', from_cents: 1500, to_cents: 1700 }, jobs: [] }, warnings: [], lower: false }],
removed: [], waiting: 1, can_decide: false, deciders: { names: ['Dana Lead', 'Eli Lead', 'Fran Lead'], more: true } };
const field = { id: 7, name: 'Auto insurance', kind: 'deduction', active: true, amount_type: 'fixed', default_amount: '25.00', tax_treatment: 'post_tax', owner_employee_id: 31 };
const employee = { id: 31, company_id: 1, first_name: 'Ana', last_name: 'Reyes', full_name: 'Ana Reyes', employment_type: 'hourly', status: 'active', pay_rate: 15, pay_frequency: 'biweekly', filing_status: 'single', payment_delivery_method: 'direct_deposit' };

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`raise names, how someone is paid, and a stopped deduction at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    let active = true;
    let decides = false;
    await page.route('**/api/v1/**', async route => {
      const path = new URL(route.request().url()).pathname;
      let body: unknown = { data: [], meta: { total_pages: 1, current_page: 1, total_count: 0 } };
      if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'staff@example.test', name: 'Review Accountant', role: 'accountant', organization_id: 1, company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations', 'manage_client_configuration'] } };
      else if (path.endsWith('/companies')) body = { companies: [{ id: 1, organization_id: 1, name: 'Harbor Finch Kitchen', active: true, payroll_environment: 'live', pay_frequency: 'biweekly', client_portal_enabled: true, portal_payroll_files_enabled: true,
        payroll_intake_source_types: ['mosa_revel'], client_capabilities: ['payroll_operations', 'manage_client_configuration', 'manage_employee_status'] }], can_manage_clients: false, can_switch_company: false, current_company_id: 1 };
      else if (path.endsWith('/payroll_submission_periods/88')) body = { data: period };
      else if (path.endsWith('/payroll_submission_periods/88/raises')) body = { data: { ...raises, can_decide: decides } };
      else if (path.endsWith('/employees/31')) body = { data: employee };
      else if (path.endsWith('/admin/payroll_fields')) body = { payroll_fields: [field] };
      else if (/\/employees\/31\/payroll_fields/.test(path)) {
        const row = { id: 70, employee_id: 31, payroll_field_id: 7, payroll_field_definition_id: 7, active, amount: '25.00', percentage: null, start_date: null, end_date: null, notes: null, employee_loan_id: null, payroll_field: field };
        if (route.request().method() === 'DELETE') { active = false; body = { employee_payroll_field: { ...row, active } }; } else body = { employee_payroll_fields: [row] };
      }
      await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
    });
    const shot = async (name: string, target: Locator): Promise<void> => {
      await target.evaluate(element => element.scrollIntoView({ block: 'center' }));
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0);
      if (!process.env.EVIDENCE_DIR) return;
      await page.waitForTimeout(150);
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${viewport.width}-${name}.png`, animations: 'disabled' });
    };

    await page.goto('/companies/1/payroll-submissions/88');
    const asked = page.getByRole('region', { name: 'Raises the client asked for' });
    await expect(asked.getByText(/to decide these/)).toBeVisible({ timeout: 15_000 });
    if (!before) await expect(asked).toContainText('Ask Dana Lead, Eli Lead, Fran Lead or another admin to decide these. Importing waits until they do.');
    await shot('raise-names', asked);
    if (!before) {
      decides = true;
      await page.reload();
      await asked.getByRole('button', { name: 'Decline the raise for Ana Reyes' }).click({ timeout: 15_000 });
      const next = asked.getByText('Their pay stays as it is. If you agree on it later, change it on their page, or the client can ask again with a different amount or start date.');
      await expect(next).toBeVisible();
      await shot('decline-a-raise', next);
    }

    await page.goto('/companies/1/employees/31/pay-setup');
    const method = page.locator('#payment-method');
    if (!before) {
      await expect(method).toContainText('How they’re paid from now on: Direct deposit', { timeout: 15_000 });
      await expect(method).toContainText('There are no bank numbers to enter here. The transfer is sent outside this app.');
    }
    await shot('payment-method', method);
    if (!before) {
      // Choosing one or the other never moves Save.
      await method.getByRole('button', { name: 'Change how they’re paid from now on' }).click();
      const save = method.getByRole('button', { name: 'Save payment method' });
      const at = (): Promise<number> => save.evaluate(async (button) => {
        await document.fonts.ready;
        // Read both positions in one frame so page scroll cannot skew their difference.
        const panel = button.closest('#payment-method')!;
        return button.getBoundingClientRect().top - panel.getBoundingClientRect().top;
      });
      const withDeposit = await at();
      await method.getByLabel('How they’re paid from now on').selectOption('paper_check');
      await expect(method.getByRole('note')).toHaveCount(0);
      expect(await at()).toBe(withDeposit);
    }

    await page.goto('/companies/1/employees/31/edit#employee-pay-items');
    const item = page.getByTestId('pay-item-70');
    const stop = item.getByRole('button', { name: 'Stop' });
    await expect(stop).toBeEnabled({ timeout: 15_000 });
    const at = (await stop.boundingBox())!;
    await stop.click();
    await expect(item.getByRole('button', { name: 'Reactivate' })).toBeVisible();
    if (!before) {
      await expect(item.getByRole('status')).toHaveText('Stopped. Saved.');
      expect((await item.getByRole('status').boundingBox())!.y).toBeLessThan(at.y + at.height);
    }
    await shot('stopped-deduction', item);
  });
}

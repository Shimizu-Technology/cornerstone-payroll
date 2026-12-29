import { expect, test, type Page } from '@playwright/test';
import { retestBaseline, retestShot, retestViewport, retestWidths } from './helpers/retest-small-3-evidence';

const company = {
  id: 11, name: 'Nimbus Demo Bakery', organization_id: 1, organization_name: 'Sample Payroll Firm',
  active: true, client_payroll_approval_required: true, payroll_environment: 'live',
};
const run = {
  id: 12, company_id: 11, key: 'native:12', record_type: 'native', status: 'approved',
  start_date: '2026-12-06', end_date: '2026-12-19', pay_date: '2026-12-24', run_purpose: 'regular',
  includes_base_salary: true, employee_count: 1, total_gross: 500, total_net: 430,
  source: { label: 'Cornerstone', system: 'cornerstone', locked: false }, capabilities: { view: true },
} as const;

async function mockStaff(page: Page) {
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    let body: unknown = { data: [] };
    switch (path) {
      case '/auth/me':
        body = { user: { id: 1, name: 'Arden Example', email: 'arden@example.test', role: 'org_admin', organization_id: 1,
          company_id: company.id, assigned_company_ids: [company.id], capabilities: ['payroll_operations', 'manage_users'] } };
        break;
      case '/companies':
        body = { companies: [company], current_company_id: company.id, can_manage_clients: true, can_view_client_management: true };
        break;
      case '/admin/users':
        body = { data: [{ id: 4, name: 'Mica Example', role: 'portal_employee', company_id: company.id, active: true }] };
        break;
      case '/admin/tax_year_readiness':
        body = { verified_years: [2026, 2027], warnings: [] };
        break;
      case '/admin/client_inbox/pay_period_readiness':
        body = { data: [], meta: { lead_days: 5 } };
        break;
      case '/admin/payroll_history':
        body = { data: [run], meta: { statuses: { approved: 1 }, total_pages: 1, years: [2026] } };
        break;
      case '/admin/pay_periods/12/client_review':
        expect(route.request().headers()['x-company-id']).toBe(String(company.id));
        body = { client_approval_required: true, payroll_review: { status: 'approved', published_at: '2026-12-21T01:00:00Z', approval_method: 'client_portal' } };
        break;
    }
    await route.fulfill({ json: body });
  });
}

for (const width of retestWidths) {
  test(`retest 3: employee app login names its business at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await mockStaff(page);
    await page.goto('/settings/users');
    const identity = page.getByText('Mica Example', { exact: true }).filter({ visible: true });
    await expect(identity).toHaveCount(1);
    if (!retestBaseline) {
      const account = page.locator(width < 640 ? '#user-card-4' : '#user-row-4');
      await expect(account.getByText('Employee app', { exact: true })).toBeVisible();
      await expect(account.getByText(company.name, { exact: true })).toBeVisible();
    }
    await retestShot(page, identity, 'employee-app-login', width);
  });

  test(`retest 3: the payroll list leads with the client decision at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await mockStaff(page);
    await page.goto('/companies/11/pay-runs');
    const row = width < 640 ? page.getByRole('group', { name: /Pay period Dec 6/ }) : page.getByRole('row', { name: /Dec 6/ });
    const status = row.getByText(retestBaseline ? 'Approved' : 'Client approved', { exact: true });
    if (!retestBaseline) await expect(row).toContainText(/Client approved.*Approved by your firm/);
    await retestShot(page, status, 'payroll-list-approval', width);
  });

  test(`retest 3: typed hours choice is readable and works by keyboard at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await mockStaff(page);
    await page.goto('/companies/11/pay-runs');
    await expect(page.getByRole('heading', { name: 'Pay periods' })).toBeVisible();
    await page.addScriptTag({ type: 'module', content: `
      import { requestHoursSourceChoice } from '/src/services/hours-source-choice.ts';
      requestHoursSourceChoice({
        employee_id: 7, employee_name: 'Casey Example', saved_source: 'Revel hours', incoming_source: 'Manual entry',
        saved_regular_hours: 40, saved_overtime_hours: 0, incoming_regular_hours: 46, incoming_overtime_hours: 0,
        can_keep: true, keep_skips_row: false, can_replace: true, token: 'retest-example',
      }).then(choice => document.body.dataset.hoursChoice = choice);
    ` });
    const dialog = page.getByRole('dialog', { name: 'Choose hours for Casey Example' });
    await retestShot(page, dialog, 'typed-hours-choice', width);
    if (retestBaseline) return;
    await expect(dialog.getByRole('button', { name: 'Keep saved hours, discard typed hours' })).toBeVisible();
    await dialog.getByRole('button', { name: 'Use the hours you just typed' }).focus();
    await page.keyboard.press('Enter');
    await expect(page.locator('body')).toHaveAttribute('data-hours-choice', 'replace');
    await expect(dialog).toHaveCount(0);
  });
}

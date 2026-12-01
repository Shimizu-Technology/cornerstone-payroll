import { expect, test, type Page } from '@playwright/test';

const employee = {
  id: 31, company_id: 1, first_name: 'Synthetic', last_name: 'Paperwork Example', status: 'active',
  employment_type: 'hourly', pay_frequency: 'biweekly', pay_rate: 20,
};
const taskDefaults = { lifecycle_kind: 'onboarding', status: 'open', writable: true, owner_party: 'client', lock_version: 0 };
const paperTask = {
  ...taskDefaults, id: 1, task_key: 'i9_section_2', label: 'Record paper I-9 Section 2',
  compliance: { first_work_day: '2026-01-03', target_on: '2026-01-06', rehire: false, expected_short_employment: false,
    keep_while_employed: true, retain_until: null },
};
const reportTask = {
  ...taskDefaults, id: 2, task_key: 'csed_new_hire_report', label: 'Record Guam new-hire report',
  compliance: { first_work_day: null, first_compensated_on: null, rehire: false, attempts: [] },
};

async function mockEmployee(page: Page, staff: boolean) {
  const requests: Record<string, unknown>[] = [];
  let paper = { ...paperTask };
  let report = { ...reportTask, compliance: { ...reportTask.compliance } };
  let rejectedAttempt = false;
  await page.route('**/api/v1/**', async route => {
    const url = new URL(route.request().url());
    const { pathname: path } = url;
    const reply = (json: unknown) => route.fulfill({ json });
    if (path.endsWith('/auth/me')) return reply({ user: {
      id: 1, email: 'hr@example.test', name: 'Synthetic User', role: staff ? 'manager' : 'client',
      client_access_level: staff ? null : 'manager', company_id: 1, organization_id: 1,
      assigned_company_ids: [1], capabilities: ['payroll_operations'],
    } });
    if (path.endsWith('/companies')) return reply({ companies: [
      { id: 1, name: 'Synthetic Payroll Client', active: true, payroll_environment: 'live', client_capabilities: [] },
    ], current_company_id: 1 });
    if (path.endsWith('/employees/31')) return reply({ data: employee });
    if (path.endsWith('/hr_tasks')) {
      if (url.searchParams.has('report_roster_for')) return reply({ roster: [
        { id: 7, lock_version: 4, employee_name: 'Synthetic Additional Worker', hire_on: '2026-01-02' },
      ] });
      return reply({ turned_off_at: null, tasks: [paper, report] });
    }
    if (path.endsWith('/hr_tasks/1')) {
      const { compliance } = route.request().postDataJSON();
      requests.push(compliance);
      paper = { ...paper, status: 'done', lock_version: 1, compliance: { ...paper.compliance, ...compliance,
        target_on: compliance.first_work_day, completed_on: compliance.completed_on } };
      return reply(paper);
    }
    if (path.endsWith('/hr_tasks/2')) {
      const { compliance } = route.request().postDataJSON();
      if (!rejectedAttempt) {
        rejectedAttempt = true;
        return route.fulfill({ status: 422, json: { error: 'The example reference needs a correction.' } });
      }
      requests.push(compliance);
      report = { ...report, status: 'done', lock_version: 1, compliance: { ...report.compliance, ...compliance,
        hire_on: compliance.first_compensated_on, attempts: [{ ...compliance, id: 3, result: 'submitted' }] } };
      return reply(report);
    }
    if (path.endsWith('/cable_ticket')) return route.fulfill({ status: 204 });
    return reply({ data: [], pay_stubs: [], report: { history: [], summary: {} } });
  });
  return requests;
}

for (const [width, staff] of [[390, false], [1280, true]] as const) {
  test(`${staff ? 'staff' : 'client manager'} records paper I-9 and manual CSED evidence at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    const requests = await mockEmployee(page, staff);
    await page.goto(`/companies/1/employees/31/${staff ? 'pay-setup' : 'overview'}`);
    await expect(page.getByText('Section 2 internal target Jan 6, 2026')).toBeVisible();
    await expect(page.getByText('Keep while employed; then the later of 3 years after hire or 1 year after termination')).toBeVisible();

    await page.getByRole('button', { name: 'Update Record paper I-9 Section 2' }).click();
    const i9 = page.getByRole('form', { name: 'Record paper I-9 Section 2' });
    await expect(i9.getByText("Don't record document numbers or SSNs")).toBeVisible();
    await expect(i9.getByLabel('First work day')).toHaveCSS('font-size', '16px');
    await expect(i9.locator('input[type=file]')).toHaveCount(0);
    await i9.getByLabel('Employment is expected to last fewer than three business days').check();
    await i9.getByLabel('Section 2 completed on').fill('2026-01-03');
    await i9.getByLabel('Completed by').fill('Synthetic Paper Reviewer');
    await i9.getByRole('button', { name: 'Save details' }).click();
    await expect(page.getByText('Section 2 internal target Jan 3, 2026 · Short employment')).toBeVisible();
    await expect(page.getByText(/Paper completion .*Synthetic Paper Reviewer/)).toBeVisible();
    expect(requests[0]).toMatchObject({ expected_short_employment: true, completed_on: '2026-01-03' });

    await page.getByRole('button', { name: 'Update Record Guam new-hire report' }).click();
    const report = page.getByRole('form', { name: 'Record Guam new-hire report' });
    await report.getByLabel('Reporting action').selectOption('submit');
    await report.getByLabel('First day reporting to work').fill('2026-01-03');
    await report.getByLabel('First compensated day').fill('2026-01-02');
    await report.getByLabel('Postmark date').fill('2026-01-05');
    await report.getByLabel('Submitted by').fill('Synthetic Reporter');
    await report.getByLabel('Evidence reference').fill('Synthetic postmark reference');
    await report.getByLabel(/Synthetic Additional Worker/).check();
    await expect(report.getByRole('button', { name: 'Save details' })).toHaveCSS('min-height', staff ? '40px' : '44px');
    expect(await report.evaluate(form => form.scrollWidth <= form.clientWidth &&
      document.documentElement.scrollWidth <= document.documentElement.clientWidth)).toBe(true);
    await report.getByRole('button', { name: 'Save details' }).click();
    await expect(report.getByRole('alert')).toContainText('The example reference needs a correction.');
    await expect(report.getByLabel('Postmark date')).toHaveValue('2026-01-05');
    await report.getByLabel('Evidence reference').fill('Corrected synthetic postmark');
    await report.getByRole('button', { name: 'Save details' }).click();
    await expect(page.getByText('Reference Corrected synthetic postmark')).toBeVisible();
    expect(requests[1]).toMatchObject({
      action: 'submit', channel: 'mail', submitted_on: '2026-01-05',
      first_work_day: '2026-01-03', first_compensated_on: '2026-01-02', additional_tasks: [{ id: 7, lock_version: 4 }],
    });

    await page.reload();
    await expect(page.getByText('Reference Corrected synthetic postmark')).toBeVisible();
    await expect(page.getByText('Section 2 internal target Jan 3, 2026 · Short employment')).toBeVisible();
  });
}

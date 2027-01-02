import { expect, test, type Page } from '@playwright/test';

const longEmail = 'alexandra.records.and.payroll@example-long-organization.test';
const longFilename = 'September-2026-corrected-payroll-source-document-with-a-long-filename.pdf';

const defaultPaydayRule = {
  rule: 'keep_in_calendar_year',
  rule_label: 'Previous business day, keeping the pay count in the calendar year',
  calendar: 'fed_and_guam',
};

const payScheduleSettings = {
  pay_schedule: { frequency: 'biweekly', period_rule: 'manual', period_start_weekday: 0, period_anchor_date: null, pay_date_rule: 'manual', pay_date_offset_days: 0, payroll_cutoff_days_before: 7, payroll_cutoff_at_minutes: 1020, timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed', effective_on: '2026-01-01', notes: 'Confirmed by employer' },
  workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed', effective_on: '2026-01-01', notes: 'Confirmed by employer' },
  payday_rule: defaultPaydayRule,
};

async function mockStaffSettings(page: Page, auditActivity = 'Updated payroll settings') {
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname;
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'owner@example.test', name: 'Review Owner', role: 'super_admin', organization_id: 1, company_id: 1, capabilities: ['payroll_operations'] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Mobile Review Client', active: true, pay_frequency: 'biweekly', active_employees: 3, total_employees: 10, payroll_environment: 'live', client_capabilities: ['manage_client_configuration', 'manage_employee_status'] }], current_company_id: 1, can_switch_company: false };
    else if (path.endsWith('/admin/users')) body = { data: [{ id: 2, email: longEmail, name: 'Alexandra Records and Payroll', role: 'admin', organization_id: 1, active: true, created_at: '2026-09-01T00:00:00Z' }] };
    else if (path.endsWith('/admin/organizations')) body = { data: [{ id: 1, name: 'A Long Organization Name for Mobile Review', slug: 'long-organization-for-mobile-review', status: 'active', active: true, client_limit: 3, unlimited_clients: false, companies_count: 1, active_companies_count: 1, users_count: 1, org_admins: [{ id: 2, name: 'Alexandra Records and Payroll', email: longEmail, role: 'org_admin', active: true }], created_at: '2026-09-01T00:00:00Z', updated_at: '2026-09-01T00:00:00Z' }], meta: { current_page: 1, total_pages: 1, total_count: 1 } };
    else if (path.endsWith('/admin/audit_logs')) body = { data: [{ id: 11, action: 'updated', display_action: auditActivity, display_subject: 'Corrected September payroll settings for mobile review', summary: 'Settings updated', record_type: 'Company', record_id: 1, user_id: 2, user_name: 'Alexandra Records and Payroll', actor_email: longEmail, actor_role: 'admin', event_category: 'change', subject_name: 'Mobile Review Client', organization_id: 1, organization_name: 'Mobile Review', company_id: 1, company_name: 'Mobile Review Client', metadata: {}, ip_address: null, user_agent: null, request_id: null, created_at: '2026-09-01T00:00:00Z' }], meta: { current_page: 1, total_pages: 1, total_count: 1 } };
    else if (path.endsWith('/admin/client_documents')) body = { data: [{ id: 21, title: 'Corrected payroll source document for September 2026', category: 'payroll_source', file_name: longFilename, content_type: 'application/pdf', file_size: 1024, employee_id: null, employee_name: null, uploaded_by_id: 2, uploaded_by_name: 'Alexandra Records', visible_to_client: true, shared_by_staff: false, created_at: '2026-09-01T00:00:00Z', preview_status: 'ready', preview_available: true }] };
    else if (path.endsWith('/admin/pay_schedule_settings')) {
      body = {
        pay_schedule_settings: {
          ...payScheduleSettings,
          payday_rule_at_effective_on: url.searchParams.get('effective_on') ? payScheduleSettings.payday_rule : null,
        },
      };
    }
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

async function expectFitsViewport(page: Page, width: number) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
}

for (const width of [320, 390]) {
  test(`keeps secondary settings usable on a ${width}px phone`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockStaffSettings(page);

    await page.goto('/settings/users');
    await expect(page.getByText(longEmail).filter({ visible: true })).toBeVisible();
    // On a phone, Activity sits under each person's More.
    await page.getByText(/^More$/).filter({ visible: true }).first().click();
    await expect(page.getByRole('button', { name: 'Activity', exact: true }).filter({ visible: true })).toBeVisible();
    await expectFitsViewport(page, width);

    await page.goto('/settings/organizations');
    await expect(page.getByRole('button', { name: 'Edit Alexandra Records and Payroll' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Deactivate Alexandra Records and Payroll' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Remove Alexandra Records and Payroll' })).toBeVisible();
    await expectFitsViewport(page, width);

    await page.goto('/settings/clients');
    await expect(page.getByText('3 active (10 total)', { exact: true }).filter({ visible: true })).toBeVisible();
    await expectFitsViewport(page, width);

    await page.goto('/settings/audit-logs');
    await expect(page.getByText('Updated payroll settings', { exact: false }).filter({ visible: true }).first()).toBeVisible();
    await expectFitsViewport(page, width);

    await page.goto('/settings/client-documents');
    await expect(page.getByText(longFilename).filter({ visible: true })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Preview' }).filter({ visible: true })).toBeVisible();
    await expectFitsViewport(page, width);

    await page.goto('/pay-schedule-settings');
    await page.getByRole('button', { name: 'Change schedule or workweek' }).click();
    await expect(page.getByRole('button', { name: 'Confirm & save schedule' })).toBeVisible();
    await expectFitsViewport(page, width);
  });
}

test('shows all of a long audit activity label once opened, at 1440px', async ({ page }) => {
  const activity = 'Updated payroll settings and reviewed employee deductions, pay schedules, and direct deposit for the upcoming payroll run';
  await page.setViewportSize({ width: 1440, height: 900 });
  await mockStaffSettings(page, activity);
  await page.goto('/settings/audit-logs');

  // A long activity stays on one line until it is opened; then all of it can be read.
  const line = page.getByRole('button', { name: activity });
  await expect(line).toBeVisible();
  expect((await line.boundingBox())!.height).toBeLessThan(56);
  await line.click();
  const label = line.getByText(activity);
  expect(await label.evaluate((element) => element.scrollWidth <= element.clientWidth || getComputedStyle(element).display === 'inline')).toBe(true);
  expect(await label.evaluate((element) => element.parentElement!.scrollWidth - element.parentElement!.clientWidth)).toBeLessThanOrEqual(0);
});

test('requires correcting an invalid AIRE payday before saving', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await mockStaffSettings(page);
  const settings = {
    ...payScheduleSettings,
    aire_connected: true,
    pay_schedule: {
      ...payScheduleSettings.pay_schedule,
      pay_date_rule: 'days_after_period_end',
      pay_date_offset_days: 5,
      time_tracking_cutoff_rule: 'before_pay_date',
      time_tracking_cutoff_days: 4,
    },
  };
  const saves: unknown[] = [];
  await page.route(/\/api\/v1\/admin\/pay_schedule_settings(?:\?.*)?$/, async (route) => {
    const url = new URL(route.request().url());
    if (route.request().method() === 'PUT') {
      const payload = route.request().postDataJSON().pay_schedule_settings;
      saves.push(payload);
      settings.pay_schedule = {
        ...settings.pay_schedule,
        ...payload.pay_schedule,
        ...(payload.effective_on ? { effective_on: payload.effective_on } : {}),
      };
    }
    await route.fulfill({
      json: {
        pay_schedule_settings: {
          ...settings,
          payday_rule_at_effective_on: url.searchParams.get('effective_on') ? settings.payday_rule : null,
        },
      },
    });
  });

  await page.goto('/pay-schedule-settings');
  await page.getByRole('button', { name: 'Change schedule or workweek' }).click();
  const offset = page.getByRole('textbox', { name: 'Days after period end' });
  const cutoff = page.getByLabel('Calendar days before');
  const save = page.getByRole('button', { name: 'Confirm & save schedule' });
  await offset.fill('1');
  await save.click();
  await expect(page.getByText('AIRE needs payday at least 2 days after period end.')).toBeVisible();
  await expect(offset).toHaveValue('1');
  await expect(cutoff).toHaveValue('4');
  expect(saves).toEqual([]);

  await offset.fill('2');
  await save.click();
  await expect(page.getByText(/This schedule and workweek start .+ Payrolls already made didn’t change\./)).toBeVisible();
  expect(saves).toEqual([expect.objectContaining({
    pay_schedule: expect.objectContaining({ pay_date_offset_days: 2, time_tracking_cutoff_days: 1 }),
  })]);
});

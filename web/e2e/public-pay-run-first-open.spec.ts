import { test, expect, type Page } from '@playwright/test';
import { retestBaseline, retestShot, retestViewport, retestWidths } from './helpers/retest-small-3-evidence';

// The pay-run workspace should only request what its first view shows. These
// HTTP fixtures are synthetic and contain no real pay.
const item = { id: 3, employee_id: 7, employee_name: 'Casey Example', company_id: 1, employment_type: 'hourly', pay_rate: 10,
  hours_worked: 40, overtime_hours: 0, gross_pay: 400, net_pay: 360, total_deductions: 40, withholding_tax: 20,
  check_number: '1001', check_status: 'prepared', effective_payment_delivery_method: 'paper_check' };
const payPeriod = { id: 2, company_id: 1, start_date: '2026-10-16', end_date: '2026-10-31', pay_date: '2026-11-15', status: 'committed',
  cycle: 'regular', run_purpose: 'regular', payroll_items: [item] };

async function fixture(page: Page, run: object = payPeriod, reviewWarning?: (body: { warning_key: string; reason: string }) => unknown, loans = false): Promise<void> {
  const reads: string[] = [];
  page.on('console', message => { if (message.type() === 'error') console.log(`console error: ${message.text()}`); });
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (route.request().method() === 'GET') reads.push(path);
    if (path.endsWith('/comparison')) {
      await route.fulfill({ status: 404, contentType: 'application/json', body: JSON.stringify({ error: 'No prior period in this fixture' }) });
      return;
    }
    if (path.endsWith('/cable_ticket')) {
      await route.fulfill({ status: 403, contentType: 'application/json', body: JSON.stringify({ error: 'Live updates unavailable in this fixture' }) });
      return;
    }
    let body: unknown = { data: [], meta: { total_pages: 1 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, name: 'Review Admin', email: 'review@example.test', role: 'admin', company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations'] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Synthetic Payroll', active: true, payroll_environment: 'live' }], current_company_id: 1, can_switch_company: false };
    else if (path.endsWith('/companies/1')) body = { company: { id: 1, name: 'Synthetic Payroll' } };
    else if (path === '/admin/pay_periods/2') body = { pay_period: run };
    else if (path === '/admin/pay_periods/2/review_wage_warning' && reviewWarning) body = reviewWarning(route.request().postDataJSON());
    else if (path.endsWith('/checks')) body = { checks: [], meta: { total: 0 } };
    else if (path.endsWith('/non_employee_checks')) body = { non_employee_checks: [] };
    else if (path.endsWith('/supplemental_pay_periods')) body = { supplemental_pay_periods: [] };
    else if (path.endsWith('/timecards')) body = [];
    else if (loans && path === '/admin/employees') body = { data: [{
      id: 7, company_id: 1, first_name: 'Casey', last_name: 'Example', employment_type: 'hourly', status: 'active',
      pay_rate: 10, pay_frequency: 'biweekly',
    }], meta: { total_pages: 1 } };
    else if (path.endsWith('/payroll_field_inputs')) body = { payroll_field_inputs: {
      fields: [], assignments: [],
      ...(loans ? { named_loan_options: [{ loan_id: 8, employee_id: 7, label: 'Demo advance', scheduled_amount: 15, remaining_balance: 60, mode: 'default', eligible: true }] } : {}),
    } };
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
  return reads;
}

const checksTabReads = (path: string) => /\/pay_periods\/2\/checks$|\/check_print_queue$|\/companies\/1$/.test(path);
const activityTabReads = (path: string) => path.endsWith('/timecards');
const reportsTabReads = (path: string) => /\/final_record$|\/check_signoff_preview$|\/transmittal_preview$/.test(path);

test('first open fetches only the Payroll tab, and other tabs load when opened', async ({ page }) => {
  const reads = await fixture(page);
  await page.goto('/companies/1/pay-runs/2/work');
  await expect(page.getByRole('region', { name: 'Payroll workspace' })).toBeVisible();
  const tabs = page.getByRole('navigation', { name: 'Pay-run workspace sections' });
  await page.waitForLoadState('networkidle');
  const firstOpen = [...reads];
  console.log(`first open: ${firstOpen.length} API reads\n  ${firstOpen.join('\n  ')}`);
  expect(firstOpen.filter(checksTabReads)).toEqual([]);
  expect(firstOpen.filter(reportsTabReads)).toEqual([]);
  expect(firstOpen.filter(activityTabReads)).toEqual([]);
  // Results still checks a committed run's FIT deposit for an override.
  expect(firstOpen.filter(path => path.endsWith('/non_employee_checks')).length).toBeLessThanOrEqual(1);

  await tabs.getByRole('link', { name: /Paychecks/ }).click();
  await expect(page.getByRole('region', { name: 'Paychecks workspace' })).toBeVisible();
  await expect.poll(() => reads.filter(checksTabReads).length).toBeGreaterThan(0);

  await tabs.getByRole('link', { name: /Reports/ }).click();
  await expect(page.getByRole('region', { name: 'Reports workspace' })).toBeVisible();
  await expect.poll(() => reads.filter(reportsTabReads).length).toBeGreaterThan(0);

  await tabs.getByRole('link', { name: /Activity/ }).click();
  await expect(page.getByRole('region', { name: 'Activity workspace' })).toBeVisible();
  await expect.poll(() => reads.filter(activityTabReads).length).toBeGreaterThan(0);
});

for (const width of [390, 1280]) {
  test(`wage warnings and a recorded review fit and remain visible at ${width}px`, async ({ page }) => {
    const run = {
      ...payPeriod,
      status: 'calculated',
      pay_date: '2026-11-08',
      wage_warnings: [
        {
          key: 'late-payday', code: 'late_payday',
          message: 'Payday is 8 days after the period ends. Guam generally requires regular wages within 7 days (22 GCA § 3201). Schedule exception reason: Temporary funding schedule.',
          review: null as { reason: string; owner: string; reviewed_at: string } | null,
        },
        {
          key: 'low-rate', code: 'minimum_wage',
          message: 'Casey Example (hourly rate): $9.24/hr is below Guam’s $9.25/hr minimum (22 GCA § 3105). Tips do not count toward this floor.',
          review: null,
        },
      ],
    };
    await page.setViewportSize({ width, height: 900 });
    await fixture(page, run, ({ warning_key, reason }) => {
      expect(warning_key).toBe('late-payday');
      expect(reason).toBe('Checked the saved payment date');
      run.wage_warnings[0].review = { reason, owner: 'Review Admin', reviewed_at: '2026-11-09T08:00:00Z' };
      return { wage_warnings: run.wage_warnings };
    });
    await page.goto('/companies/1/pay-runs/2/work');
    const warnings = page.getByRole('region', { name: 'Guam wage-law warnings' });
    await expect(warnings.getByText(/8 days after the period ends.*Temporary funding schedule/)).toBeVisible();
    await expect(warnings.getByText(/\$9\.24\/hr.*Tips/)).toBeVisible();
    const box = await warnings.boundingBox();
    expect(box!.x).toBeGreaterThanOrEqual(0);
    expect(box!.x + box!.width).toBeLessThanOrEqual(width);

    await warnings.getByRole('button', { name: 'Record review' }).first().click();
    await expect(warnings.getByRole('button', { name: 'Save review' })).toBeDisabled();
    await warnings.getByLabel('Review reason').fill('Checked the saved payment date');
    await warnings.getByRole('button', { name: 'Save review' }).click();
    await expect(warnings.getByText(/Reviewed by Review Admin/)).toBeVisible();
    await expect(warnings.getByText('Checked the saved payment date')).toBeVisible();

    await page.reload();
    await expect(warnings.getByText(/Reviewed by Review Admin/)).toBeVisible();
    await expect(warnings.getByRole('button', { name: 'Record review' })).toHaveCount(1);
  });
}


const sentReview = { id: 9, revision: 2, status: 'pending', published_at: '2026-10-31T00:00:00Z', checksum_short: 'sample' };

for (const width of retestWidths) {
  test(`retest 3: the pay run leads with the client decision at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await fixture(page, {
      ...payPeriod, status: 'approved', client_payroll_approval_required: true,
      payroll_review: { ...sentReview, status: 'changes_requested', change_request_open: true,
        changes_requested_by_name: 'Ari Sample', change_request_note: 'Please check the kitchen hours.' },
    });
    await page.goto('/companies/1/pay-runs/2/work');
    const header = page.getByLabel('Payroll status and attention');
    await expect(header).toContainText(retestBaseline ? 'Client requested changes' : 'Client asked for changes');
    if (!retestBaseline) {
      await expect(header).toContainText(/Client asked for changes.*Approved by your firm/);
      await expect(page.locator('#payroll-commit > summary')).toContainText(/Client asked for changes.*Approved by your firm/);
      await expect(page.locator('#payroll-commit').getByRole('button', { name: 'Commit', exact: true })).toBeDisabled();
    }
    await retestShot(page, header, 'approval', width);
  });

  for (const status of ['pending', 'changes_requested']) {
    test(`round 2: the ${status} client approval link stays next to other attention items at ${width}px`, async ({ page }) => {
      await retestViewport(page, width);
      await fixture(page, {
        ...payPeriod, status: 'approved', client_payroll_approval_required: true, intake_stale_at: '2026-10-31T00:00:00Z',
        payroll_review: { ...sentReview, status, change_request_open: status === 'changes_requested' },
      });
      await page.goto('/companies/1/pay-runs/2/work');
      const header = page.getByLabel('Payroll status and attention');
      await expect(header.getByRole('link', { name: /Source changed/ })).toBeVisible();
      const statusLink = header.getByRole('link', { name: 'See the client approval status' });
      await expect(statusLink).toHaveAttribute('href', /#payroll-commit$/);
      const sentence = status === 'pending' ? 'Waiting for the client to approve' : 'Client asked for changes';
      await expect(header.getByText(sentence, { exact: true })).toHaveCount(1);
      await statusLink.focus();
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/#payroll-commit$/);
    });
  }

  test(`retest 3: the approval panel tells staff who records a yes at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await fixture(page, { ...payPeriod, status: 'approved', client_payroll_approval_required: true, payroll_review: sentReview });
    await page.goto('/companies/1/pay-runs/2/work');
    const panel = page.locator('#payroll-commit');
    const guidance = retestBaseline ? /a firm admin can record it on this page/ : /You can’t record it yourself. Ask your firm admin/;
    await expect(panel.getByText(guidance).first()).toBeVisible();
    if (!retestBaseline) {
      await expect(panel.getByText(guidance)).toHaveCount(1);
      await expect(panel.getByRole('button', { name: 'Record Email Approval' })).toHaveCount(0);
    }
    await retestShot(page, panel.getByText(guidance).last(), 'record-client-yes', width);
  });

  test(`retest 3: staff with client management see the admins they can ask at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await fixture(page, { ...payPeriod, status: 'approved', client_payroll_approval_required: true, payroll_review: sentReview });
    await page.route('**/api/v1/auth/me', route => route.fulfill({ json: {
      user: { id: 6, name: 'Arden Example', role: 'accountant', company_id: 1, assigned_company_ids: [1],
        capabilities: ['payroll_operations'], company_capabilities: { 1: ['manage_client_administration'] } },
    } }));
    await page.route('**/api/v1/admin/portal_notification_recipients', route => route.fulfill({ json: {
      data: { company_id: 1, eligible_users: [
        { name: 'Rin Example', role: 'org_admin' },
        { name: 'Ari Sample', role: 'admin' },
      ] },
    } }));
    await page.goto('/companies/1/pay-runs/2/work');
    const panel = page.locator('#payroll-commit');
    await expect(panel.getByText(/Ask Rin Example or Ari Sample/)).toBeVisible();
    await expect(panel.getByText(/Ask your firm admin/)).toHaveCount(0);
    await expect(panel.getByRole('button', { name: 'Record Email Approval' })).toHaveCount(0);
  });

  test(`retest 3: hours come before loans at ${width}px`, async ({ page }) => {
    await retestViewport(page, width);
    await fixture(page, { ...payPeriod, status: 'draft', includes_recurring_items: true }, undefined, true);
    await page.goto('/companies/1/pay-runs/2/work');
    const hours = page.locator('#payroll-hours');
    const worksheets = hours.locator('[aria-label="Hours worksheet"]');
    await expect(worksheets).toBeAttached();
    const order = await hours.evaluate(step => {
      const worksheet = step.querySelector('[aria-label="Hours worksheet"]')!;
      const loan = step.querySelector('section[aria-label="Linked loan repayments"]')!;
      return Boolean(worksheet.compareDocumentPosition(loan) & Node.DOCUMENT_POSITION_FOLLOWING);
    });
    expect(order).toBe(!retestBaseline);
    const input = hours.getByRole('textbox', { name: /Regular/ }).first();
    await input.focus();
    await expect(input).toBeFocused();
    await retestShot(page, input, 'hours-first', width);
  });
}

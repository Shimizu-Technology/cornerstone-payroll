import { expect, test, type Page } from '@playwright/test';

// The firm has the payday open when the client approves somewhere else.
// Every name and amount here is made up. E2E_EVIDENCE_DIR saves pictures.
const EVIDENCE_DIR = process.env.E2E_EVIDENCE_DIR;
const item = { id: 3, employee_id: 7, employee_name: 'Casey Example', company_id: 1, employment_type: 'hourly', pay_rate: 10,
  hours_worked: 40, overtime_hours: 0, gross_pay: 400, net_pay: 360, total_deductions: 40, withholding_tax: 20, effective_payment_delivery_method: 'paper_check' };
const sent = { id: 9, revision: 1, status: 'pending', published_at: '2027-01-09T01:00:00Z', checksum_short: 'sample', change_request_open: false };
const payday = (review: object) => ({ id: 2, company_id: 1, start_date: '2026-12-20', end_date: '2027-01-02', pay_date: '2027-01-15', status: 'approved',
  cycle: 'regular', run_purpose: 'regular', client_payroll_approval_required: true, payroll_items: [item], payroll_review: review });

async function open(page: Page, extra: object = {}, timeCheck = false) {
  const server = { review: sent as object, paydayReads: 0, reviewReads: 0, timeCheck };
  await page.clock.install({ time: new Date('2027-01-09T02:00:00Z') });
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    const answer = (json: unknown, status = 200) => route.fulfill({ status, json });
    if (path.endsWith('/comparison')) return answer({ error: 'No earlier payday in this fixture' }, 404);
    if (path.endsWith('/cable_ticket')) return answer({ error: 'Live updates unavailable in this fixture' }, 403);
    if (path.endsWith('/auth/me')) return answer({ user: { id: 1, name: 'Review Admin', email: 'review@example.test', role: 'admin', company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations'] } });
    if (path.endsWith('/companies')) return answer({ companies: [{ id: 1, name: 'Synthetic Payroll', active: true, payroll_environment: 'live' }], current_company_id: 1, can_switch_company: false });
    if (path.endsWith('/companies/1')) return answer({ company: { id: 1, name: 'Synthetic Payroll' } });
    if (path === '/admin/pay_periods/2') { server.paydayReads += 1; return answer({ pay_period: { ...payday(server.review), ...extra } }); }
    if (path === '/admin/pay_periods/2/client_review') { server.reviewReads += 1; return answer({ payroll_review: server.review, client_approval_required: true, authorized_client_approvers: [] }); }
    if (path === '/admin/pay_periods/2/source_freshness' && server.timeCheck) {
      const waiting = (server.review as { status: string }).status !== 'approved';
      return answer({ source_freshness: waiting
        ? { applies: true, state: 'awaiting_client_approval', code: null, message: 'Waiting for client approval of this payroll.', commit_allowed: false, disposition_allowed: false, changes: [], dispositions: [] }
        : { applies: true, state: 'fresh', code: null, message: 'Time is up to date.', commit_allowed: true, changes: [], dispositions: [] } });
    }
    if (path.endsWith('/checks')) return answer({ checks: [], meta: { total: 0 } });
    if (path.endsWith('/non_employee_checks')) return answer({ non_employee_checks: [] });
    if (path.endsWith('/supplemental_pay_periods')) return answer({ supplemental_pay_periods: [] });
    if (path.endsWith('/timecards')) return answer([]);
    if (path.endsWith('/payroll_field_inputs')) return answer({ payroll_field_inputs: { fields: [], assignments: [] } });
    return answer({ data: [], meta: { total_pages: 1 } });
  });
  await page.goto('/companies/1/pay-runs/2/work');
  return server;
}

// Moves time on, a second at a time, until the page has asked again. One big
// jump can land before the page has set its timer, or outlast its message.
async function untilAskedAgain(page: Page, server: { reviewReads: number }): Promise<void> {
  const before = server.reviewReads;
  await expect.poll(async () => { await page.clock.runFor(1_000); return server.reviewReads; }, { intervals: [50] }).toBeGreaterThan(before);
}

for (const width of [390, 1280]) {
  test(`Commit opens by itself when the client approves at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    const server = await open(page);
    const header = page.getByLabel('Payroll status and attention');
    const commit = page.locator('#payroll-commit').getByRole('button', { name: 'Commit', exact: true });
    await expect(header).toContainText('Waiting for the client to approve');
    await expect(commit).toBeDisabled();

    // Nothing new from the client: the page asks, and stays as it is.
    const reads = server.paydayReads;
    await untilAskedAgain(page, server);
    expect(server.paydayReads).toBe(reads);

    server.review = { ...sent, status: 'approved', approval_method: 'client_portal', approved_by_name: 'Ari Sample' };
    await untilAskedAgain(page, server);
    await expect(page.getByText('Client approved.', { exact: true })).toBeVisible();
    await expect(header).toContainText('Client approved');
    await expect(header).not.toContainText('Waiting for the client to approve');
    await expect(commit).toBeEnabled();
    if (EVIDENCE_DIR) await page.screenshot({ path: `${EVIDENCE_DIR}/client-approved-${width}.png`, animations: 'disabled' });

    // Answered: it stops asking.
    const asked = server.reviewReads;
    await page.clock.runFor(31_000);
    expect(server.reviewReads).toBe(asked);
  });
}

test('the page says so when the client asks for changes', async ({ page }) => {
  const server = await open(page);
  await expect(page.getByLabel('Payroll status and attention')).toContainText('Waiting for the client to approve');
  server.review = { ...sent, status: 'changes_requested', change_request_open: true, changes_requested_by_name: 'Ari Sample', change_request_note: 'Please check the kitchen hours.' };
  await untilAskedAgain(page, server);
  await expect(page.getByText('The client asked for changes.', { exact: true })).toBeVisible();
  await expect(page.getByLabel('Payroll status and attention')).toContainText('Client asked for changes');
  await expect(page.getByText(/Please check the kitchen hours/).first()).toBeVisible();
});

test('nothing typed is lost when the client answers during “Approve for client”', async ({ page }) => {
  const server = await open(page, { can_override_client_approval: true });
  await page.getByRole('button', { name: 'Approve for client', exact: true }).click();
  const reason = page.getByLabel(/Override reason/);
  await reason.fill('Ari said yes by phone');
  const asked = server.reviewReads;
  server.review = { ...sent, status: 'approved', approval_method: 'client_portal', approved_by_name: 'Ari Sample' };
  await page.clock.runFor(31_000);
  await expect(reason).toHaveValue('Ari said yes by phone');
  await expect(reason).toBeFocused();
  expect(server.reviewReads).toBe(asked);

  await page.getByRole('button', { name: 'Cancel', exact: true }).click();
  await expect(page.getByRole('button', { name: 'Approve for client', exact: true })).toBeVisible();
  await untilAskedAgain(page, server);
  await expect(page.getByLabel('Payroll status and attention')).toContainText('Client approved');
});

test('another admin approving for the client is not called the client’s approval', async ({ page }) => {
  const server = await open(page);
  await expect(page.getByLabel('Payroll status and attention')).toContainText('Waiting for the client to approve');
  server.review = { ...sent, status: 'approved', approval_method: 'cornerstone_override' };
  await untilAskedAgain(page, server);
  await expect(page.getByText('Your firm approved for the client.', { exact: true })).toBeVisible();
  await expect(page.getByText('Client approved.', { exact: true })).toHaveCount(0);
});

test('the time check lets go of Commit when the client approves', async ({ page }) => {
  const server = await open(page, {}, true);
  const commit = page.locator('#payroll-commit');
  await expect(commit.getByText(/Commit is on hold until the client approves this payroll/).first()).toBeVisible();
  server.review = { ...sent, status: 'approved', approval_method: 'client_portal', approved_by_name: 'Ari Sample' };
  await untilAskedAgain(page, server);
  await expect(page.getByLabel('Payroll status and attention')).toContainText('Client approved');
  await expect(commit.getByRole('button', { name: 'Commit', exact: true })).toBeEnabled();
  await expect(page.getByText(/Commit is on hold until the client approves/)).toHaveCount(0);
});

import { expect, test, type Page } from '@playwright/test';

// The rollout counts as ready only people the invite accepts: anyone missing
// what sign-up checks (a date of birth and SSN, or a business's EIN) is under
// Needs info with the reason, and Invite everyone leaves them out.
// Mocked API, fictional people only.
const companyId = 5;
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const person = (id: number, name: string, overrides: Record<string, unknown> = {}) => ({
  id, name, email: `${name.toLowerCase().replace(/\s+/g, '.')}@example.test`, contact_revision: '2026-12-01T00:00:00Z',
  state: 'not_invited', access_id: null, email_problem: null, needs_info_reason: null, email_review_required: false,
  invite_expires_at: null, invite_expired: false, invite_delivery: null, reset_pending: false, can_invite: true, can_resend: false,
  needs_attention: false, own_record: false, ...overrides,
});
const EIN_REASON = "Add the business's 9-digit EIN before inviting this contractor to the employee app. A business signs up with its EIN.";
const DOB_REASON = 'Add a date of birth before inviting this employee to the employee app.';
const SSN_REASON = 'Add a 9-digit SSN before inviting this contractor to the employee app.';

async function mockApi(page: Page, { staff = false } = {}) {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith(`/employee_app_rollout/${companyId}/invite`)) {
      // Printed codes for one business and one person (EmployeeAppRolloutActions#delivery_result).
      const sheet = (name: string, code: string, check: string) => ({ name, code, url: 'https://harbor.example.test/activate',
        expires_at: '2027-01-05T09:00:00Z', phone_sign_in: false, identity_check: check });
      await route.fulfill({ status: 200, json: { data: [
        { id: 2, print: sheet('Harbor Design LLC', 'BCDEFGHJKM', 'ein') },
        { id: 1, print: sheet('Avery Synthetic', 'CDEFGHJKMN', 'dob_ssn') },
      ] } });
      return;
    }
    if (path.endsWith('/auth/me')) {
      body = { user: staff
        ? { id: 2, role: 'org_admin', name: 'Payroll Admin', email: 'payroll.admin@example.test', company_id: companyId, organization_id: 1,
          capabilities: ['payroll_operations', 'manage_organization', 'manage_users'] }
        : { id: 9, role: 'client', client_access_level: 'manager', name: 'Studio Owner', company_id: companyId, organization_id: 1,
          assigned_company_ids: [companyId], capabilities: [] } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Harbor Studio', active: true, payroll_environment: 'live' }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith(`/employee_app_rollout/${companyId}`)) {
      body = { data: {
        enabled: true, can_manage_invites: true, can_print_codes: staff, max_wave_size: 25,
        counts: { ready_to_invite: 2, needs_info: 3, invited: 0, active: 0, needs_contact_details: 0, locked: 0, former: 0 },
        candidates: staff ? [
          { id: 1, name: 'Avery Synthetic', email: 'avery.synthetic@example.test', email_ready: true, email_review_required: false },
          { id: 2, name: 'Harbor Design LLC', email: 'harbor.design.llc@example.test', email_ready: true, email_review_required: false },
        ] : [], todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }, lock_alert: null,
        invite_batch: null,
        people: [
          person(1, 'Avery Synthetic'),
          person(2, 'Harbor Design LLC'),
          person(3, 'Blair Synthetic', { state: 'needs_info', can_invite: false, needs_attention: true, needs_info_reason: DOB_REASON }),
          person(4, 'Casey Synthetic', { state: 'needs_info', can_invite: false, needs_attention: true, needs_info_reason: SSN_REASON }),
          person(5, 'Northwind Signs LLC', { state: 'needs_info', can_invite: false, needs_attention: true, needs_info_reason: EIN_REASON }),
        ],
      } };
    }
    await route.fulfill({ status: 200, json: body });
  });
}

for (const width of [390, 1280]) {
  test(`people missing sign-up details show as Needs info, not ready, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page);
    await page.goto(`/companies/${companyId}/employee-app/rollout`);

    const filters = page.getByRole('group', { name: 'Show only' });
    await expect(filters.getByRole('button', { name: /Not invited/ })).toHaveText('Not invited 2');
    await expect(filters.getByRole('button', { name: /Needs info/ })).toHaveText('Needs info 3');
    await expect(page.getByRole('button', { name: 'Invite everyone not yet invited (2)' })).toBeVisible();

    await filters.getByRole('button', { name: /Needs info/ }).click();
    const list = page.getByRole('list', { name: 'Employees' });
    await expect(list.getByRole('listitem')).toHaveCount(3);
    for (const reason of [DOB_REASON, SSN_REASON, EIN_REASON]) await expect(list.getByText(reason)).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    await list.scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-rollout-needs-info.png` });
  });
}

for (const width of [390, 1280]) {
  test(`a printed sign-up sheet tells a business to bring its EIN at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, { staff: true });
    await page.goto(`/companies/${companyId}/employee-app/rollout`);
    await page.getByRole('button', { name: 'Select all matches' }).click();
    await page.getByRole('button', { name: 'Create printed codes' }).click();

    const sheets = page.locator('article.employee-code-sheet');
    await expect(sheets).toHaveCount(2);
    await expect(sheets.nth(0)).toContainText("Have your business's 9-digit EIN ready, and choose Signing up for a business? Use its EIN instead.");
    await expect(sheets.nth(0)).not.toContainText('Social Security');
    await expect(sheets.nth(1)).toContainText('Have your date of birth and the last four digits of your Social Security number ready.');
    if (screenshotDir) await page.getByRole('dialog').screenshot({ path: `${screenshotDir}/${width}-printed-sheet-business.png` });
  });
}

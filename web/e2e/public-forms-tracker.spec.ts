import { expect, test, type Page } from '@playwright/test';

// A client manager runs the W-4 and W-9 tracker without Cornerstone: filters on one scrolling
// line, the "No W-4 ever received" staff decision, the redo-all option, and the bulk invite preview
// with the people left out. Every call is mocked with fictional people. Set CAPTURE_EVIDENCE=1 to write
// docs/evidence/pr-onboarding-mvp1-forms-tracker/.
const EVIDENCE_DIR = '../docs/evidence/pr-onboarding-mvp1-forms-tracker';
const companyId = 7;

const base = {
  form: 'w4', due_on: null, next_action: 'Send W-4 invite, print a code, sign in person, or upload paper', request_line: null,
  has_email: true, app_state: 'not_invited', no_email: false, never_received: false, redo_needed: false, send_block: null,
  open_request_on: null, default_selected: false, wording: 'please_complete', search: null,
};
const rows = [
  { ...base, employee_id: 1, name: 'Avery Synthetic', status: 'missing', status_label: 'Missing', masked_email: 'a••••@example.test',
    never_received: true, default_selected: true },
  { ...base, employee_id: 2, name: 'Blake Synthetic', status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper',
    masked_email: 'b••••@example.test', wording: 'redo_requested', redo_needed: true, default_selected: true },
  { ...base, employee_id: 3, name: 'Casey Synthetic', status: 'missing', status_label: 'Missing', has_email: false, masked_email: null,
    no_email: true, never_received: true, send_block: 'Add email first' },
  { ...base, employee_id: 4, name: 'Devon Synthetic', status: 'signed_in_app', status_label: 'Signed in the app', next_action: 'Ask for a new 2027 W-4',
    masked_email: 'd••••@example.test', wording: 'redo_requested', redo_needed: true, default_selected: true,
    request_line: 'Sent Dec 18 · Signed up, W-4 not started', open_request_on: '2026-12-18' },
  { ...base, employee_id: 5, name: 'Emery Synthetic Contractor', form: 'w9', status: 'missing_no_tin', status_label: 'Missing — no TIN',
    next_action: 'Send a W-9 request from the employee page, or upload paper',
    masked_email: 'e••••@example.test', wording: null, send_block: 'W-9 requests are sent from the employee page' },
];

async function mockApi(page: Page, trackerOverrides: Record<string, unknown> = {}) {
  const previews: number[][] = [];
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: { id: 9, role: 'client', client_access_level: 'manager', name: 'Restaurant Owner', company_id: companyId,
        organization_id: 1, organization_name: 'Synthetic Payroll Partners', assigned_company_ids: [companyId], capabilities: [] } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Harbor Synthetic Co', active: true, payroll_environment: 'live', organization_id: 1,
        organization_name: 'Synthetic Payroll Partners' }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith(`/forms_tracker/${companyId}/preview`)) {
      const ids = (request.postDataJSON() as { employee_ids: number[] }).employee_ids;
      previews.push(ids);
      body = { data: {
        recipients: rows.filter((item) => ids.includes(item.employee_id) && !item.open_request_on).map((item) => ({
          employee_id: item.employee_id, name: item.name, masked_email: item.masked_email, wording: item.wording, status_label: item.status_label,
        })),
        excluded: [{ employee_id: 4, name: 'Devon Synthetic', reason: 'Already asked on Dec 18' }],
        max_size: 50, daily_remaining: 200, online_open: false,
      } };
    } else if (path.endsWith(`/forms_tracker/${companyId}`)) {
      body = { data: {
        company_id: companyId, rows,
        counts: { w4: 4, w9: 1, missing: 3, no_email: 1, never_received: 2, redo_needed: 2, open_request: 1, by_status: {} },
        setting: { redo_all: true, redo_all_since: '2026-12-20' }, batch: null, app_enabled: true, online_w4_open: false,
        w4_form_year: 2027, max_batch_size: 50, daily_remaining: 200,
        permissions: { view_only: false, can_send: true, can_record_search: true, can_change_setting: true, can_print_codes: false, staff: false },
        ...trackerOverrides,
      } };
    }
    await route.fulfill({ json: body });
  });
  return previews;
}

async function capture(page: Page, name: string, width: number) {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(600); // let dialogs finish sliding in
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: name === '01-tracker' && width > 600 });
}

for (const width of [390, 1280]) {
  test(`a client manager reviews the forms tracker and previews a bulk W-4 invite at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const previews = await mockApi(page);
    await page.goto(`/companies/${companyId}/employees/forms`);

    await expect(page.getByRole('heading', { name: 'W-4 and W-9 tracker' })).toBeVisible();
    const list = page.getByRole('list', { name: 'Workers and their forms' });
    await expect(list.getByText('Blake Synthetic')).toBeVisible();
    // The filters stay on one line and scroll sideways inside their own row.
    const chips = page.getByTestId('forms-filter-chips');
    const tops = await chips.locator('button').evaluateAll((buttons) => buttons.map((button) => button.getBoundingClientRect().top));
    expect(new Set(tops.map(Math.round)).size).toBe(1);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
    await expect(page.getByText(/Online W-4 signing isn.t on/).first()).toBeVisible();
    await capture(page, '01-tracker', width);

    // "No W-4 ever received" is its own pile, a staff decision.
    await chips.getByRole('button', { name: /No W-4 ever received/ }).click();
    await expect(list.getByText('Avery Synthetic')).toBeVisible();
    await expect(list.getByText('Casey Synthetic')).toBeVisible();
    await expect(list.getByText('Blake Synthetic')).toHaveCount(0);
    await capture(page, '02-never-received', width);
    await chips.getByRole('button', { name: /^All/ }).click();

    // Ask everyone is on, so the people who need a new form start selected.
    await expect(page.getByRole('checkbox', { name: 'Select Blake Synthetic for a W-4 invite' })).toBeChecked();
    await expect(page.getByRole('checkbox', { name: 'Select Casey Synthetic for a W-4 invite' })).toBeDisabled();
    await page.getByRole('button', { name: /Review and send W-4 invites/ }).click();
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByRole('heading', { name: 'Will be sent (2)' })).toBeVisible();
    await expect(dialog.getByRole('heading', { name: 'Left out (1)' })).toBeVisible();
    await expect(dialog.getByText('Already asked on Dec 18')).toBeVisible();
    expect(previews[0].sort()).toEqual([1, 2, 4]);
    await capture(page, '03-preview', width);
  });
}

// A company without the employee app, with the emailed W-4 link on: bulk W-4 invites
// still go out, as links (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §3).
for (const width of [390, 1280]) {
  test(`a company without the employee app sends bulk W-4 invites as emailed links at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const previews = await mockApi(page, { app_enabled: false, w4_link_enabled: true, online_w4_open: true });
    await page.goto(`/companies/${companyId}/employees/forms`);

    await expect(page.getByRole('heading', { name: 'W-4 and W-9 tracker' })).toBeVisible();
    await expect(page.getByText(/W-4 invites go out as an emailed link/)).toBeVisible();
    await expect(page.getByText(/W-4 invites can.t go out/)).toHaveCount(0);
    await expect(page.getByText(/Online W-4 signing isn.t on/)).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);

    const send = page.getByRole('button', { name: /Review and send W-4 invites/ });
    await expect(send).toBeEnabled();
    await send.click();
    await expect(page.getByRole('dialog').getByRole('heading', { name: 'Will be sent (2)' })).toBeVisible();
    expect(previews[0].sort()).toEqual([1, 2, 4]);
  });
}

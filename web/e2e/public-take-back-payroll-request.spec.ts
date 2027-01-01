import { captureReasonDialog, confirmTwice } from './reason-dialog';
import { expect, test, type Page, type Route } from '@playwright/test';

// Piece 2a: a client manager takes back a change request on a payroll draft,
// then can approve it; the firm sees that it was taken back. 390 and 1280 px,
// every API call mocked with a made-up firm and restaurant.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/take-back-request/.
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/take-back-request';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';
const acknowledgement = 'I approve this exact payroll review revision for processing.';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  client_payroll_approval_required: true, payroll_environment: 'live', test_workspace: false, practice_portal: false,
  workspace_can_write: true, workspace_write_permissions: null,
};

const asked = {
  id: 91, revision: 2, status: 'changes_requested', published_at: '2026-12-29T01:30:00Z', checksum_short: 'aaaaaaaaaaaa', acknowledgement,
  changes_requested_at: '2026-12-29T03:10:00Z', changes_requested_by_name: 'Wren Example',
  change_request_note: 'Mia worked a double on Saturday. Please add 6 hours.', change_request_open: true,
  change_request_withdrawn_at: null, change_request_withdrawn_by_name: null, notification_status: 'sent',
};
const takenBack = {
  ...asked, status: 'superseded', change_request_open: false, superseded_at: '2026-12-29T03:40:00Z',
  supersession_reason: 'The change request was taken back. The same payroll was shared again for approval.',
  change_request_withdrawn_at: '2026-12-29T03:40:00Z', change_request_withdrawn_by_name: 'Wren Example',
};
const sharedAgain = {
  id: 92, revision: 3, status: 'pending', published_at: '2026-12-29T01:30:00Z', checksum_short: 'aaaaaaaaaaaa', acknowledgement,
  changes_requested_at: null, changes_requested_by_name: null, change_request_note: null, change_request_open: false,
  change_request_withdrawn_at: null, change_request_withdrawn_by_name: null, notification_status: null,
};

const approvedAgain = { ...sharedAgain, status: 'approved', approved_at: '2026-12-29T03:45:00Z', approved_by_name: 'Wren Example',
  approval_method: 'client_portal', notification_status: 'queued' };

const line = (id: number, name: string, method: string, gross: string, net: string) => ({
  id, employee_id: id, employee_name: name, employment_type: 'hourly', payment_method: method, salary_type: null, contractor_pay_type: null,
  total_hours: '80.0', hours_worked: '80.0', overtime_hours: '0.0', pay_rate: '14.00', gross_pay: gross, net_pay: net,
  withholding_tax: '40.00', social_security_tax: '30.00', medicare_tax: '7.00', taxes_total: '77.00', total_deductions: '77.00',
  additional_withholding: '0.00', additional_medicare_tax: '0.00', state_withheld: 0, retirement_payment: '0.00', roth_retirement_payment: '0.00',
  retirement_total: '0.00', loan_payment: '0.00', loan_deduction: '0.00', insurance_payment: '0.00', non_taxable_additions_total: '0.00',
  reported_tips: '0.0', tips_paid_in_cash: '0.0', tips_in_check: '0.0', other_deductions: '0.00', pay_stub_available: false, effective_check_date: '2026-12-31',
});
const items = [line(801, 'Mia Santos', 'paper_check', '1120.00', '1043.00'), line(802, 'Leo Perez', 'direct_deposit', '1120.00', '1043.00')];

type Stage = 'asked' | 'taken_back' | 'approved';
function clientPeriod(stage: Stage) {
  return {
    id: 702, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'approved',
    run_purpose: 'regular', includes_base_salary: true, employee_count: 2, total_gross: '2240.00', total_net: '2086.00',
    client_payroll_approval_required: true,
    payroll_review: stage === 'asked' ? asked : stage === 'approved' ? approvedAgain : sharedAgain,
    payroll_review_history: stage === 'asked' ? [asked] : [stage === 'approved' ? approvedAgain : sharedAgain, takenBack],
    can_decide_payroll_review: stage === 'taken_back', can_take_back_change_request: stage === 'asked',
    can_download_payroll: false, payroll_items: items,
  };
}

async function mockClient(page: Page, state: { stage: Stage; posts: unknown[]; approvals: unknown[] }): Promise<void> {
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/pay_periods/702**', route => {
    const url = new URL(route.request().url());
    if (url.pathname.endsWith('/take_back_change_request') && route.request().method() === 'POST') {
      state.posts.push(route.request().postDataJSON());
      state.stage = 'taken_back';
      return json(route, { payroll_review: sharedAgain });
    }
    if (url.pathname.endsWith('/approve_review') && route.request().method() === 'POST') {
      state.approvals.push(route.request().postDataJSON());
      state.stage = 'approved';
      return json(route, { payroll_review: approvedAgain });
    }
    if (url.pathname.endsWith('/client/pay_periods/702')) return json(route, { pay_period: clientPeriod(state.stage) });
    return json(route, { error: 'Not found' }, 404);
  });
}

const staffPeriod = {
  id: 702, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'approved',
  cycle: 'regular', run_purpose: 'regular', client_payroll_approval_required: true, can_record_client_approval: true,
  can_override_client_approval: true, payroll_review: sharedAgain, payroll_review_history: [sharedAgain, takenBack],
  payroll_items: items.map(item => ({ ...item, company_id: 97, check_status: 'prepared', effective_payment_delivery_method: item.payment_method })),
};

async function mockFirm(page: Page, getPeriod: () => unknown = () => staffPeriod, role = 'admin'): Promise<void> {
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path.endsWith('/comparison')) return json(route, { error: 'No prior period in this fixture' }, 404);
    if (path.endsWith('/cable_ticket')) return json(route, { error: 'Live updates unavailable in this fixture' }, 403);
    let body: unknown = { data: [], meta: { total_pages: 1 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, name: 'Dana Lead', email: 'dana.lead@example.test', role, company_id: 97, assigned_company_ids: [97], capabilities: ['payroll_operations'] } };
    else if (path.endsWith('/companies')) body = { companies: [company], current_company_id: 97, can_switch_company: false };
    else if (path.endsWith('/companies/97')) body = { company };
    else if (path === '/admin/pay_periods/702') body = { pay_period: getPeriod() };
    else if (path.endsWith('/checks')) body = { checks: [], meta: { total: 0 } };
    else if (path.endsWith('/non_employee_checks')) body = { non_employee_checks: [] };
    else if (path.endsWith('/supplemental_pay_periods')) body = { supplemental_pay_periods: [] };
    else if (path.endsWith('/timecards')) body = [];
    else if (path.endsWith('/payroll_field_inputs')) body = { payroll_field_inputs: { fields: [], assignments: [] } };
    return json(route, body);
  });
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
}

for (const viewport of VIEWPORTS) {
  test.describe(`Take back a payroll change request at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('a client manager takes back their request, then can approve the same draft', async ({ page }) => {
      const state = { stage: 'asked' as Stage, posts: [] as unknown[], approvals: [] as unknown[] };
      await mockClient(page, state);
      await page.goto('/companies/97/pay-runs/702/overview');
      const box = page.getByRole('status').filter({ hasText: 'You asked for a change' });
      await expect(box).toBeVisible();
      const takeBack = box.getByRole('button', { name: 'Take back my request' });
      await takeBack.scrollIntoViewIfNeeded();
      await shot(page, 'client-asked', viewport.width);

      await takeBack.click();
      await expect(box.getByText('Take back your request?')).toBeVisible();
      await expect(box).toContainText(`${FIRM} won’t make this change. This same draft comes back to you, and you can approve it or ask for a change again.`);
      await box.getByRole('button', { name: 'Keep my request' }).scrollIntoViewIfNeeded();
      await shot(page, 'client-confirm', viewport.width);
      await noSidewaysScroll(page);

      await box.getByRole('button', { name: 'Take back my request' }).click();
      await expect(page.getByText('Request taken back. You can approve this payroll or ask for a change again.')).toBeVisible();
      expect(state.posts).toEqual([{ revision_id: 91 }]);
      await expect(page.getByText('You asked for a change')).toHaveCount(0);
      const approve = page.getByRole('button', { name: 'Approve this payroll' });
      await approve.scrollIntoViewIfNeeded();
      await shot(page, 'client-after', viewport.width);

      await page.getByText('What happened so far').click();
      const history = page.locator('details').filter({ hasText: 'What happened so far' });
      await expect(history).toContainText('Request taken back');
      await expect(history).toContainText('Taken back by Wren Example');
      await expect(history).toContainText('Change asked for by Wren Example');
      await history.scrollIntoViewIfNeeded();
      await shot(page, 'client-history', viewport.width);
      await noSidewaysScroll(page);

      // The approval goes to the draft shared again, not the row taken back.
      await page.getByRole('checkbox').check();
      await approve.click();
      await expect.poll(() => state.approvals).toEqual([{ revision_id: 92, acknowledgement }]);
      expect(state.posts).toEqual([{ revision_id: 91 }]);
      await expect(page.getByRole('button', { name: 'Approve this payroll' })).toHaveCount(0);
    });

    test('the firm sees that the client took back their request', async ({ page }) => {
      await mockFirm(page);
      await page.goto('/companies/97/pay-runs/702/work');
      const note = page.getByText('Wren Example took back their change request');
      await expect(note).toBeVisible();
      await expect(page.getByText(/The same payroll is waiting for the client’s approval again\. You don’t need to change anything\./)).toBeVisible();
      await note.scrollIntoViewIfNeeded();
      await shot(page, 'firm-pay-run', viewport.width);

      await page.getByText('Earlier client change requests').click();
      const earlier = page.getByText('Earlier client change requests').locator('xpath=..');
      await expect(earlier).toContainText('Taken back by Wren Example');
      await earlier.scrollIntoViewIfNeeded();
      await shot(page, 'firm-earlier-requests', viewport.width);
      await noSidewaysScroll(page);
    });
  });
}

for (const viewport of VIEWPORTS) {
  test(`taking back payroll approval keeps the reason at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    let period = { ...staffPeriod, payroll_review: asked };
    await mockFirm(page, () => period);
    const requests: unknown[] = [];
    await page.route('**/admin/pay_periods/702/unapprove', async route => {
      requests.push(route.request().postDataJSON());
      if (requests.length === 1) return json(route, { error: 'Could not take back approval. Try again.' }, 422);
      period = { ...period, status: 'calculated' };
      return json(route, { pay_period: { ...period, payroll_review: null } });
    });
    await page.goto('/companies/97/pay-runs/702/work');
    const opener = page.getByRole('button', { name: 'Unapprove to make changes', exact: true }).first();
    await opener.click();
    const dialog = page.getByRole('dialog', { name: 'Take back approval?' });
    const reason = dialog.getByRole('textbox');
    const confirm = dialog.getByRole('button', { name: 'Take back approval', exact: true });
    await expect(reason).toHaveValue(asked.change_request_note);
    await expect(dialog).toContainText("This withdraws the client's review and any approval.");
    await captureReasonDialog(page, dialog, 'take-back-approval');
    await reason.fill('Short');
    await confirm.click();
    await expect(dialog.getByRole('alert')).toContainText('10 to 1,000 characters');
    await expect(reason).toHaveValue('Short');
    await dialog.getByRole('button', { name: 'Cancel' }).click();
    await expect(opener).toBeFocused();
    expect(requests).toHaveLength(0);

    await opener.click();
    await reason.fill('Correct the example hours.');
    await confirmTwice(confirm);
    await expect(dialog.getByRole('alert')).toContainText('Could not take back approval.');
    await expect(reason).toHaveValue('Correct the example hours.');
    expect(requests).toEqual([{ reason: 'Correct the example hours.', change_request_revision_id: asked.id }]);
    await confirmTwice(confirm);
    await expect(dialog).toHaveCount(0);
    expect(requests).toHaveLength(2);
  });
}

test('staff search and the phone client picker open the existing add client form', async ({ page }) => {
  await mockFirm(page);
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto('/companies/97/pay-runs/702/work');
  // The shortcut only works once the page has loaded.
  await expect(page.getByRole('button', { name: /Find a page or client/ })).toBeVisible();
  await page.keyboard.press('Control+k');
  const search = page.getByRole('dialog', { name: 'Find a page or client' });
  await search.getByRole('textbox').fill('Add a client');
  await search.getByRole('button', { name: /Add a client/ }).click();
  await expect(page.getByRole('heading', { name: 'New Client', exact: true })).toBeVisible();

  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto('/companies/97/pay-runs/702/work');
  await page.getByRole('button', { name: /Switch client/ }).click();
  const picker = page.getByRole('dialog', { name: 'Switch client' });
  await picker.getByRole('button', { name: /Add a client/ }).click();
  await expect(page.getByRole('heading', { name: 'New Client', exact: true })).toBeVisible();
});

test('staff who cannot add clients cannot find or open the new client form', async ({ page }) => {
  await mockFirm(page, () => staffPeriod, 'accountant');
  await page.goto('/companies/97/pay-runs/702/work');
  // The shortcut only works once the page has loaded.
  await expect(page.getByRole('button', { name: /Find a page or client/ })).toBeVisible();
  await page.keyboard.press('Control+k');
  const search = page.getByRole('dialog', { name: 'Find a page or client' });
  await search.getByRole('textbox').fill('Add a client');
  // Find offers to search Employees for the typed words; no Add a client action.
  await expect(search.getByRole('button', { name: /^Add a client/ })).toHaveCount(0);
  await expect(search.getByRole('button', { name: 'Search Employees for “Add a client”' })).toBeVisible();
  await page.goto('/settings/clients?add=1');
  await expect(page.getByRole('heading', { name: 'Client list', level: 1 })).toBeVisible();
  await expect(page.getByRole('heading', { name: 'New Client', exact: true })).toHaveCount(0);
});

for (const height of [720, 560]) {
  test(`the last client in the menu can be picked on a ${height}px tall screen`, async ({ page }) => {
    await mockFirm(page);
    const others = Array.from({ length: 12 }, (_, i) => ({ ...company, id: 200 + i, name: `Reef Shop ${i + 1}` }));
    await page.route(/\/api\/v1\/(admin\/)?companies(\?|$)/, route => json(route, {
      companies: [company, ...others], current_company_id: 97, can_switch_company: true,
    }));
    await page.setViewportSize({ width: 1280, height });
    await page.goto('/companies/97/pay-runs/702/work');
    const menu = page.getByRole('navigation', { name: 'Main menu' });
    await menu.getByRole('button', { name: /Harbor Finch Kitchen/ }).click();
    const list = page.getByRole('group', { name: 'Payroll clients' });
    await expect(list.getByRole('link', { name: 'Add a client' })).toBeInViewport({ ratio: 1 });
    // A search with no match shrinks the menu; clearing it must leave the whole list reachable again.
    const search = list.getByRole('searchbox', { name: 'Search clients' });
    await search.fill('no such client');
    await expect(list.getByText(/No clients match/)).toBeVisible();
    await search.fill('');
    // The same after the window was shorter for a while.
    await page.setViewportSize({ width: 1280, height: height - 120 });
    await page.setViewportSize({ width: 1280, height });
    const fits = await list.evaluate(panel => panel.getBoundingClientRect().bottom <= panel.closest('nav')!.getBoundingClientRect().bottom);
    expect(fits).toBe(true);
    await list.getByRole('button', { name: 'Reef Shop 12' }).scrollIntoViewIfNeeded();
    await shot(page, `client-list-${height}-tall`, 1280);
    await list.getByRole('button', { name: 'Reef Shop 12' }).click({ timeout: 5000 });
    await expect(page).toHaveURL(/\/companies\/211\//);
  });
}

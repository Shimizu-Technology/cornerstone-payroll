import { expect, test, type Page } from '@playwright/test';

// p2.ux.3c: on a 390px phone every Tax list keeps its filters to one sideways
// chip row (the rest behind More filters) and no page scrolls sideways; the
// return page shows its preparer and reviewer above the tabs and starts a
// transmittal with the client and return already chosen. Every person,
// business and number here is fictional; the API is mocked.

type Json = Record<string, unknown>;

const PHONE = { width: 390, height: 844 } as const;

const client = {
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample.taxpayer@example.com', phone: '671-555-0100', filing_status: 'single', system_kind: null, internal: false,
  archived: false, archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
};
const clientDetail = {
  ...client, date_of_birth: null, has_date_of_birth: false, spouse_name: null, spouse_dob: null, has_spouse_dob: false,
  mailing_address: null, notification_preference: 'email', has_tax_returns: true, is_new_client: false, has_prior_year_return: true,
  changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null, has_crypto_transactions: false, other_income: null,
  comments: null, wants_direct_deposit: false, bank_account_type: null, bank_routing_number: null, bank_account_number: null,
  has_bank_details: false, legacy_source_id: null, contacts: [], dependents: [], service_types: [],
};
const stages = [
  { id: 1, name: 'In Preparation', slug: 'in_preparation', description: null, color: '#3B82F6', position: 0, notify_client: false, is_active: true,
    requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: 'in_preparation' },
  { id: 2, name: 'In Review', slug: 'in_review', description: null, color: '#3B82F6', position: 5, notify_client: false, is_active: true,
    requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: 'in_review' },
];
const taxReturn: Json = {
  id: 71, tax_client_id: 11, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'individual', form_type: '1040',
  jurisdiction: 'guam', source: 'admin_created', priority: 'normal', due_on: '2027-04-15',
  stage: { id: 2, name: 'In Review', slug: 'in_review', color: '#3B82F6', is_terminal: false, portal_action_kind: 'none' },
  assigned_to: { id: 5, name: 'Morgan Preparer' }, reviewed_by: { id: 6, name: 'Riley Checker' }, filing_status: 'not_filed', filed_at: null,
  signature_status: 'requested', tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0, payment_status: 'unpaid',
  final_fee_cents: 25000, balance_due_cents: 25000, portal_visible: false, documents_enabled: true, notice_category: null,
  received_at: '2026-12-01T00:00:00Z', completed_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
  drt_confirmation: null, irs_confirmation: null, signature_requested_at: null, signed_at: null, tax_outcome_notes: null,
  base_fee_cents: 25000, fee_line_items: [], fee_line_items_total_cents: 0, gross_fee_cents: 25000, discount_amount_cents: 0,
  discount_reason: null, amount_paid_cents: 0, credit_cents: 0, paid_at: null, payment_notes: null, linked_invoice_id: null, notes: null,
  notice_number: null, notice_received_on: null, payroll_notice_reference: null, related_tax_return_id: null, income_sources: [], events: [],
};
const transmittal = {
  id: 9, transmittal_number: 'TR-2026-0001', status: 'draft', tax_client_id: 11, client_display_name: 'Sample Taxpayer', tax_return_id: 71,
  tax_return: { id: 71, tax_year: 2026, return_type: 'individual', form_type: '1040' }, transmittal_date: '2026-12-08', item_count: 1,
  items_total_cents: 0, recipient_name: null, sent_at: null, acknowledged_at: null, created_by: { id: 3, name: 'Avery Admin' },
  editable: true, created_at: '2026-12-08T00:00:00Z', updated_at: '2026-12-08T00:00:00Z',
};
const auditEntry = {
  id: 1, occurred_at: '2026-12-08T00:15:00.000Z', occurred_at_chst: '2026-12-08T10:15:00+10:00', event_category: 'read',
  action: 'api/v1/tax_practice/clients#index', outcome: 'success', http_status: 200, actor_type: 'staff', actor_user_id: 3,
  actor_name: 'Avery Admin', resource_type: null, resource_id: null, tax_client_id: null, tax_client_name: null, reason: null,
  request_id: 'req-1', ip_address: '203.0.113.5', user_agent: 'Example Browser', metadata: {},
};
const meta = (total: number) => ({ page: 1, per_page: 50, total });

async function mockApi(page: Page, taxStaff = true): Promise<string[]> {
  const listRequests: string[] = [];
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });
    if (path.startsWith('/tax_practice/')) listRequests.push(`${path}${url.search}`);

    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'admin@example.test', name: 'Avery Admin', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 7, company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7],
          capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: taxStaff, tax_workspace_active: taxStaff },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Payroll', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/tax_practice/context') {
      return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' });
    }
    if (path === '/tax_practice/staff_members') {
      return json({ staff_members: [
        { id: 3, name: 'Avery Admin', tax_role: 'admin' }, { id: 5, name: 'Morgan Preparer', tax_role: 'employee' }, { id: 6, name: 'Riley Checker', tax_role: 'employee' },
      ] });
    }
    const query = url.searchParams.get('q');
    const phoneMatch = query?.replace(/\D/g, '') === '6715550100';
    const letter = { ...taxReturn, id: 72, return_type: 'notice', notice_number: 'DRT-EXAMPLE-143' };
    if (path === '/tax_practice/clients') {
      const clients = !query || phoneMatch ? [client] : [];
      return json({ clients, meta: meta(clients.length) });
    }
    if (path === '/tax_practice/clients/11') return json({ client: clientDetail });
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: stages });
    if (path === '/tax_practice/returns') {
      const returns = !query || phoneMatch ? [taxReturn] : query === letter.notice_number ? [letter] : [];
      return json({ returns, meta: meta(returns.length) });
    }
    if (path === '/tax_practice/returns/72') return json({ return: letter });
    if (path === '/tax_practice/returns/71') return json({ return: taxReturn });
    if (path === '/tax_practice/transmittals') return json({ transmittals: [transmittal], meta: meta(1) });
    if (path === '/tax_practice/audit_logs') return json({ audit_logs: [auditEntry], meta: { per_page: 50, has_more: false, next_cursor: null } });
    if (path === '/tax_practice/operation_tasks') return json({ operation_tasks: [], meta: meta(0) });
    if (path === '/tax_practice/operation_cycles') return json({ operation_cycles: [], meta: meta(0) });
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: meta(0) });
    return json({ error: 'Not mocked' }, 404);
  });
  return listRequests;
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll, `page is ${widths.scroll}px wide in a ${widths.inner}px window`).toBeLessThanOrEqual(widths.inner);
}

/** The chip row stays one line: every chip is centred on the same line and the row is one chip tall. */
async function expectOneLineChipRow(page: Page, groupName: string): Promise<void> {
  const group = page.getByRole('group', { name: groupName });
  await expect(group).toBeVisible();
  const layout = await group.evaluate((element) => {
    const children = Array.from(element.children).filter((child) => (child as HTMLElement).offsetParent !== null);
    const centres = new Set(children.map((child) => {
      const box = child.getBoundingClientRect();
      return Math.round(box.top + box.height / 2);
    }));
    return { rows: centres.size, height: element.getBoundingClientRect().height, wrap: getComputedStyle(element).flexWrap };
  });
  expect(layout.wrap).toBe('nowrap');
  expect(layout.rows).toBe(1);
  expect(layout.height).toBeLessThan(80);
}

test.describe('Tax lists at 390px', () => {
  test.use({ viewport: PHONE, hasTouch: true, isMobile: true });

  const LISTS = [
    { path: '/tax/returns', group: 'Which returns to show', ready: 'Returns' },
    { path: '/tax/clients', group: 'Which clients', ready: 'Tax clients' },
    { path: '/tax/operations', group: 'Whose tasks', ready: 'Recurring work' },
    { path: '/tax/transmittals', group: 'Which transmittals', ready: 'Transmittals' },
    { path: '/tax/audit-logs', group: 'Outcome', ready: 'Tax audit log' },
  ] as const;

  for (const list of LISTS) {
    test(`${list.path} keeps filters to one line with no sideways page scroll`, async ({ page }) => {
      await mockApi(page);
      await page.goto(list.path);
      await expect(page.getByRole('heading', { level: 1, name: list.ready })).toBeVisible();
      await expectOneLineChipRow(page, list.group);
      await expectNoSidewaysScroll(page);

      const more = page.getByRole('button', { name: /^(More filters|Filters)/ }).first();
      await more.click();
      await expect(more).toHaveAttribute('aria-expanded', 'true');
      await expectNoSidewaysScroll(page);
    });
  }

  test('Returns hides its dropdowns behind More filters until asked', async ({ page }) => {
    await mockApi(page);
    await page.goto('/tax/returns');
    await expect(page.getByRole('heading', { level: 1, name: 'Returns' })).toBeVisible();
    await expect(page.getByLabel('Tax year')).toHaveCount(0);
    await page.getByRole('button', { name: /More filters/ }).click();
    for (const label of ['Tax year', 'Open or finished', 'Status', 'Reviewer', 'Type', 'Agency', 'Payment']) await expect(page.getByLabel(label, { exact: true })).toBeVisible();
    await expectNoSidewaysScroll(page);
  });

  test('Transmittals open on Open (drafts and sent)', async ({ page }) => {
    const requests = await mockApi(page);
    await page.goto('/tax/transmittals');
    await expect(page.getByRole('button', { name: 'Open', exact: true })).toHaveAttribute('aria-pressed', 'true');
    expect(requests.some((request) => request.startsWith('/tax_practice/transmittals?') && request.includes('status=open'))).toBe(true);
  });

  test('the return page shows who has it above the fold and hands documents over with the client and return chosen', async ({ page }) => {
    await mockApi(page);
    await page.goto('/tax/returns/71');
    const person = page.getByRole('combobox', { name: /^Person assigned to/ });
    await expect(person.locator('option:checked')).toHaveText(/Morgan Preparer/);
    const box = await person.boundingBox();
    expect(box && box.y + box.height).toBeLessThanOrEqual(PHONE.height);
    await page.getByRole('button', { name: 'Details' }).click();
    await expect(page.getByLabel('Reviewer').locator('option:checked')).toHaveText(/Riley Checker/);
    await expectNoSidewaysScroll(page);

    await page.getByRole('button', { name: /^Show Also for/ }).click();
    await page.getByRole('link', { name: /Hand over documents/ }).click();
    await expect(page).toHaveURL(/\/tax\/transmittals\?new=1&client=11&return=71/);
    const dialog = page.getByRole('dialog', { name: 'New transmittal' });
    await expect(dialog).toBeVisible();
    await expect(dialog.getByText('Sample Taxpayer')).toBeVisible();
    await expect(dialog.getByLabel('Return (optional)')).toHaveValue('71');
    const dialogWidths = await dialog.evaluate((element) => ({ scroll: element.scrollWidth, client: element.clientWidth }));
    expect(dialogWidths.scroll).toBeLessThanOrEqual(dialogWidths.client);
    await expectNoSidewaysScroll(page);
  });
});

for (const viewport of [PHONE, { width: 1280, height: 800 }]) {
  test(`Find opens Tax clients, returns and letters at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockApi(page);
    await page.goto('/app');
    const find = page.getByRole('button', { name: /Find a page or client/ });
    await find.click();
    const input = page.getByRole('textbox', { name: 'Find a page or client' });
    await input.fill('6715550100');
    await expect(page.getByRole('button', { name: /Sample Taxpayer.*Tax return/ })).toBeVisible();
    await input.press('Enter');
    await expect(page).toHaveURL(/\/tax\/clients\/11$/);
    await expect(page.getByRole('heading', { level: 1, name: 'Sample Taxpayer' })).toBeVisible();

    await find.click();
    await input.fill('671-555-0100');
    await expect(page.getByRole('button', { name: /Sample Taxpayer.*Tax client/ })).toBeVisible();
    await page.getByRole('button', { name: /Sample Taxpayer.*Tax return/ }).click();
    await expect(page).toHaveURL(/\/tax\/returns\/71$/);
    await expect(page.getByText(/2026.*Form 1040/)).toBeVisible();

    await find.click();
    await input.fill('DRT-EXAMPLE-143');
    await page.getByRole('button', { name: /Sample Taxpayer.*Tax letter.*DRT-EXAMPLE-143/ }).click();
    await expect(page).toHaveURL(/\/tax\/returns\/72$/);
    await expect(page.getByText(/2026 Notice response.*DRT-EXAMPLE-143/)).toBeVisible();
    if (viewport.width === PHONE.width) await page.getByRole('button', { name: /open navigation/i }).click();
    const taxMenu = page.getByRole('group', { name: 'Tax', exact: true });
    await expect(taxMenu.getByRole('link', { name: 'Letters', exact: true })).toHaveAttribute('aria-current', 'page');
    await expect(taxMenu.getByRole('link', { name: 'Returns', exact: true })).not.toHaveAttribute('aria-current', 'page');
    if (viewport.width === PHONE.width) await page.getByRole('button', { name: 'Close navigation' }).click();
    await expectNoSidewaysScroll(page);
  });
}

test('Find for Payroll staff without a Tax grant sends no Tax request', async ({ page }) => {
  const requests = await mockApi(page, false);
  await page.goto('/app');
  await page.getByRole('button', { name: /Find a page or client/ }).click();
  const input = page.getByRole('textbox', { name: 'Find a page or client' });
  await input.fill('6715550100');
  await expect(page.getByText('Nothing matches')).toBeVisible();
  await expect(page.getByText(/Tax search|Searching Tax/)).toHaveCount(0);
  await expect(page.getByRole('group', { name: 'Tax', exact: true })).toHaveCount(0);
  // Let the 250ms typing pause elapse before asserting a request never started.
  await page.waitForTimeout(400);
  expect(requests).toEqual([]);
});

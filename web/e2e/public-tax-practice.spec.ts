import { expect, test, type Page } from '@playwright/test';

// Tax Practice workspace, client master, CSV import and setup against a
// mocked API, at a phone and a desktop width. Every person and company here
// is fictional.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;

interface Scenario {
  role: string;
  taxStaff: boolean;
  /** org.tax_practice.workspace on (default true). */
  workspaceOn?: boolean;
  taxRefusal?: string;
}

const individual = {
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample.taxpayer@example.com', phone: '671-555-0100', filing_status: 'single', system_kind: null, internal: false,
  archived: false, archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
};
const business = {
  ...individual, id: 12, client_type: 'business', display_name: 'Example Trading LLC', first_name: null, last_name: null,
  business_name: 'Example Trading LLC', email: 'office.with.a.long.address@example-trading-company.com', filing_status: null,
};
const detail = (summary: typeof individual) => ({
  ...summary, date_of_birth: summary.client_type === 'individual' ? '****-**-**' : null, has_date_of_birth: summary.client_type === 'individual',
  spouse_name: null, spouse_dob: null, has_spouse_dob: false, mailing_address: '123 Example Street', notification_preference: 'email',
  has_tax_returns: true, is_new_client: false, has_prior_year_return: true, changes_from_prior_year: null, denied_eic_actc: false,
  denied_eic_actc_year: null, has_crypto_transactions: false, other_income: null, comments: null, wants_direct_deposit: true,
  bank_account_type: 'checking', bank_routing_number: '****0021', bank_account_number: '****6789', has_bank_details: true,
  legacy_source_id: null, contacts: [], dependents: [], service_types: [{ id: 51, name: 'Tax preparation', color: '#2563eb', is_active: true }],
});
const consent = {
  id: 61, tax_client_id: 12, tax_return_id: null, tax_year: null, consent_kind: 'use', purpose_key: 'payroll_entity_link',
  recipient_name: null, signature_method: 'staff_offline', signer_name: 'Sample Owner', granted_at: '2026-12-01T00:00:00Z',
  expires_at: '2027-12-01T00:00:00Z', status: 'revoked', active: false, revoked_at: '2026-12-07T00:00:00Z', revocation_reason: null,
};
const readiness = (passed: boolean) => [
  { key: 'tax_isolation_ready', label: 'Tax data isolation is ready', status: 'passed', detail: 'Tax data isolation is ready.' },
  { key: 'org_admin_mfa_enrolled', label: 'An organization admin has two-step sign-in', status: 'passed', detail: 'An active organization admin has two-step sign-in set up.' },
  { key: 'tax_practice_counsel_clearance', label: 'Counsel clearance is recorded', status: passed ? 'passed' : 'failed', detail: passed ? 'An active counsel clearance is on file.' : 'A platform admin must record counsel clearance before turning on this switch.' },
];
const taxSwitch = (key: string, label: string, ready: boolean) => ({
  key, label, on: false, open_switch_id: null, expected_id: null, latest_id: null, turned_on_at: null, turned_on_by: null,
  owning_module: 'org.tax_practice', entitled: true, permitted: true, enforcement_mode: 'enforce', second_factor_required: true,
  checks: {}, readiness_checks: readiness(ready), ready, activation_blocker: null, history: [],
});

/** Counts Tax Practice API calls, so a merge-dark screen can prove it sent none. */
async function mockApi(page: Page, scenario: Scenario): Promise<{ taxRequests: string[] }> {
  const seen = { taxRequests: [] as string[] };
  let selfApprovalPolicy = 'admins_with_reason';
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path.startsWith('/tax_practice/')) seen.taxRequests.push(path);
    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'admin@example.test', name: 'Example Admin', role: scenario.role, organization_id: 1, organization_name: 'Example Firm',
          company_id: scenario.role === 'tax_only' ? null : 7, company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7],
          capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: {
          staff: scenario.role !== 'tax_only', client: false, employee_links_count: 0, tax_staff: scenario.taxStaff,
          tax_workspace_active: scenario.taxStaff && scenario.workspaceOn !== false,
        },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/tax_practice/context') {
      if (scenario.taxRefusal) return json({ error: 'Refused', code: scenario.taxRefusal }, 403);
      return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' });
    }
    if (path === '/tax_practice/returns') {
      return json({ returns: [], meta: { page: 1, per_page: 100, total: 0 } });
    }
    if (path === '/tax_practice/returns/summary') {
      return json({
        counts: { total: 0, open: 0, finished: 0, late: 0, due_soon: 0, in_review: 0, ready_for_pickup: 0, unpaid: 0, mine: 0, waiting_for_my_review: 0 },
        by_stage: [], today: '2026-12-11', late_returns: [], waiting_for_my_review: [],
      });
    }
    if (path === '/tax_practice/workflow_stages') {
      return json({ workflow_stages: [] });
    }
    if (path === '/tax_practice/daily_tasks') {
      return json({ daily_tasks: [], meta: { from: '2026-12-11', to: '2026-12-11', scope: 'mine', today: '2026-12-11' }, statuses: [], done_statuses: [], priorities: [] });
    }
    if (path === '/tax_practice/clients') {
      const type = url.searchParams.get('client_type');
      const items = [individual, business].filter((item) => !type || item.client_type === type);
      return json({ clients: items, meta: { page: 1, per_page: 50, total: items.length } });
    }
    if (path === '/tax_practice/clients/11') return json({ client: detail(individual) });
    if (path === '/tax_practice/clients/12') return json({ client: detail(business) });
    if (path === '/tax_practice/clients/12/payroll_link') return json({ error: 'Refused', code: 'tax_consent_required' }, 403);
    if (path === '/tax_practice/clients/12/consents') return json({ consents: [consent], meta: { per_page: 100, next_after_id: null } });
    if (path === '/tax_practice/service_types') {
      return json({ service_types: [{ id: 51, name: 'Tax preparation', description: null, color: '#2563eb', position: 1, is_active: true, tasks: [] }], work_category_sync: false });
    }
    if (path === '/tax_practice/client_imports/preview') {
      return json({
        import_mode: 'onboarding', total_rows: 2, valid_rows: 1, invalid_rows: 1, dry_run: true,
        rows: [
          { row_number: 2, status: 'valid', display_name: 'Sample Taxpayer', errors: [] },
          { row_number: 3, status: 'invalid', display_name: 'Example Trading LLC', errors: ['Duplicate of existing tax client #12 (same email)', 'Filing status is not included in the list'] },
        ],
      });
    }
    if (path === '/admin/organizations/1/module_switches') {
      return json({
        organization_id: 1, organization_name: 'Example Firm', enforcement_mode: 'enforce',
        module_switches: [
          taxSwitch('org.tax_practice.workspace', 'Tax Practice workspace', true),
          taxSwitch('org.tax_practice.client_portal', 'Tax Client Portal', false),
          taxSwitch('org.tax_practice.public_intake', 'Tax public intake', false),
        ],
      });
    }
    if (path === '/admin/tax_staff_access_grants') {
      return json({ data: [{ id: 81, organization_id: 1, user_id: 8, user_email: 'staff@example.test', user_name: 'Sample Staff', user_role: 'manager', user_active: true, tax_role: 'employee', tax_user_id: null, status: 'active', granted_by_id: 3, granted_at: '2026-12-01T00:00:00Z', revoked_by_id: null, revoked_at: null, revocation_reason: null, metadata: {}, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z' }], organization_id: 1 });
    }
    if (path === '/tax_practice/settings') {
      if (request.method() === 'PATCH') selfApprovalPolicy = request.postDataJSON().settings.self_approval_policy ?? selfApprovalPolicy;
      return json({ settings: {
        self_approval_policy: selfApprovalPolicy,
        transmittal_prefix: 'TR', firm_name: 'Example Firm', firm_address: null, firm_phone: null, firm_email: null, pdf_footer_text: null,
        transmittal_instructions: null, default_tax_year: 2026, notify_on_transmittal_sent: false, notify_on_transmittal_acknowledged: false,
        firm_display_name: 'Example Firm', saved: true, number_format: 'TR-YYYY-NNNN', updated_at: '2026-12-01T00:00:00Z',
      } });
    }
    if (path === '/tax_practice/settings/front_desk_code' && request.method() === 'POST') {
      // A synthetic code of a realistic length, so the field's wrapping is what staff will see.
      return json({ front_desk_code: { code: `eyJfcmFpbHMiOnsiZGF0YSI6eyJvIjoxfX19${'Q'.repeat(96)}--0123456789abcdef0123456789abcdef01234567`, expires_at: '2027-12-22T09:00:00Z' } }, 201);
    }
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/compliance_templates') return json({ effective_templates: [], templates: [], template_keys: [] });
    if (path === '/admin/users') return json({ data: [{ id: 8, name: 'Sample Staff', email: 'staff@example.test', role: 'manager', organization_id: 1, active: true }] });
    if (path === '/admin/organizations/1/compliance_clearances') return json({ organization_id: 1, organization_name: 'Example Firm', demo: false, data: [] });
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return seen;
}

async function horizontalOverflow(page: Page): Promise<number> {
  return page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
}

async function smallTargets(page: Page, selector: string): Promise<string[]> {
  return page.locator(selector).evaluateAll((elements) => elements
    .filter((element) => (element as HTMLElement).offsetParent !== null)
    .filter((element) => (element as HTMLElement).offsetHeight < 44)
    .map((element) => `${element.textContent?.trim() || element.getAttribute('aria-label')} (${(element as HTMLElement).offsetHeight}px)`));
}

for (const viewport of VIEWPORTS) {
  test.describe(`Tax Practice at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width: viewport.width, height: viewport.height });
    });

    test('a granted admin browses clients with filters that survive the detail page, back and reload', async ({ page }) => {
      await mockApi(page, { role: 'org_admin', taxStaff: true });
      await page.goto('/tax/clients');
      await expect(page.getByRole('heading', { name: 'Tax clients' })).toBeVisible();
      const menuToggle = page.getByRole('button', { name: /open navigation/i });
      await expect(menuToggle).toHaveCount(viewport.width === 390 ? 1 : 0);
      if (viewport.width === 390) await menuToggle.click();
      const menu = page.getByRole('navigation', { name: 'Main menu' });
      await expect(menu.getByRole('group', { name: 'Tax', exact: true })).toBeVisible();
      await expect(menu.getByRole('link', { name: 'Clients', exact: true })).toHaveAttribute('aria-current', 'page');
      const payrollClient = menu.getByText('Payroll client', { exact: true });
      await expect(menu.getByRole('link', { name: 'Client overview', exact: true })).toHaveCount(0);
      await payrollClient.click();
      await expect(menu.getByRole('link', { name: 'Client overview', exact: true })).toBeVisible();
      await payrollClient.click();
      if (viewport.width === 390) await page.getByRole('button', { name: 'Close navigation' }).click();
      expect(await horizontalOverflow(page)).toBe(0);

      await page.getByRole('button', { name: /More filters/ }).click();
      await page.getByLabel('Client type').selectOption('business');
      await expect(page).toHaveURL(/type=business/);
      if (viewport.width >= 640) {
        const table = page.getByRole('table', { name: 'Tax clients' });
        await expect(table).toBeVisible();
        const sticky = await table.evaluate((element) => ({
          head: getComputedStyle(element.querySelector('thead th') as Element).position,
          first: getComputedStyle(element.querySelector('tbody td') as Element).position,
        }));
        expect(sticky).toEqual({ head: 'sticky', first: 'sticky' });
      } else {
        expect(await smallTargets(page, 'main [aria-pressed], main button')).toEqual([]);
      }

      await page.getByRole('link', { name: /Example Trading LLC/ }).first().click();
      await expect(page.getByRole('heading', { name: 'Example Trading LLC' })).toBeVisible();
      await page.getByRole('navigation', { name: 'Client sections' }).getByRole('link', { name: /Payroll/ }).click();
      await expect(page.getByText('Linked, but blocked.')).toBeVisible();
      await expect(page.getByText('Revoked', { exact: true })).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);

      await page.reload();
      await expect(page.getByText('Linked, but blocked.')).toBeVisible();
      await page.getByRole('link', { name: 'All clients' }).click();
      await expect(page).toHaveURL(/\/tax\/clients\?type=business$/);
      await page.getByRole('button', { name: /More filters/ }).click();
      await expect(page.getByLabel('Client type')).toHaveValue('business');
    });

    test('the add-client dialog keeps its footer on screen and its draft across a reload', async ({ page }) => {
      await mockApi(page, { role: 'org_admin', taxStaff: true });
      await page.goto('/tax/clients');
      await page.getByRole('button', { name: 'Add client' }).click();
      const dialog = page.getByRole('dialog', { name: 'Add a tax client' });
      await expect(dialog).toBeVisible();
      await dialog.getByLabel('First name').fill('Sample');
      const save = dialog.getByRole('button', { name: 'Add client' });
      const box = await save.boundingBox();
      expect(box && box.y + box.height).toBeLessThanOrEqual(viewport.height);
      const dialogBox = await dialog.boundingBox();
      expect(dialogBox && dialogBox.height).toBeLessThanOrEqual(viewport.height - 32);
      if (viewport.width < 640) expect(await save.evaluate((element) => (element as HTMLElement).offsetHeight)).toBeGreaterThanOrEqual(44);

      await page.reload();
      await expect(page.getByRole('dialog', { name: 'Add a tax client' })).toBeVisible();
      await expect(page.getByText(/We kept the client you were adding/)).toBeVisible();
      await expect(page.getByLabel('First name')).toHaveValue('Sample');
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('private details stay masked on the client page', async ({ page }) => {
      await mockApi(page, { role: 'org_admin', taxStaff: true });
      await page.goto('/tax/clients/11');
      const panel = page.getByRole('region', { name: 'Private details' });
      await expect(panel.getByText('****0021')).toBeVisible();
      await expect(panel.getByText('****-**-**')).toBeVisible();
      await expect(page.getByRole('navigation', { name: 'Client sections' }).getByRole('link', { name: /Payroll/ })).toHaveCount(0);
      expect(await horizontalOverflow(page)).toBe(0);

      await page.getByRole('navigation', { name: 'Client sections' }).getByRole('link', { name: /Services/ }).click();
      const remove = page.getByRole('button', { name: 'Remove Tax preparation' });
      await expect(remove).toBeVisible();
      const size = await remove.evaluate((element) => ({ height: (element as HTMLElement).offsetHeight, width: (element as HTMLElement).offsetWidth }));
      if (viewport.width < 640) {
        expect(size.height).toBeGreaterThanOrEqual(44);
        expect(size.width).toBeGreaterThanOrEqual(44);
      }
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('the CSV import shows per-row problems before anything is added', async ({ page }) => {
      await mockApi(page, { role: 'org_admin', taxStaff: true });
      await page.goto('/tax/import');
      await page.getByLabel('Choose a CSV file').setInputFiles({ name: 'clients.csv', mimeType: 'text/csv', buffer: Buffer.from('first_name,last_name\nSample,Taxpayer\n') });
      await page.getByRole('button', { name: 'Check the file' }).click();
      await expect(page.getByText('Duplicate of existing tax client #12 (same email)').filter({ visible: true })).toBeVisible();
      await expect(page.getByText('Filing status is not included in the list').filter({ visible: true })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Add 1 client' })).toBeDisabled();
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('an ungranted platform admin sees why, and what to do next, instead of a partial screen', async ({ page }) => {
      const seen = await mockApi(page, { role: 'super_admin', taxStaff: false, taxRefusal: 'tax_grant_required' });
      await page.goto('/tax/clients');
      await expect(page.getByRole('heading', { name: 'You don’t have Tax Practice access yet' })).toBeVisible();
      await expect(page.getByRole('link', { name: /Open Tax Practice setup/ })).toBeVisible();
      await expect(page.getByRole('button', { name: /Check again/ })).toBeVisible();
      expect(seen.taxRequests).toEqual([]);
      await expect(page.getByRole('heading', { name: 'Tax clients' })).toHaveCount(0);
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('a live Tax-only login keeps today’s notice and sends no Tax request while the workspace is off', async ({ page }) => {
      const seen = await mockApi(page, { role: 'tax_only', taxStaff: true, workspaceOn: false });
      await page.goto('/tax/clients');
      await expect(page.getByRole('heading', { name: 'This sign-in is for Cornerstone Tax staff access.' })).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Tax clients' })).toHaveCount(0);
      expect(seen.taxRequests).toEqual([]);
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('granted Payroll staff see no Tax Practice link while the workspace is off', async ({ page }) => {
      const seen = await mockApi(page, { role: 'org_admin', taxStaff: true, workspaceOn: false });
      await page.goto('/settings/tax-practice');
      await expect(page.getByRole('heading', { name: 'Tax Practice setup' })).toBeVisible();
      await expect(page.getByRole('group', { name: 'Tax', exact: true })).toHaveCount(0);
      await expect(page.getByRole('link', { name: /Open Tax Practice/ })).toHaveCount(0);
      expect(seen.taxRequests).toEqual([]);
    });

    test('a Tax-only login lands in Tax Practice with no Payroll navigation', async ({ page }) => {
      await mockApi(page, { role: 'tax_only', taxStaff: true });
      await page.goto('/app');
      await expect(page).toHaveURL(/\/tax$/);
      await expect(page.getByRole('heading', { name: 'Tax Home' })).toBeVisible();
      if (viewport.width === 390) await page.getByRole('button', { name: /Open navigation/ }).click();
      const menu = page.getByRole('navigation', { name: 'Main menu' });
      await expect(menu.getByRole('group', { name: 'Tax', exact: true })).toBeVisible();
      await expect(menu.getByRole('link', { name: /Pay periods|Employees|Client overview/i })).toHaveCount(0);
      await expect(page.getByRole('link', { name: 'Go to payroll home' })).toHaveCount(0);
      await page.getByRole('button', { name: /Open account menu/ }).click();
      await expect(page.getByRole('button', { name: 'Sign out' })).toBeVisible();
      await expect(page.getByRole('link', { name: 'Notifications' })).toHaveCount(0);
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('a Tax admin can change who may approve their own Tax return work', async ({ page }) => {
      await mockApi(page, { role: 'tax_only', taxStaff: true });
      await page.goto('/tax/settings');
      const policy = page.getByLabel('Can someone approve a return they prepared?');
      await expect(policy).toHaveValue('admins_with_reason');
      await policy.scrollIntoViewIfNeeded();
      if (process.env.E2E_EVIDENCE_DIR) await page.screenshot({
        path: `${process.env.E2E_EVIDENCE_DIR}/review-setting-${viewport.width}.png`, animations: 'disabled',
      });
      await policy.selectOption('nobody');
      await page.getByRole('button', { name: 'Save review setting' }).click();
      await expect(page.getByText('Review setting saved.')).toBeVisible();
      await expect(policy).toHaveValue('nobody');
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('a Tax admin makes a front-desk tablet code in Tax Practice settings (#1531)', async ({ page }) => {
      await mockApi(page, { role: 'tax_only', taxStaff: true });
      await page.goto('/tax/settings');
      const panel = page.getByRole('region', { name: 'Front-desk tablet' });
      await expect(panel).toBeVisible();
      await expect(panel.getByText(/public limit of 30 forms an hour/)).toBeVisible();
      await panel.getByRole('button', { name: 'Make a tablet code' }).click();
      await expect(panel.getByLabel('Tablet code')).toHaveValue(/--0123456789abcdef/);
      await expect(panel.getByText(/won’t be shown again, and it works until Dec 22, 2027/)).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
      if (viewport.width < 640) expect(await smallTargets(page, 'main section[aria-labelledby="tax-front-desk-title"] button')).toEqual([]);
      await panel.scrollIntoViewIfNeeded();
      if (process.env.E2E_EVIDENCE_DIR) await panel.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/front-desk-settings-${viewport.width}.png`, animations: 'disabled' });
    });

    test('Tax Practice setup shows readiness reasons and who has access', async ({ page }) => {
      await mockApi(page, { role: 'org_admin', taxStaff: true });
      await page.goto('/settings/tax-practice');
      await expect(page.getByRole('heading', { name: 'Tax Practice setup' })).toBeVisible();
      await expect(page.getByText('Ready to turn on')).toBeVisible();
      await expect(page.getByText('A platform admin must record counsel clearance before turning on this switch.').first()).toBeVisible();
      await expect(page.getByText('Sample Staff')).toBeVisible();
      await expect(page.getByRole('heading', { name: /Counsel clearance/ })).toHaveCount(0);
      expect(await horizontalOverflow(page)).toBe(0);
      if (viewport.width < 640) expect(await smallTargets(page, 'main button')).toEqual([]);
    });
  });
}

import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page, type Route } from '@playwright/test';

// Phase 3 Journey J2 (#991), at 390px and 1280px: a visitor sends Personal
// Tax Intake with an email that matches an existing client (the page never
// says so) and uploads a supporting PDF with the submission's token, seeing
// files and space left and a too-large file refused; the front-desk kiosk
// hides navigation and clears itself 15 seconds after sending; an API outage
// shows the office's phone and email; a Business Tax Inquiry is confirmed
// right away; and Tax staff merge the submission from Intake review, opting
// in to the new bank details, then see the upload link revoked and links to
// the client and return.
//
// The API is mocked; every person, firm and address is fictional.

type Json = Record<string, unknown>;

const SUBMISSION_ID = '5f0c2a52-8e0f-4a4e-9a51-0d8b1d7f6c11';
const TOKEN = 'signed-intake-upload-token';
const MB = 1024 * 1024;
const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;
const LIMITS = {
  max_files: 15, max_total_bytes: 100 * MB, max_file_bytes: 25 * MB, allowed_content_types: ['application/pdf', 'image/png', 'image/jpeg'],
  files_remaining: 15, bytes_remaining: 100 * MB,
};

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll, `page is ${widths.scroll}px wide in a ${widths.inner}px window`).toBeLessThanOrEqual(widths.inner);
}

async function expectAccessibleMain(page: Page): Promise<void> {
  const result = await new AxeBuilder({ page }).include('main').withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa']).analyze();
  expect(result.violations.map(({ id, nodes }) => ({ id, targets: nodes.map((node) => node.target) }))).toEqual([]);
}

async function expectTouchTarget(locator: ReturnType<Page['locator']>): Promise<void> {
  const box = await locator.boundingBox();
  expect(box?.height ?? 0).toBeGreaterThanOrEqual(44);
}

// ── Public intake API ──────────────────────────────────────────────────────

async function mockIntakeApi(page: Page, options: { down?: boolean } = {}) {
  const state = { submissions: [] as Json[], officeCodes: [] as Array<string | null>, uploads: [] as Array<{ token?: string; name: string; category: string }>, forms: [] as Json[], other: [] as string[] };
  let remaining = { files: 15, bytes: 100 * MB };
  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/public/tax_intake/submissions' && request.method() === 'POST') {
      if (options.down) return route.abort('connectionrefused');
      expect(request.headers()['authorization']).toBeUndefined();
      state.submissions.push((request.postDataJSON() as { submission: Json }).submission);
      state.officeCodes.push(request.headers()['x-tax-intake-office-token'] ?? null);
      return json({ submission: { id: SUBMISSION_ID, status: 'received', upload_token: TOKEN, upload_token_expires_at: '2026-12-13T00:00:00Z', upload_limits: LIMITS } }, 201);
    }
    if (path === `/public/tax_intake/submissions/${SUBMISSION_ID}/documents` && request.method() === 'POST') {
      const body = request.postDataBuffer()?.toString('latin1') ?? '';
      const name = /filename="([^"]+)"/.exec(body)?.[1] ?? '';
      const category = /name="category"\r\n\r\n([^\r]+)/.exec(body)?.[1] ?? '';
      state.uploads.push({ token: request.headers()['x-tax-intake-upload-token'], name, category });
      remaining = { files: remaining.files - 1, bytes: remaining.bytes - 2048 };
      return json({
        document: { id: 900 + state.uploads.length, filename: name, byte_size: 2048, category, scan_status: 'pending', content_type: 'application/pdf' },
        upload_limits: { ...LIMITS, files_remaining: remaining.files, bytes_remaining: remaining.bytes },
      }, 201);
    }
    if (path === '/public/website_forms' && request.method() === 'POST') {
      state.forms.push(request.postDataJSON() as Json);
      return json({ status: 'received', reference: 'ref-1', sensitive_data_removed: false }, 201);
    }
    state.other.push(`${request.method()} ${path}`);
    return json({ error: 'Not mocked' }, 404);
  });
  return state;
}

async function fillIntake(page: Page, options: { deposit?: boolean } = {}) {
  await page.getByLabel(/^First name/).fill('Sample');
  await page.getByLabel(/^Last name/).fill('Taxpayer');
  // The same email as an existing client; the page must not say so.
  await page.getByLabel(/^Email/).fill('sample.taxpayer@example.test');
  await page.getByLabel(/^Phone/).fill('671-555-0100');
  await page.getByRole('button', { name: 'Continue' }).click();
  await expect(page.getByRole('heading', { level: 2, name: 'Household' })).toBeVisible();
  await page.getByLabel(/^Filing status/).selectOption('single');
  await page.getByRole('button', { name: 'Continue' }).click();
  await expect(page.getByRole('heading', { level: 2, name: 'Income and refund' })).toBeVisible();
  await page.getByRole('radio', { name: 'Yes' }).first().check();
  if (options.deposit) {
    await page.getByRole('checkbox', { name: /Send my refund by direct deposit/ }).check();
    await page.getByRole('radio', { name: 'Checking' }).check();
    await page.getByLabel(/^Routing number/).fill('123456789');
    await page.getByLabel(/^Account number/).fill('000123456789');
  }
  await page.getByRole('button', { name: 'Continue' }).click();
  await expect(page.getByRole('heading', { level: 2, name: 'Review and send' })).toBeVisible();
  await page.getByRole('checkbox', { name: /I understand how my answers are used/ }).check();
}

// ── Staff Intake review API ────────────────────────────────────────────────

const answers = {
  first_name: 'Sample', last_name: 'Taxpayer', email: 'sample.taxpayer@example.test', phone: '671-555-0100', filing_status: 'single', tax_year: 2025,
  wants_direct_deposit: true, bank_account_type: 'checking', bank_routing_number: '****1234', bank_account_number: '****6789', has_prior_year_return: true,
  notification_preference: 'email', notice_acknowledged_at: '2026-12-10T01:00:00Z',
};

function stagedSubmission(overrides: Json = {}): Json {
  return {
    id: SUBMISSION_ID, status: 'pending_review', source: 'public_intake', first_name: 'Sample', last_name: 'Taxpayer', email: 'sample.taxpayer@example.test',
    tax_year: 2025, submitted_at: '2026-12-10T01:00:00Z', matched_tax_client: { id: 11, display_name: 'Sample Taxpayer' }, tax_client_id: null,
    tax_return_id: null, upload_files_count: 1, upload_bytes_total: 2048, upload_open: true, reviewed_at: null, reviewed_by_id: null, answers,
    documents: [{
      id: 901, tax_return_id: null, tax_client_id: null, tax_intake_submission_id: SUBMISSION_ID, category: 'w2', filename: 'w2-2025.pdf',
      content_type: 'application/pdf', byte_size: 2048, checksum_sha256: 'a'.repeat(64), description: null, client_visible: true, scan_status: 'clean',
      scanned_at: '2026-12-10T01:01:00Z', downloadable: false, upload_source: 'public_intake', uploaded_by: null, created_at: '2026-12-10T01:00:00Z',
      updated_at: '2026-12-10T01:01:00Z',
    }],
    ...overrides,
  };
}

const existingClient = {
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample.taxpayer@example.test', phone: null, filing_status: 'single', system_kind: null, internal: false, archived: false, archived_at: null,
  created_at: '2025-01-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', date_of_birth: '****-**-**', has_date_of_birth: true, spouse_name: null,
  spouse_dob: null, has_spouse_dob: false, mailing_address: null, notification_preference: 'email', has_tax_returns: true, is_new_client: false,
  has_prior_year_return: true, changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null, has_crypto_transactions: false,
  other_income: null, comments: null, wants_direct_deposit: true, bank_account_type: 'savings', bank_routing_number: '****0026',
  bank_account_number: '****4321', has_bank_details: true, legacy_source_id: null, contacts: [], dependents: [], service_types: [],
};

async function mockStaffApi(page: Page) {
  const state = { merges: [] as Json[], lists: [] as string[], reviewed: false };
  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'staff@example.test', name: 'Avery Staff', role: 'org_admin', organization_id: 1, organization_name: 'Sample Tax Firm',
          company_id: 7, company_name: 'Sample Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Sample Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') {
      return json({ organization_id: 1, organization_name: 'Sample Tax Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee', client_portal_active: false, public_intake_active: true });
    }
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/intake_submissions') {
      state.lists.push(url.searchParams.get('status') ?? '');
      const items = state.reviewed ? [] : [stagedSubmission()];
      return json({ submissions: items, meta: { page: 1, per_page: 25, has_more: false } });
    }
    if (path === `/tax_practice/intake_submissions/${SUBMISSION_ID}`) return json({ submission: stagedSubmission() });
    if (path === `/tax_practice/intake_submissions/${SUBMISSION_ID}/merge` && request.method() === 'POST') {
      state.merges.push(request.postDataJSON() as Json);
      state.reviewed = true;
      return json({
        submission: stagedSubmission({
          status: 'merged', tax_client_id: 11, tax_return_id: 71, upload_open: false, reviewed_at: '2026-12-11T02:00:00Z', reviewed_by_id: 3,
          answers: { ...answers, bank_routing_number: undefined, bank_account_number: undefined, bank_details_scrubbed: true },
        }),
      });
    }
    if (path === '/tax_practice/clients/11') return json({ client: existingClient });
    return json({ error: 'Not mocked' }, 404);
  });
  return state;
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Phase 3 J2 at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    test('a visitor sends Personal Tax Intake and uploads a PDF with the submission’s token', async ({ page }) => {
      const state = await mockIntakeApi(page);
      await page.goto('/website-preview/accounting_tax_firm/intake/personal');
      await expect(page.getByRole('heading', { level: 1, name: 'Personal tax intake' })).toBeVisible();
      await expect(page.getByText('Don’t enter your Social Security number here.')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await expectAccessibleMain(page);
      await expectTouchTarget(page.getByRole('button', { name: 'Continue' }));

      await page.getByRole('button', { name: 'Continue' }).click();
      await expect(page.getByText('Enter your first name.')).toBeVisible();
      await fillIntake(page);
      await expectNoSidewaysScroll(page);
      await expectAccessibleMain(page);
      await page.getByRole('button', { name: 'Send my answers' }).click();

      await expect(page.getByRole('heading', { name: 'Thanks, we got your answers' })).toBeVisible();
      await expect.poll(() => state.submissions).toEqual([expect.objectContaining({
        source: 'public_intake', first_name: 'Sample', email: 'sample.taxpayer@example.test', filing_status: 'single', notice_acknowledged: true,
      })]);
      // The confirmation is the same whether or not the email matched a client.
      await expect(page.getByText(/existing client|already a client|matched/i)).toHaveCount(0);
      await expect(page.getByTestId('intake-files-left')).toHaveText('15 of 15');

      await page.getByLabel('What are you adding?').selectOption('w2');
      await page.getByLabel('Choose files').setInputFiles({ name: 'w2-2025.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4\n%sample\n') });
      await expect(page.getByText('Received · virus check next')).toBeVisible();
      await expect.poll(() => state.uploads).toEqual([{ token: TOKEN, name: 'w2-2025.pdf', category: 'w2' }]);
      await expect(page.getByTestId('intake-files-left')).toHaveText('14 of 15');

      await page.getByLabel('Choose files').setInputFiles({ name: 'big-scan.pdf', mimeType: 'application/pdf', buffer: Buffer.alloc(25 * MB + 1) });
      await expect(page.getByRole('alert')).toContainText('big-scan.pdf: each file can be up to 25.0 MB.');
      await expect.poll(() => state.uploads.length).toBe(1);
      await expectNoSidewaysScroll(page);
      await expectAccessibleMain(page);

      await page.getByRole('button', { name: 'I’m finished' }).click();
      await expect(page.getByRole('heading', { name: 'You’re all set' })).toBeVisible();
      expect(state.other).toEqual([]);
    });

    test('the front-desk kiosk hides navigation and clears everything 15 seconds after sending', async ({ page }) => {
      await page.clock.install();
      const state = await mockIntakeApi(page);
      await page.goto('/intake?mode=kiosk');
      await expect(page.getByRole('heading', { level: 1, name: 'Personal tax intake' })).toBeVisible();
      await expect(page.getByRole('navigation')).toHaveCount(0);
      await expect(page.getByRole('contentinfo')).toHaveCount(0);
      await expect(page.getByRole('link', { name: 'Send a business tax inquiry' })).toHaveCount(0);
      await expectNoSidewaysScroll(page);

      await fillIntake(page, { deposit: true });
      await page.getByRole('button', { name: 'Send my answers' }).click();
      await expect(page.getByRole('heading', { name: 'Thanks, we got your answers' })).toBeVisible();
      await expect.poll(() => state.submissions).toEqual([expect.objectContaining({ source: 'kiosk', bank_account_number: '000123456789' })]);
      await expect(page.getByTestId('kiosk-seconds-left')).toHaveText('15');
      await expectTouchTarget(page.getByRole('button', { name: 'Start next person' }));
      await expectNoSidewaysScroll(page);
      expect(await page.evaluate(() => [sessionStorage.length, localStorage.length])).toEqual([0, 0]);

      await page.clock.runFor(10_000);
      await expect(page.getByTestId('kiosk-seconds-left')).toHaveText('5');
      await page.clock.runFor(5_000);
      await expect(page.getByRole('heading', { level: 2, name: 'About you' })).toBeVisible();
      await expect(page.getByText('Thanks, we got your answers')).toHaveCount(0);
      await expect(page.getByLabel(/^First name/)).toHaveValue('');
      await expect(page.getByLabel(/^Email/)).toHaveValue('');
      expect(await page.locator('body').textContent()).not.toContain('sample.taxpayer@example.test');
      expect(await page.evaluate(() => [sessionStorage.length, localStorage.length])).toEqual([0, 0]);

      // Start next person clears it at once.
      await fillIntake(page);
      await page.getByRole('button', { name: 'Send my answers' }).click();
      await page.getByRole('button', { name: 'Start next person' }).click();
      await expect(page.getByLabel(/^First name/)).toHaveValue('');
      await expect.poll(() => state.submissions.length).toBe(2);
    });

    test('office staff set up the front-desk tablet once, and its submissions carry the code (#1531)', async ({ page }) => {
      const state = await mockIntakeApi(page);
      await page.goto('/intake?mode=kiosk');
      const setup = page.locator('details', { hasText: 'Office staff: set up this tablet' });
      await expect(setup).toBeVisible();
      await expectTouchTarget(setup.locator('summary'));
      await setup.locator('summary').click();
      await expect(setup.getByText(/public limit of 30 forms an hour/)).toBeVisible();
      await expectNoSidewaysScroll(page);
      await expectAccessibleMain(page);
      await setup.scrollIntoViewIfNeeded();
      if (process.env.E2E_EVIDENCE_DIR) await setup.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/front-desk-kiosk-setup-${viewport.width}.png`, animations: 'disabled' });

      await setup.getByLabel('Tablet code').fill(' synthetic-tablet-code--sig ');
      await setup.getByRole('button', { name: 'Save tablet code' }).click();
      await expect(setup.getByRole('status')).toContainText('set up for front-desk intake');
      await expectTouchTarget(setup.getByRole('button', { name: 'Remove tablet code' }));
      await expectAccessibleMain(page);
      if (process.env.E2E_EVIDENCE_DIR) await setup.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/front-desk-kiosk-saved-${viewport.width}.png`, animations: 'disabled' });

      await fillIntake(page);
      await page.getByRole('button', { name: 'Send my answers' }).click();
      await expect(page.getByRole('heading', { name: 'Thanks, we got your answers' })).toBeVisible();
      await expect.poll(() => state.officeCodes).toEqual(['synthetic-tablet-code--sig']);
      // Device setup outlives the intake: the next person's form still sends it.
      await page.getByRole('button', { name: 'Start next person' }).click();
      expect(await page.evaluate(() => localStorage.getItem('public-tax-intake:front-desk-code'))).toBe('synthetic-tablet-code--sig');
      expect(state.other).toEqual([]);
    });

    test('an unreachable API keeps the answers and shows the office’s phone and email', async ({ page }) => {
      await mockIntakeApi(page, { down: true });
      await page.goto('/website-preview/accounting_tax_firm/intake');
      await fillIntake(page);
      await page.getByRole('button', { name: 'Send my answers' }).click();
      const alert = page.getByRole('alert');
      await expect(alert).toContainText('We couldn’t send your answers right now.');
      await expect(alert.getByRole('link', { name: /^Call/ })).toHaveAttribute('href', /^tel:/);
      await expect(alert.getByRole('link', { name: /^Email/ })).toHaveAttribute('href', /^mailto:/);
      await expect(page.getByRole('button', { name: 'Send my answers' })).toBeVisible();
      await expectNoSidewaysScroll(page);
    });

    test('a kiosk that can’t send keeps the answers and never links out to a phone or mail app', async ({ page }) => {
      await mockIntakeApi(page, { down: true });
      await page.goto('/intake/personal?mode=kiosk');
      await expect(page.getByLabel(/^First name/)).toHaveAttribute('autocomplete', 'off');
      await expect(page.getByLabel(/^Email/)).toHaveAttribute('autocomplete', 'off');
      await fillIntake(page);
      await page.getByRole('button', { name: 'Send my answers' }).click();
      await expect(page.getByRole('alert')).toContainText('let the front desk know');
      await expect(page.locator('a[href^="tel:"], a[href^="mailto:"]')).toHaveCount(0);
      await expectNoSidewaysScroll(page);
    });

    test('a Business Tax Inquiry warns about sensitive numbers and confirms right away', async ({ page }) => {
      const state = await mockIntakeApi(page);
      await page.goto('/intake/business');
      await expect(page.getByRole('heading', { level: 1, name: 'Business tax inquiry' })).toBeVisible();
      await expect(page.getByText("Please don't include Social Security numbers, EINs, or bank account numbers.")).toBeVisible();
      await page.getByRole('textbox', { name: /Your name/ }).fill('Kai Sample');
      await page.getByRole('textbox', { name: /^Email/ }).fill('kai@example.test');
      await page.getByRole('textbox', { name: /Business name/ }).fill('Sample Charters LLC');
      await expectNoSidewaysScroll(page);
      await page.getByRole('button', { name: 'Send inquiry' }).click();
      await expect(page.getByRole('heading', { name: 'Thanks, we got your message' })).toBeVisible();
      await expect.poll(() => state.forms).toEqual([expect.objectContaining({ form_kind: 'business_tax_inquiry', business_name: 'Sample Charters LLC', source_path: '/intake/business' })]);
      await expectAccessibleMain(page);
    });

    test('Tax staff merge a matching submission, opting in to its bank details, and follow it to the client and return', async ({ page }) => {
      const state = await mockStaffApi(page);
      await page.goto('/tax/intake');
      await expect(page.getByRole('heading', { level: 1, name: 'Intake review' })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Waiting for review' })).toHaveAttribute('aria-pressed', 'true');
      await expect.poll(() => state.lists).toEqual(['pending_review']);
      await expectNoSidewaysScroll(page);

      if (mobile) {
        await expect(page.getByText('Same email as Sample Taxpayer')).toBeVisible();
        await page.getByRole('list', { name: 'Intake submissions' }).getByRole('link').first().click();
      } else {
        const table = page.getByRole('table', { name: 'Intake submissions' });
        await expect(table.getByRole('link', { name: 'Sample Taxpayer', exact: true })).toHaveAttribute('href', '/tax/clients/11');
        const header = table.getByRole('columnheader', { name: 'Name and email' });
        expect(await header.evaluate((cell) => getComputedStyle(cell).position)).toBe('sticky');
        // The whole table fits its card, so the Status column is never clipped (1280 and 1440 wide).
        for (const width of [1280, 1440]) {
          await page.setViewportSize({ width, height: 800 });
          const fit = await table.evaluate((element) => {
            const wrapper = element.parentElement as HTMLElement;
            const badge = element.querySelector('tbody tr td:last-child span') as HTMLElement;
            return { overflow: wrapper.scrollWidth - wrapper.clientWidth, badgeClipped: badge.scrollWidth > badge.clientWidth };
          });
          expect(fit, `queue table at ${width}px`).toEqual({ overflow: 0, badgeClipped: false });
          await expect(table.getByText('Waiting for review')).toBeVisible();
        }
        await page.setViewportSize(viewport);
        await table.getByRole('link', { name: /^Sample Taxpayer sample\.taxpayer@example\.test$/ }).click();
      }

      await expect(page.getByRole('heading', { level: 1, name: 'Sample Taxpayer' })).toBeVisible();
      await expect(page.getByText('The email matches an existing client')).toBeVisible();
      const comparison = page.getByRole('region', { name: 'Answers beside the client on file' });
      await expect(comparison.getByText('****6789')).toBeVisible();
      await expect(comparison.getByText('****4321')).toBeVisible();
      await expect(page.getByRole('region', { name: 'Uploaded documents' }).getByText('Safe to open')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await expectAccessibleMain(page);

      await page.getByRole('button', { name: 'Merge into Sample Taxpayer' }).click();
      const dialog = page.getByRole('dialog', { name: 'Merge into Sample Taxpayer?' });
      const bank = dialog.getByRole('checkbox', { name: /Replace the bank details on file/ });
      await expect(bank).not.toBeChecked();
      await bank.check();
      await expectNoSidewaysScroll(page);
      await dialog.getByRole('button', { name: 'Merge', exact: true }).click();
      await expect.poll(() => state.merges).toEqual([{ tax_client_id: 11, replace_bank_details: true }]);

      await expect(page.getByText('Merged into the existing client.')).toBeVisible();
      await expect(page.getByText(/upload link is turned off/)).toBeVisible();
      await expect(page.getByRole('link', { name: 'Open the client' })).toHaveAttribute('href', '/tax/clients/11');
      await expect(page.getByRole('link', { name: 'Open the 2025 return' })).toHaveAttribute('href', '/tax/returns/71');
      await expectNoSidewaysScroll(page);

      await page.getByRole('link', { name: 'Back to intake review' }).click();
      await expect(page.getByRole('heading', { name: 'Nothing waiting for review' })).toBeVisible();
    });
  });
}

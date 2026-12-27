import { expect, test, type Page, type Route } from '@playwright/test';

// Sending an invoice from one page (usability piece 6b). Every firm, client,
// address and amount here is made up, and the API is a mock: no email leaves.
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/invoice-in-one-place/
// (CAPTURE_PREFIX=before- runs only the "before" pictures, against main's screens).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/invoice-in-one-place';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

async function toTop(page: Page): Promise<void> {
  await page.evaluate(() => { document.querySelector('main')?.scrollTo(0, 0); window.scrollTo(0, 0); });
}

// Dialogs fade in; let them settle before a picture.
const settle = (page: Page) => page.waitForTimeout(400);

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

type Options = { failIssueOnce?: boolean; failEmailOnce?: boolean; sendDelayMs?: number };
type Schedule = { id: number; invoice_id: number; recipients: string[]; status: string; attempts: number; last_error: string | null; send_at: string; created_at: string; organization_id: number };

const FIRM = { name: 'Lagoon Ledger Co', email: 'office@lagoon-ledger.example', phone: null, address: '1 Example Way\nHagåtña, GU 96910' };

async function fixture(page: Page, options: Options = {}) {
  const state = {
    profiles: [] as Record<string, unknown>[],
    recipients: [] as Record<string, unknown>[],
    clients: [
      { company_id: 11, name: 'Harbor Bakery Sample', email: 'books@harbor-bakery.example', address: '12 Sample Street\nHagåtña, GU 96910', customer: null as Record<string, unknown> | null },
      { company_id: 12, name: 'Reef Diner Sample', email: null, address: null, customer: null as Record<string, unknown> | null },
    ],
    invoices: new Map<string, Record<string, unknown>>(),
    schedules: [] as Schedule[],
    saveRequests: 0,
    invoicesCreated: 0,
    numbersUsed: 0,
    schedulesCreated: 0,
    customersCreated: 0,
    emailsSent: 0,
    issueFailed: false,
    emailFailed: false,
    confirmedTotals: [] as string[],
  };
  const invoiceList = () => [...state.invoices.values()];

  page.on('console', (message) => { if (message.type() === 'error') console.log(`console error: ${message.text()}`); });
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');
    const method = request.method();
    const body = method === 'GET' ? {} : (request.postDataJSON() ?? {});
    if (path.endsWith('/cable_ticket')) return json(route, { error: 'Live updates unavailable in this fixture' }, 403);
    if (path.endsWith('/auth/me')) {
      return json(route, { user: { id: 1, name: 'Owner Example', email: 'owner@example.test', role: 'admin', organization_id: 1, organization_name: FIRM.name, company_id: 1, capabilities: [] } });
    }
    if (path === '/companies') {
      return json(route, {
        companies: [
          { id: 1, organization_id: 1, organization_name: FIRM.name, name: FIRM.name, active: true, payroll_environment: 'live', pay_frequency: 'biweekly' },
          { id: 11, organization_id: 1, organization_name: FIRM.name, name: 'Harbor Bakery Sample', active: true, payroll_environment: 'live', pay_frequency: 'biweekly' },
          { id: 12, organization_id: 1, organization_name: FIRM.name, name: 'Reef Diner Sample', active: true, payroll_environment: 'live', pay_frequency: 'biweekly' },
        ],
        can_manage_clients: true, can_switch_company: true, current_company_id: 1, billing_company_ids: [1, 11, 12],
      });
    }
    if (path === '/admin/finance_books') {
      return json(route, { finance_books: [{ id: 1, organization_id: 1, company_id: null, name: FIRM.name, legal_name: FIRM.name, kind: 'organization', is_default: true, active: true }], effective_finance_book_id: 1 });
    }
    if (path === '/admin/invoice_billing_profiles/firm_details') return json(route, { firm_details: FIRM });
    if (path === '/admin/invoice_billing_profiles' && method === 'GET') return json(route, { invoice_billing_profiles: state.profiles });
    if (path === '/admin/invoice_billing_profiles' && method === 'POST') {
      const saved = { id: 5, organization_id: 1, ...body.invoice_billing_profile, numbering_style: 'yearly', next_invoice_number_preview: 'INV-2026-0001', service_catalog: [], active: true, is_default: true };
      state.profiles.push(saved);
      return json(route, { invoice_billing_profile: saved }, 201);
    }
    if (path === '/admin/invoice_recipients/payroll_clients') return json(route, { payroll_clients: state.clients });
    if (path === '/admin/invoice_recipients/for_payroll_client') {
      const client = state.clients.find((row) => row.company_id === body.company_id)!;
      const existing = state.recipients.find((row) => row.company_id === client.company_id);
      const saved = existing ? { ...existing, ...body.invoice_recipient, email: body.invoice_recipient.email || existing.email } : {
        id: 30 + state.customersCreated, organization_id: 1, company_id: client.company_id, template_type: 'standard', active: true,
        payment_terms: 'Net 15', default_rate: null, ...body.invoice_recipient,
      };
      if (!existing) state.customersCreated += 1;
      state.recipients = [...state.recipients.filter((row) => row.id !== saved.id), saved];
      client.customer = saved;
      return json(route, { invoice_recipient: saved, reused: Boolean(existing) }, existing ? 200 : 201);
    }
    const recipientMatch = path.match(/^\/admin\/invoice_recipients\/(\d+)$/);
    if (recipientMatch && method === 'PATCH') {
      const existing = state.recipients.find((row) => row.id === Number(recipientMatch[1]))!;
      const saved = { ...existing, ...body.invoice_recipient };
      state.recipients = state.recipients.map((row) => row.id === saved.id ? saved : row);
      return json(route, { invoice_recipient: saved });
    }
    if (path === '/admin/invoice_recipients') return json(route, { invoice_recipients: state.recipients });
    if (path === '/admin/invoices/save_and_send') {
      state.saveRequests += 1;
      if (options.sendDelayMs) await new Promise((resolve) => setTimeout(resolve, options.sendDelayMs));
      const lines = (body.invoice.line_items as { quantity: number; rate: number }[]);
      const total = Math.round(lines.reduce((sum, line) => sum + line.quantity * line.rate, 0) * 100) / 100;
      let invoice = state.invoices.get(body.request_key);
      if (!invoice) {
        state.invoicesCreated += 1;
        state.numbersUsed += 1;
        const recipient = state.recipients.find((row) => row.id === body.invoice.invoice_recipient_id)!;
        invoice = { id: 70 + state.invoicesCreated, organization_id: 1, invoice_number: `INV-2026-000${state.numbersUsed}`, invoice_recipient_id: recipient.id,
          recipient_name: recipient.name, invoice_billing_profile_id: 5, billing_profile_name: FIRM.name, invoice_date: body.invoice.invoice_date, due_date: body.invoice.due_date,
          currency: 'USD', origin: 'native', discount_type: 'none', discount_value: 0, subtotal_amount: total, discount_amount: 0, total_amount: total, amount_paid: 0,
          credit_total: 0, balance_due: total, status: 'draft', base_status: 'draft', archived: false, line_item_count: lines.length, created_at: '2026-12-28T00:00:00Z', updated_at: '2026-12-28T00:00:00Z' };
        state.invoices.set(body.request_key, invoice);
      } else if (invoice.base_status === 'draft') {
        Object.assign(invoice, { total_amount: total, subtotal_amount: total, balance_due: total });
      }
      if (body.draft_only) return json(route, { saved: true, invoice, send_schedule: null });
      state.confirmedTotals.push(body.confirmed_total);
      if (invoice.base_status === 'draft') {
        if (Number(body.confirmed_total) !== invoice.total_amount) return json(route, { saved: true, invoice, send_schedule: null, step: 'confirm', error: 'The total changed.' }, 409);
        if (options.failIssueOnce && !state.issueFailed) {
          state.issueFailed = true;
          return json(route, { saved: true, invoice, send_schedule: null, step: 'issue', error: 'Saved as a draft, but the invoice PDF couldn’t be made, so nothing was sent. Send again to try once more.' }, 422);
        }
        Object.assign(invoice, { base_status: 'open', status: 'open', issued_at: '2026-12-28T00:00:00Z', has_artifact: true });
      }
      let schedule = state.schedules.find((row) => row.invoice_id === invoice!.id && row.status !== 'failed');
      const failed = state.schedules.find((row) => row.invoice_id === invoice!.id && row.status === 'failed');
      if (!schedule && failed) { failed.status = 'pending'; failed.last_error = null; schedule = failed; }
      if (!schedule) {
        state.schedulesCreated += 1;
        schedule = { id: 90 + state.schedulesCreated, organization_id: 1, invoice_id: invoice.id as number, recipients: body.recipients, status: 'pending', attempts: 0, last_error: null, send_at: '2026-12-28T00:00:00Z', created_at: '2026-12-28T00:00:00Z' };
        state.schedules.push(schedule);
      }
      return json(route, { saved: true, invoice, send_schedule: schedule });
    }
    if (path === '/admin/invoice_send_schedules') {
      const invoiceId = Number(url.searchParams.get('invoice_id'));
      // The job runs between polls: the first try fails when asked to.
      for (const row of state.schedules) {
        if (row.status !== 'pending') continue;
        row.attempts += 1;
        if (options.failEmailOnce && !state.emailFailed) { state.emailFailed = true; row.status = 'failed'; row.last_error = 'RuntimeError: the email service is not answering.'; }
        else { row.status = 'sent'; state.emailsSent += 1; }
      }
      return json(route, { invoice_send_schedules: invoiceId ? state.schedules.filter((row) => row.invoice_id === invoiceId) : state.schedules });
    }
    if (path === '/admin/invoices') return json(route, { invoices: invoiceList() });
    const invoiceMatch = path.match(/^\/admin\/invoices\/(\d+)$/);
    if (invoiceMatch) {
      const found = invoiceList().find((row) => row.id === Number(invoiceMatch[1]));
      return found ? json(route, { invoice: { ...found, line_items: [], artifacts: [], payments: [], credit_notes: [], deliveries: [], events: [] } }) : json(route, { error: 'Invoice not found' }, 404);
    }
    if (path === '/admin/invoice_receivables') {
      return json(route, { as_of: '2026-12-28', totals: { outstanding: 0, overdue: 0, paid: 0, credits: 0, draft_count: 0, open_count: 0, overdue_count: 0 }, aging: { current: 0, days_1_30: 0, days_31_60: 0, days_61_90: 0, days_91_plus: 0 }, by_recipient: [] });
    }
    if (path === '/admin/invoice_recurrences') return json(route, { invoice_recurrences: [] });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 50 } });
  });
  return state;
}

async function startFromInvoices(page: Page) {
  await page.goto('/tools/invoices');
  await page.getByRole('link', { name: 'New invoice' }).click();
  await expect(page).toHaveURL(/\/tools\/invoices\/new$/);
  await expect(page.getByRole('heading', { name: 'New invoice', level: 1 })).toBeVisible();
}

async function setUpFirm(page: Page) {
  await expect(page.getByText('Your firm isn’t set up to send invoices yet.')).toBeVisible();
  await expect(page.getByLabel('Your firm’s name')).toHaveValue(FIRM.name);
  await expect(page.getByLabel('Email for replies')).toHaveValue(FIRM.email);
  await expect(page.getByLabel('Address', { exact: true })).toHaveValue(FIRM.address);
  await page.getByRole('button', { name: 'Save your firm’s details' }).click();
  await expect(page.getByLabel('Your firm’s name')).toHaveCount(0);
}

async function pickClient(page: Page, name: string) {
  await page.getByLabel('Customer', { exact: true }).selectOption({ label: name });
}

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`invoice in one place at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });

    test.skip(after, 'before pictures only');
    test('before: Invoices and its new-invoice form with no sender and no customers', async ({ page }) => {
      await fixture(page);
      await page.goto('/tools/invoices');
      await expect(page.getByRole('heading', { name: 'Invoices', level: 1 })).toBeVisible();
      await expect(page.getByText('Billed service fees')).toBeVisible();
      await shot(page, 'invoices', width);
      await page.getByRole('button', { name: 'New invoice' }).click();
      await expect(page.getByRole('dialog', { name: 'New invoice' })).toBeVisible();
      await settle(page);
      await shot(page, 'new-invoice', width);
    });
  });

  test.describe(`invoice in one place, after, at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });
    test.skip(!after, 'after pictures only');

    test('a first-timer bills a payroll client $450 and sends it without leaving the page', async ({ page }) => {
      const state = await fixture(page);
      await page.goto('/tools/invoices');
      await expect(page.getByRole('link', { name: 'Write one with the AI assistant' })).toBeVisible();
      await expect(page.getByText('Billed service fees')).toBeVisible();
      await shot(page, 'invoices', width);
      await page.getByRole('link', { name: 'New invoice' }).click();
      await expect(page).toHaveURL(/\/tools\/invoices\/new$/);
      await expect(page.getByLabel('Your firm’s name')).toHaveValue(FIRM.name);
      await shot(page, 'firm-setup', width);

      // Start writing first: setting up the firm must not lose it.
      await page.getByLabel('Description').fill('Payroll services for December 2026, two paydays');
      await setUpFirm(page);
      await expect(page.getByText('1 Example Way')).toBeVisible();
      await expect(page.getByLabel('Description')).toHaveValue('Payroll services for December 2026, two paydays');

      await pickClient(page, 'Harbor Bakery Sample');
      await expect(page.getByLabel('Name on the invoice')).toHaveValue('Harbor Bakery Sample');
      await expect(page.getByLabel('Billing email')).toHaveValue('books@harbor-bakery.example');
      await expect(page.getByText('Filled in from your payroll client’s record.')).toBeVisible();
      expect(state.customersCreated).toBe(0);
      if (width !== 1280) {
        await page.getByText('Filled in from your payroll client’s record.').evaluate((el) => el.scrollIntoView({ block: 'start' }));
        await page.evaluate(() => { document.querySelector('main')?.scrollBy(0, -90); window.scrollBy(0, -90); });
        await settle(page);
      }
      await shot(page, 'customer-from-client', width);
      await page.getByRole('button', { name: 'Save customer' }).click();
      await expect(page.getByText('Payroll client: Harbor Bakery Sample')).toBeVisible();

      await page.getByLabel('Price (USD)').fill('450');
      await expect(page.getByTestId('invoice-total')).toHaveText('$450.00');
      await page.getByLabel('Invoice date').fill('2026-12-28');
      await expect(page.getByLabel('Due date')).toHaveValue('2027-01-12');
      await expect(page.getByText('Leave it blank and the next number is used (INV-2026-0001).')).toBeVisible();

      // A normal sentence fits the description: wide at 1280, never cut off on a phone.
      const description = await page.getByLabel('Description').boundingBox();
      expect(description!.width).toBeGreaterThan(width === 1280 ? 520 : 280);
      expect(description!.x + description!.width).toBeLessThanOrEqual(width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
      await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
      await toTop(page);
      await settle(page);
      await shot(page, 'filled', width, width !== 1280);

      await page.getByRole('button', { name: 'Save and send' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm).toContainText('Harbor Bakery Sample');
      await expect(confirm).toContainText('books@harbor-bakery.example');
      await expect(confirm.getByTestId('confirm-total')).toHaveText('$450.00');
      await settle(page);
      await shot(page, 'confirm', width);
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();

      await expect(page.getByText('Invoice INV-2026-0001 for $450.00 was emailed to books@harbor-bakery.example with the PDF attached.')).toBeVisible({ timeout: 10_000 });
      await expect(page.getByTestId('invoice-total')).toHaveText('$450.00');
      await expect(page).toHaveURL(/\/tools\/invoices\/new$/);
      if (width === 1280) await toTop(page);
      await shot(page, 'sent', width);
      expect(state).toMatchObject({ invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 1, emailsSent: 1, customersCreated: 1 });
      expect(state.profiles).toHaveLength(1);
      expect(state.confirmedTotals).toEqual(['450.00']);
      expect([...state.invoices.values()][0].total_amount).toBe(450);
    });

    test('a client with no email on file: the page says so and asks for one', async ({ page }) => {
      const state = await fixture(page);
      await startFromInvoices(page);
      await setUpFirm(page);
      await pickClient(page, 'Reef Diner Sample');
      await expect(page.getByText('No email is on file for this client. Enter the address that should get invoices.')).toBeVisible();
      await expect(page.getByLabel('Billing email')).toHaveValue('');
      if (width !== 1280) {
        await page.getByText('No email is on file for this client.', { exact: false }).evaluate((el) => el.scrollIntoView({ block: 'center' }));
        await settle(page);
      }
      await shot(page, 'email-missing', width);
      await page.getByRole('button', { name: 'Save customer' }).click();
      await expect(page.getByText('No email address on file. Add one to send this invoice.')).toBeVisible();

      await page.getByLabel('Description').fill('Payroll services for December 2026');
      await page.getByLabel('Price (USD)').fill('450');
      await page.getByRole('button', { name: 'Save and send' }).click();
      await expect(page.getByText('There’s no email address for Reef Diner Sample. Add one in step 2, or save it as a draft for now.')).toBeVisible();
      await expect(page.getByRole('dialog', { name: 'Send this invoice?' })).toHaveCount(0);
      expect(state.saveRequests).toBe(0);

      await page.getByRole('button', { name: 'Add email' }).click();
      await page.getByLabel('Billing email').fill('pay@reef-diner.example');
      await page.getByRole('button', { name: 'Save customer' }).click();
      await page.getByRole('button', { name: 'Save and send' }).click();
      await page.getByRole('dialog', { name: 'Send this invoice?' }).getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText(/was emailed to pay@reef-diner\.example/)).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, emailsSent: 1, customersCreated: 1 });
    });

    test('sending fails, then Send again sends the same invoice', async ({ page }) => {
      const state = await fixture(page, { failEmailOnce: true });
      await startFromInvoices(page);
      await setUpFirm(page);
      await pickClient(page, 'Harbor Bakery Sample');
      await page.getByRole('button', { name: 'Save customer' }).click();
      await page.getByLabel('Description').fill('Payroll services for December 2026');
      await page.getByLabel('Price (USD)').fill('450');
      await page.getByRole('button', { name: 'Save and send' }).click();
      await page.getByRole('dialog', { name: 'Send this invoice?' }).getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('Invoice INV-2026-0001 is saved, but its email didn’t go: The email service is not answering.')).toBeVisible({ timeout: 10_000 });
      await shot(page, 'send-failed', width);
      await page.getByRole('button', { name: 'Send again' }).click();
      await expect(page.getByText('Invoice INV-2026-0001 for $450.00 was emailed to books@harbor-bakery.example with the PDF attached.')).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 1, emailsSent: 1 });
    });

    test('the PDF fails, then Send again finishes the same saved invoice', async ({ page }) => {
      const state = await fixture(page, { failIssueOnce: true });
      await startFromInvoices(page);
      await setUpFirm(page);
      await pickClient(page, 'Harbor Bakery Sample');
      await page.getByRole('button', { name: 'Save customer' }).click();
      await page.getByLabel('Description').fill('Payroll services for December 2026');
      await page.getByLabel('Price (USD)').fill('450');
      await page.getByRole('button', { name: 'Save and send' }).click();
      await page.getByRole('dialog', { name: 'Send this invoice?' }).getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('Saved as a draft, but the invoice PDF couldn’t be made, so nothing was sent.', { exact: false })).toBeVisible();
      await page.getByRole('button', { name: 'Send again' }).click();
      await expect(page.getByText(/Invoice INV-2026-0001 for \$450\.00 was emailed/)).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 1, emailsSent: 1 });
    });

    test('a double click, a retry or Back never makes or sends two', async ({ page }) => {
      const state = await fixture(page, { sendDelayMs: 700 });
      await startFromInvoices(page);
      await setUpFirm(page);
      await pickClient(page, 'Harbor Bakery Sample');
      await page.getByRole('button', { name: 'Save customer' }).click();
      await page.getByLabel('Description').fill('Payroll services for December 2026');
      await page.getByLabel('Price (USD)').fill('450');

      await page.getByRole('button', { name: 'Save as draft' }).dblclick();
      await expect(page.getByText('Saved as a draft. It’s in your invoice list; nothing was sent.', { exact: false })).toBeVisible();
      expect(state.saveRequests).toBe(1);

      await page.getByRole('button', { name: 'Save and send' }).dblclick();
      await page.getByRole('dialog', { name: 'Send this invoice?' }).getByRole('button', { name: 'Yes, send it' }).dblclick();
      await expect(page.getByText(/was emailed to books@harbor-bakery\.example/)).toBeVisible({ timeout: 10_000 });
      expect(state.saveRequests).toBe(2);

      // Back to Invoices and forward again: the page shows what it sent and asks nothing again.
      await page.goBack();
      await expect(page).toHaveURL(/\/tools\/invoices$/);
      await page.goForward();
      await expect(page.getByText(/was emailed to books@harbor-bakery\.example/)).toBeVisible();
      await expect(page.getByRole('button', { name: 'Save and send' })).toHaveCount(0);
      await page.reload();
      await expect(page.getByText(/Invoice INV-2026-0001/).first()).toBeVisible();
      expect(state).toMatchObject({ saveRequests: 2, invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 1, emailsSent: 1 });

      // Start another invoice begins a blank one.
      await page.getByRole('button', { name: 'Start another invoice' }).click();
      await expect(page.getByLabel('Description')).toHaveValue('');
      await expect(page.getByRole('button', { name: 'Save and send' })).toBeEnabled();
    });

    test('Save as draft saves and sends nothing; sending later sends that same draft', async ({ page }) => {
      const state = await fixture(page);
      await startFromInvoices(page);
      await setUpFirm(page);
      await pickClient(page, 'Harbor Bakery Sample');
      await page.getByRole('button', { name: 'Save customer' }).click();
      await page.getByLabel('Description').fill('Payroll services for December 2026');
      await page.getByLabel('Price (USD)').fill('450');
      await page.getByRole('button', { name: 'Save as draft' }).click();
      await expect(page.getByText('Saved as a draft. It’s in your invoice list; nothing was sent.', { exact: false })).toBeVisible();
      await shot(page, 'draft-saved', width);
      expect(state).toMatchObject({ invoicesCreated: 1, schedulesCreated: 0, emailsSent: 0 });
      expect([...state.invoices.values()][0].base_status).toBe('draft');

      await page.getByLabel('Price (USD)').fill('475');
      await page.getByRole('button', { name: 'Save and send' }).click();
      await expect(page.getByRole('dialog', { name: 'Send this invoice?' }).getByTestId('confirm-total')).toHaveText('$475.00');
      await page.getByRole('dialog', { name: 'Send this invoice?' }).getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('Invoice INV-2026-0001 for $475.00 was emailed', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 1, emailsSent: 1 });
    });
  });
}

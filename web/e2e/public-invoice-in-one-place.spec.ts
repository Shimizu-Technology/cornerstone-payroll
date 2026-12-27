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

type Options = {
  failIssueOnce?: boolean;
  /** The first email fails (just now, or two days ago). */
  failEmailOnce?: boolean;
  failEmailOld?: boolean;
  /** Someone cancels the first email before it goes. */
  cancelOnPoll?: boolean;
  /** The invoice was deleted in Invoices. */
  deleteOnSend?: boolean;
  /** The page's first load fails. */
  loadFailOnce?: boolean;
  sendDelayMs?: number;
  /** Before the first send, someone switches the draft to another customer and issues it in Invoices. */
  issueElsewhereOnce?: boolean;
  /** The first send's answer never arrives (the connection drops). */
  dropSendOnce?: boolean;
  /** The invoice is numbered, but its email can't be queued the first time. */
  queueFailOnce?: boolean;
  profile?: Record<string, unknown>;
  clients?: Client[];
};
type Schedule = { id: number; invoice_id: number; recipients: string[]; status: string; attempts: number; last_error: string | null; send_at: string; created_at: string; organization_id: number; first_claimed_at?: string | null };
type Client = { company_id: number; name: string; email: string | null; address: string | null; customer: Record<string, unknown> | null; customer_removed?: boolean };

const FIRM = { name: 'Lagoon Ledger Co', email: 'office@lagoon-ledger.example', phone: null, address: '1 Example Way\nHagåtña, GU 96910' };
const LIVE = ['pending', 'queued', 'sending', 'sent'];
const sameEmails = (left: string[], right: string[]) => left.map((email) => email.toLowerCase()).sort().join(',') === right.map((email) => email.toLowerCase()).sort().join(',');
const money = (value: number) => `$${value.toFixed(2)}`;

// A mock API that keeps the server's rules for "Save and send": what was
// confirmed (customer, email, total, amount due) is what goes out, once.
async function fixture(page: Page, options: Options = {}) {
  const state = {
    profiles: (options.profile ? [options.profile] : []) as Record<string, unknown>[],
    recipients: [] as Record<string, unknown>[],
    clients: options.clients ?? [
      { company_id: 11, name: 'Harbor Bakery Sample', email: 'books@harbor-bakery.example', address: '12 Sample Street\nHagåtña, GU 96910', customer: null },
      { company_id: 12, name: 'Reef Diner Sample', email: null, address: null, customer: null },
    ] as Client[],
    invoices: new Map<string, Record<string, unknown>>(),
    schedules: [] as Schedule[],
    saveRequests: 0,
    invoicesCreated: 0,
    numbersUsed: 0,
    schedulesCreated: 0,
    customersCreated: 0,
    emailsSent: 0,
    loadFailed: false,
    issuedElsewhere: false,
    sendDropped: false,
    queueFailed: false,
    issueFailed: false,
    emailFailed: false,
    cancelled: false,
    /** Paid or credited on the invoice, set by a test to stand for a payment recorded elsewhere. */
    paid: 0,
    confirmedTotals: [] as string[],
    confirmedRecipients: [] as number[],
    confirmedAmountsDue: [] as string[],
  };
  for (const client of state.clients) if (client.customer) state.recipients.push(client.customer);
  const invoiceList = () => [...state.invoices.values()];
  const withPayments = (invoice: Record<string, unknown>) => (invoice.base_status === 'draft' ? invoice
    : { ...invoice, amount_paid: state.paid, balance_due: invoice.base_status === 'voided' ? 0 : Math.max(0, (invoice.total_amount as number) - state.paid) });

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
    if (path === '/admin/invoice_billing_profiles/firm_details') {
      if (options.loadFailOnce && !state.loadFailed) { state.loadFailed = true; return json(route, { error: 'The server is busy. Try again in a moment.' }, 503); }
      return json(route, { firm_details: FIRM });
    }
    if (path === '/admin/invoice_billing_profiles' && method === 'GET') return json(route, { invoice_billing_profiles: state.profiles });
    if (path === '/admin/invoice_billing_profiles' && method === 'POST') {
      const saved = { id: 5, organization_id: 1, ...body.invoice_billing_profile, numbering_style: 'yearly', next_invoice_number_preview: 'INV-2026-0001', service_catalog: [], active: true, is_default: true };
      state.profiles.push(saved);
      return json(route, { invoice_billing_profile: saved }, 201);
    }
    if (path === '/admin/invoice_recipients/payroll_clients') return json(route, { payroll_clients: state.clients });
    if (path === '/admin/invoice_recipients/for_payroll_client') {
      const client = state.clients.find((row) => row.company_id === body.company_id)!;
      // An existing customer comes back exactly as saved (an archived one, brought back).
      if (client.customer) {
        const restored = client.customer.active === false;
        const saved = { ...client.customer, active: true };
        state.recipients = [...state.recipients.filter((row) => row.id !== saved.id), saved];
        Object.assign(client, { customer: saved, customer_removed: false });
        return json(route, { invoice_recipient: saved, reused: true, restored, customer_choice: null, customer_count: 1 });
      }
      const saved = {
        id: 30 + state.customersCreated, organization_id: 1, company_id: client.company_id, template_type: 'standard', active: true,
        payment_terms: 'Net 15', default_rate: null, ...body.invoice_recipient,
      };
      state.customersCreated += 1;
      state.recipients.push(saved);
      client.customer = saved;
      return json(route, { invoice_recipient: saved, reused: false, restored: false }, 201);
    }
    const recipientMatch = path.match(/^\/admin\/invoice_recipients\/(\d+)$/);
    if (recipientMatch && method === 'PATCH') {
      const existing = state.recipients.find((row) => row.id === Number(recipientMatch[1]))!;
      const saved = { ...existing, ...body.invoice_recipient };
      state.recipients = state.recipients.map((row) => row.id === saved.id ? saved : row);
      return json(route, { invoice_recipient: saved });
    }
    if (path === '/admin/invoice_recipients') return json(route, { invoice_recipients: state.recipients.filter((row) => row.active !== false) });
    if (path === '/admin/invoices/save_and_send') {
      if (options.dropSendOnce && !body.draft_only && !state.sendDropped) { state.sendDropped = true; return route.abort('connectionreset'); }
      state.saveRequests += 1;
      if (options.sendDelayMs) await new Promise((resolve) => setTimeout(resolve, options.sendDelayMs));
      const lines = (body.invoice.line_items as { quantity: number; rate: number }[]);
      const total = Math.round(lines.reduce((sum, line) => sum + line.quantity * line.rate, 0) * 100) / 100;
      const customer = state.recipients.find((row) => row.id === body.invoice.invoice_recipient_id)!;
      let invoice = state.invoices.get(body.request_key);
      if (!invoice) {
        state.invoicesCreated += 1;
        state.numbersUsed += 1;
        invoice = { id: 70 + state.invoicesCreated, organization_id: 1, invoice_number: `INV-2026-000${state.numbersUsed}`, invoice_billing_profile_id: 5,
          billing_profile_name: FIRM.name, currency: 'USD', origin: 'native', discount_type: 'none', discount_value: 0, discount_amount: 0, amount_paid: 0,
          credit_total: 0, status: 'draft', base_status: 'draft', archived: false, created_at: '2026-12-28T00:00:00Z', updated_at: '2026-12-28T00:00:00Z' };
        state.invoices.set(body.request_key, invoice);
      }
      if (options.deleteOnSend) {
        Object.assign(invoice, { archived: true });
        return json(route, { saved: false, step: 'deleted', invoice, send_schedule: null, error: 'This invoice was deleted in Invoices, so nothing was saved or sent. Start another invoice to bill again.' }, 410);
      }
      if (invoice.base_status === 'draft') {
        Object.assign(invoice, { invoice_recipient_id: customer.id, recipient_name: customer.name, invoice_recipient: customer, invoice_date: body.invoice.invoice_date,
          due_date: body.invoice.due_date, total_amount: total, subtotal_amount: total, balance_due: total, line_item_count: lines.length });
      }
      if (body.draft_only) return json(route, { saved: true, invoice, send_schedule: null });
      if (options.issueElsewhereOnce && !state.issuedElsewhere) {
        state.issuedElsewhere = true;
        const other = { id: 77, organization_id: 1, company_id: 12, name: 'Reef Diner Sample', email: 'pay@reef-diner.example', address: null, active: true, payment_terms: 'Net 15', template_type: 'standard', default_rate: null };
        state.recipients.push(other);
        Object.assign(invoice, { invoice_recipient_id: 77, recipient_name: other.name, invoice_recipient: other, base_status: 'open', status: 'open',
          issued_at: '2026-12-28T00:00:00Z', has_artifact: true });
      }
      const current = withPayments(invoice);
      const latest = state.schedules.filter((row) => row.invoice_id === invoice!.id).sort((left, right) => right.id - left.id)[0] ?? null;
      const answer = (extra: Record<string, unknown>, status = 200) => json(route, { saved: true, invoice: current, send_schedule: latest, ...extra }, status);
      state.confirmedTotals.push(body.confirmed_total);
      state.confirmedRecipients.push(body.confirmed_recipient_id);
      state.confirmedAmountsDue.push(body.confirmed_amount_due);
      const confirmAgain = (error: string) => answer({ step: 'confirm', error }, 409);
      const changed = (): string | null => {
        const now = withPayments(invoice!);
        if (body.confirmed_recipient_id !== now.invoice_recipient_id) return `This invoice is now for ${now.recipient_name}, not the customer you confirmed. Nothing was sent. Check who it’s for and send again.`;
        if (Number(body.confirmed_total) !== now.total_amount) return `The total is now ${money(now.total_amount as number)}, not the ${money(Number(body.confirmed_total))} you confirmed. Nothing was sent. Check the invoice and send again.`;
        if (now.base_status !== 'draft' && Number(body.confirmed_amount_due) !== now.balance_due) {
          return `Invoice ${now.invoice_number} is ${money(now.total_amount as number)}, and ${money(state.paid)} is already paid or credited, so the email will say ${money(now.balance_due as number)} is due. Nothing was sent. Check the amounts and send again.`;
        }
        return null;
      };
      if (invoice.base_status === 'draft') {
        const change = changed();
        if (change) return confirmAgain(change);
        if (!sameEmails([String(customer.email)], body.recipients)) return confirmAgain('The customer’s email changed. Nothing was sent. Check the email and send again.');
        if (options.failIssueOnce && !state.issueFailed) {
          state.issueFailed = true;
          return answer({ step: 'issue', error: 'Saved as a draft, but the invoice PDF couldn’t be made, so nothing was sent. Send again to try once more.' }, 422);
        }
        Object.assign(invoice, { base_status: 'open', status: 'open', issued_at: '2026-12-28T00:00:00Z', has_artifact: true });
        if (options.queueFailOnce && !state.queueFailed) {
          state.queueFailed = true;
          return json(route, { saved: true, invoice: withPayments(invoice), send_schedule: null, step: 'email',
            error: `Invoice ${invoice.invoice_number as string} is saved and numbered, but its email couldn’t be queued, so it wasn’t sent. Send again to try once more.` }, 422);
        }
      }
      // As the server, under the invoice's lock: a live or sent email as it is,
      // then a send not seen, then the confirmation again.
      const issuedNow = withPayments(invoice);
      if (latest && LIVE.includes(latest.status)) {
        const notice = sameEmails(latest.recipients, body.recipients) ? undefined : `Invoice ${issuedNow.invoice_number}’s email is already going to ${latest.recipients.join(', ')}.`;
        return json(route, { saved: true, invoice: issuedNow, send_schedule: latest, notice });
      }
      if (latest && latest.id !== body.seen_send_id) {
        return json(route, { saved: true, invoice: issuedNow, send_schedule: latest, step: 'email', error: `The email for invoice ${issuedNow.invoice_number} changed while you were away. Nothing was sent.` }, 409);
      }
      const change = changed();
      if (change) return json(route, { saved: true, invoice: issuedNow, send_schedule: latest, step: 'confirm', error: change }, 409);
      const retryable = (row: Schedule) => !row.first_claimed_at || Date.now() - new Date(row.first_claimed_at).getTime() < 24 * 3600 * 1000;
      if (latest && latest.status === 'failed' && sameEmails(latest.recipients, body.recipients)) {
        if (!retryable(latest)) return json(route, { saved: true, invoice: issuedNow, send_schedule: latest, step: 'email', error: 'It failed more than a day ago, so it can’t be tried again from here.' }, 422);
        Object.assign(latest, { status: 'pending', last_error: null });
        return json(route, { saved: true, invoice: issuedNow, send_schedule: latest });
      }
      state.schedulesCreated += 1;
      const schedule: Schedule = { id: 90 + state.schedulesCreated, organization_id: 1, invoice_id: invoice.id as number, recipients: body.recipients, status: 'pending', attempts: 0, last_error: null, send_at: '2026-12-28T00:00:00Z', created_at: '2026-12-28T00:00:00Z', first_claimed_at: null };
      state.schedules.push(schedule);
      return json(route, { saved: true, invoice: issuedNow, send_schedule: schedule });
    }
    if (path === '/admin/invoice_send_schedules') {
      const invoiceId = Number(url.searchParams.get('invoice_id'));
      // The job runs between polls: the first try fails or is cancelled when asked to.
      for (const row of state.schedules) {
        if (row.status !== 'pending') continue;
        row.attempts += 1;
        if ((options.failEmailOnce || options.failEmailOld) && !state.emailFailed) {
          state.emailFailed = true;
          Object.assign(row, { status: 'failed', last_error: 'RuntimeError: the email service is not answering.',
            first_claimed_at: new Date(Date.now() - (options.failEmailOld ? 2 * 24 * 3600 * 1000 : 0)).toISOString() });
        } else if (options.cancelOnPoll && !state.cancelled) {
          state.cancelled = true;
          row.status = 'cancelled';
        } else { row.status = 'sent'; state.emailsSent += 1; }
      }
      return json(route, { invoice_send_schedules: invoiceId ? state.schedules.filter((row) => row.invoice_id === invoiceId) : state.schedules });
    }
    if (path === '/admin/invoices') return json(route, { invoices: invoiceList().map(withPayments) });
    const invoiceMatch = path.match(/^\/admin\/invoices\/(\d+)$/);
    if (invoiceMatch) {
      const found = invoiceList().find((row) => row.id === Number(invoiceMatch[1]));
      return found ? json(route, { invoice: { ...withPayments(found), line_items: [], artifacts: [], payments: [], credit_notes: [], deliveries: [], events: [] } }) : json(route, { error: 'Invoice not found' }, 404);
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

// From no sender: the firm, Harbor Bakery as the customer, and $450 for December.
async function fillBasics(page: Page) {
  await startFromInvoices(page);
  await setUpFirm(page);
  await pickClient(page, 'Harbor Bakery Sample');
  await page.getByRole('button', { name: 'Save customer' }).click();
  await expect(page.getByText('Payroll client: Harbor Bakery Sample')).toBeVisible();
  await page.getByLabel('Description').fill('Payroll services for December 2026');
  await page.getByLabel('Price (USD)').fill('450');
}

async function confirmSend(page: Page) {
  await page.getByRole('button', { name: 'Save and send' }).click();
  await page.getByRole('dialog', { name: 'Send this invoice?' }).getByRole('button', { name: 'Yes, send it' }).click();
  // The page takes typing again once the box has faded out.
  await expect(page.getByRole('dialog')).toHaveCount(0);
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
      await expect(page.getByRole('dialog')).toHaveCount(0);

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
      await confirmSend(page);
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
      await confirmSend(page);
      await expect(page.getByText('Invoice INV-2026-0001 is saved, but its email to books@harbor-bakery.example didn’t go: The email service is not answering. Press Send again', { exact: false })).toBeVisible({ timeout: 10_000 });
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
      await confirmSend(page);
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
      // Kept for this signed-in person only (user 1, organization 1, book 1).
      expect(await page.evaluate(() => Object.keys(sessionStorage).filter((key) => key.startsWith('invoice-new:')))).toEqual(['invoice-new:1:1:1']);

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

    test('a customer changed after a failed PDF is confirmed again, and the new customer’s invoice goes to them', async ({ page }) => {
      const state = await fixture(page, { failIssueOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('Saved as a draft, but the invoice PDF couldn’t be made, so nothing was sent.', { exact: false })).toBeVisible();

      await pickClient(page, 'Reef Diner Sample');
      await page.getByLabel('Billing email').fill('pay@reef-diner.example');
      await page.getByRole('button', { name: 'Save customer' }).click();
      await expect(page.getByText('Payroll client: Reef Diner Sample')).toBeVisible();
      await expect(page.getByText('pay@reef-diner.example')).toBeVisible();
      await page.getByRole('button', { name: 'Send again' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm).toContainText('Reef Diner Sample');
      await expect(confirm).toContainText('pay@reef-diner.example');
      await settle(page);
      await shot(page, 'confirm-again', width);
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('Invoice INV-2026-0001 for $450.00 was emailed to pay@reef-diner.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state.confirmedRecipients).toEqual([30, 31]);
      expect(state.schedules.map((row) => row.recipients)).toEqual([['pay@reef-diner.example']]);
      expect(state).toMatchObject({ invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 1, emailsSent: 1 });
    });

    test('while saving or sending, the form and Start another invoice are off', async ({ page }) => {
      await fixture(page, { sendDelayMs: 1200, failEmailOnce: true });
      await fillBasics(page);
      await page.getByRole('button', { name: 'Save as draft' }).click();
      await expect(page.getByLabel('Description')).toBeDisabled();
      await expect(page.getByLabel('Price (USD)')).toBeDisabled();
      await expect(page.getByLabel('Description')).toBeEnabled({ timeout: 5_000 });

      await confirmSend(page);
      await expect(page.getByText('its email to books@harbor-bakery.example didn’t go', { exact: false })).toBeVisible({ timeout: 10_000 });
      await page.getByRole('button', { name: 'Send again' }).click();
      await expect(page.getByRole('button', { name: 'Start another invoice' })).toBeDisabled();
      await expect(page.getByText('was emailed to books@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      await expect(page.getByRole('button', { name: 'Start another invoice' })).toBeEnabled();
    });

    test('a saved service uses the service month and keeps a typed price; the month follows the invoice date', async ({ page }) => {
      await fixture(page, {
        profile: {
          id: 5, organization_id: 1, name: FIRM.name, legal_name: FIRM.name, email: FIRM.email, address: FIRM.address, numbering_style: 'continuing',
          next_invoice_number_preview: '1001', invoice_prefix: '', active: true, is_default: true,
          service_catalog: [{ name: 'Monthly payroll', description_template: 'Payroll services for {month}', line_kind: 'service_fee' }],
        },
      });
      await startFromInvoices(page);
      await page.getByLabel('Invoice date').fill('2027-01-05');
      await page.getByText('More options: discount, payment terms, notes').click();
      await expect(page.getByLabel('Service period start')).toHaveValue('2027-01-01');
      await expect(page.getByLabel('Service period end')).toHaveValue('2027-01-31');

      // A price typed before the description stays when a saved service fills the line.
      await page.getByLabel('Price (USD)').fill('450');
      await page.getByLabel('Add a saved service').selectOption({ label: 'Monthly payroll' });
      await expect(page.getByLabel('Description')).toHaveValue('Payroll services for January 2027');
      await expect(page.getByLabel('Price (USD)')).toHaveValue('450');
      await expect(page.getByTestId('invoice-total')).toHaveText('$450.00');

      await page.getByLabel('Invoice date').fill('2027-02-03');
      await expect(page.getByLabel('Service period start')).toHaveValue('2027-02-01');
      await expect(page.getByLabel('Description')).toHaveValue('Payroll services for February 2027');

      // A period the person sets stays put, and the saved service's month follows it.
      await page.getByLabel('Service period start').fill('2026-12-01');
      await page.getByLabel('Service period end').fill('2026-12-31');
      await expect(page.getByLabel('Description')).toHaveValue('Payroll services for December 2026');
      await page.getByLabel('Invoice date').fill('2027-03-01');
      await expect(page.getByLabel('Service period start')).toHaveValue('2026-12-01');
      await expect(page.getByLabel('Description')).toHaveValue('Payroll services for December 2026');
      await expect(page.getByLabel('Description')).not.toHaveValue(/Invalid Date/);
    });

    test('a day-old failure isn’t offered again; a corrected address is confirmed and sent', async ({ page }) => {
      const state = await fixture(page, { failEmailOld: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('It failed more than a day ago, so it can’t be tried again from here.', { exact: false })).toBeVisible({ timeout: 10_000 });
      await expect(page.getByRole('button', { name: 'Send again' })).toHaveCount(0);
      await expect(page.getByText(/24|idempotency|unpaid open/)).toHaveCount(0);

      await page.getByLabel('Send to').fill('accounts@harbor-bakery.example');
      if (width === 1280) await toTop(page);
      else await page.getByLabel('Send to').evaluate((el) => el.scrollIntoView({ block: 'center' }));
      await settle(page);
      await shot(page, 'correct-email', width);
      await page.getByRole('button', { name: 'Send to this address' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm).toContainText('accounts@harbor-bakery.example');
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('Invoice INV-2026-0001 for $450.00 was emailed to accounts@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, numbersUsed: 1, schedulesCreated: 2, emailsSent: 1 });

      // Coming back shows the newest email, not the first.
      await page.reload();
      await expect(page.getByText('was emailed to accounts@harbor-bakery.example', { exact: false })).toBeVisible();
    });

    test('a cancelled email goes again only after confirming, with the amount due when part is paid', async ({ page }) => {
      const state = await fixture(page, { cancelOnPoll: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('The email for invoice INV-2026-0001 to books@harbor-bakery.example was cancelled, so it wasn’t sent.', { exact: false })).toBeVisible({ timeout: 10_000 });

      state.paid = 200; // recorded on the Invoices page meanwhile
      await page.reload();
      await expect(page.getByTestId('invoice-amount-due')).toContainText('$250.00');
      await page.getByRole('button', { name: 'Send again' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm.getByTestId('confirm-total')).toHaveText('$450.00');
      await expect(confirm.getByTestId('confirm-amount-due')).toHaveText('$250.00');
      await settle(page);
      await shot(page, 'amount-due', width);
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('was emailed to books@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state.confirmedAmountsDue.at(-1)).toBe('250.00');
      expect(state).toMatchObject({ invoicesCreated: 1, schedulesCreated: 2, emailsSent: 1 });
    });

    test('when the page can’t load it says so with Try again, never the empty setup form', async ({ page }) => {
      await fixture(page, { loadFailOnce: true });
      await startFromInvoices(page);
      await expect(page.getByText('Your senders and customers didn’t load', { exact: false })).toBeVisible();
      await expect(page.getByText('Your firm isn’t set up to send invoices yet.')).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Save and send' })).toHaveCount(0);
      await shot(page, 'load-error', width);
      await page.getByRole('button', { name: 'Try again' }).click();
      await expect(page.getByText('Your firm isn’t set up to send invoices yet.')).toBeVisible();
    });

    test('a deleted invoice stays deleted and the page offers Start another invoice', async ({ page }) => {
      const state = await fixture(page, { deleteOnSend: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('This invoice was deleted in Invoices, so nothing was saved or sent.', { exact: false })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Save and send' })).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Send again' })).toHaveCount(0);
      await page.getByRole('button', { name: 'Start another invoice' }).click();
      await expect(page.getByLabel('Description')).toHaveValue('');
      expect(state.schedulesCreated).toBe(0);
    });

    test('a client whose customer was removed comes back exactly as it was saved', async ({ page }) => {
      const saved = { id: 40, organization_id: 1, company_id: 11, name: 'Harbor Bakery Saved Name', email: 'saved@harbor-bakery.example', address: '9 Saved Street', template_type: 'standard', active: false, payment_terms: 'Net 15', default_rate: null };
      const state = await fixture(page, { clients: [
        { company_id: 11, name: 'Harbor Bakery Sample', email: 'books@harbor-bakery.example', address: '12 Sample Street', customer: saved, customer_removed: true },
      ] });
      await startFromInvoices(page);
      await setUpFirm(page);
      await pickClient(page, 'Harbor Bakery Sample (removed before)');
      await expect(page.getByText('You removed this customer before.', { exact: false })).toBeVisible();
      await expect(page.getByLabel('Name on the invoice')).toHaveValue('Harbor Bakery Saved Name');
      await expect(page.getByLabel('Billing email')).toHaveValue('saved@harbor-bakery.example');
      if (width !== 1280) {
        await page.getByText('You removed this customer before.', { exact: false }).evaluate((el) => el.scrollIntoView({ block: 'center' }));
        await settle(page);
      }
      await shot(page, 'removed-customer', width);
      await page.getByRole('button', { name: 'Save customer' }).click();
      await expect(page.getByText('Brought back the customer you removed before, as it was saved.')).toBeVisible();
      await expect(page.getByText('saved@harbor-bakery.example')).toBeVisible();
      expect(state.customersCreated).toBe(0);
    });

    test('Send again asks again when the amount due changed since the last confirmation', async ({ page }) => {
      const state = await fixture(page, { failEmailOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('its email to books@harbor-bakery.example didn’t go', { exact: false })).toBeVisible({ timeout: 10_000 });

      state.paid = 200; // recorded on the Invoices page meanwhile
      await page.reload();
      await expect(page.getByTestId('invoice-amount-due')).toContainText('$250.00');
      await page.getByRole('button', { name: 'Send again' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm.getByTestId('confirm-amount-due')).toHaveText('$250.00');
      expect(state.emailsSent).toBe(0);
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('was emailed to books@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state.confirmedAmountsDue.at(-1)).toBe('250.00');
      expect(state).toMatchObject({ invoicesCreated: 1, schedulesCreated: 1, emailsSent: 1 });
    });

    test('an invoice issued elsewhere for another customer: the page shows that customer and their email, and asks again', async ({ page }) => {
      const state = await fixture(page, { issueElsewhereOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('This invoice is now for Reef Diner Sample, not the customer you confirmed.', { exact: false })).toBeVisible();
      const panel = page.getByRole('complementary', { name: 'Total and send' });
      await expect(panel.getByText(/^For Reef Diner Sample, due/)).toBeVisible();
      await expect(page.getByLabel('Send to')).toHaveValue('pay@reef-diner.example');
      expect(state.schedulesCreated).toBe(0);

      await page.getByRole('button', { name: 'Send again' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm).toContainText('Reef Diner Sample');
      await expect(confirm).toContainText('pay@reef-diner.example');
      await expect(confirm).not.toContainText('books@harbor-bakery.example');
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('was emailed to pay@reef-diner.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state.schedules.map((row) => row.recipients)).toEqual([['pay@reef-diner.example']]);
    });

    test('a customer email changed elsewhere is taken from the answer, so confirming again works', async ({ page }) => {
      const state = await fixture(page, { failIssueOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('the invoice PDF couldn’t be made', { exact: false })).toBeVisible();

      state.recipients[0].email = 'accounts@harbor-bakery.example'; // changed in Invoices meanwhile
      await page.getByRole('button', { name: 'Send again' }).click();
      await expect(page.getByText('The customer’s email changed.', { exact: false })).toBeVisible();
      await page.getByRole('button', { name: 'Send again' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm).toContainText('accounts@harbor-bakery.example');
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('was emailed to accounts@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, schedulesCreated: 1, emailsSent: 1 });
    });

    test('when the server doesn’t answer, the page says it can’t tell, and sending again is safe', async ({ page }) => {
      const state = await fixture(page, { dropSendOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('The server didn’t answer, so this page can’t tell whether the invoice was saved, numbered or emailed.', { exact: false })).toBeVisible();
      await expect(page.getByText(/Nothing was saved/)).toHaveCount(0);
      await confirmSend(page);
      await expect(page.getByText('was emailed to books@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state).toMatchObject({ invoicesCreated: 1, schedulesCreated: 1, emailsSent: 1 });
    });

    test('numbered but not queued says so; an email sent from Invoices meanwhile clears it', async ({ page }) => {
      const state = await fixture(page, { queueFailOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      const notQueued = page.getByText('Invoice INV-2026-0001 is saved and numbered, but its email couldn’t be queued', { exact: false });
      await expect(notQueued).toBeVisible();
      await expect(page.getByRole('button', { name: 'Send again' })).toBeVisible();

      const invoiceId = [...state.invoices.values()][0].id as number;
      state.schedules.push({ id: 120, organization_id: 1, invoice_id: invoiceId, recipients: ['books@harbor-bakery.example'], status: 'sent', attempts: 1,
        last_error: null, send_at: '2026-12-28T00:00:00Z', created_at: '2026-12-28T00:00:00Z' });
      await page.reload();
      await expect(page.getByText('was emailed to books@harbor-bakery.example', { exact: false })).toBeVisible();
      await expect(notQueued).toHaveCount(0);
    });

    test('a voided invoice’s failed email doesn’t offer Send again, and says why', async ({ page }) => {
      const state = await fixture(page, { failEmailOnce: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('its email to books@harbor-bakery.example didn’t go', { exact: false })).toBeVisible({ timeout: 10_000 });

      Object.assign([...state.invoices.values()][0], { base_status: 'voided', status: 'voided' }); // voided in Invoices
      await page.reload();
      await expect(page.getByText('Invoice INV-2026-0001 was voided, so it can’t be emailed.', { exact: false })).toBeVisible();
      await expect(page.getByText(/Press Send again|corrected address/)).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Send again' })).toHaveCount(0);
      await expect(page.getByLabel('Send to')).toHaveCount(0);
    });

    test('Send to takes several addresses separated by commas, as the server does', async ({ page }) => {
      const state = await fixture(page, { failEmailOld: true });
      await fillBasics(page);
      await confirmSend(page);
      await expect(page.getByText('It failed more than a day ago', { exact: false })).toBeVisible({ timeout: 10_000 });

      await page.getByLabel('Send to').fill('accounts@harbor-bakery.example, not-an-address');
      await expect(page.getByText('Enter up to 10 email addresses, separated by commas.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Send to this address' })).toBeDisabled();
      await page.getByLabel('Send to').fill('accounts@harbor-bakery.example, owner@harbor-bakery.example');
      await page.getByRole('button', { name: 'Send to this address' }).click();
      const confirm = page.getByRole('dialog', { name: 'Send this invoice?' });
      await expect(confirm).toContainText('accounts@harbor-bakery.example, owner@harbor-bakery.example');
      await confirm.getByRole('button', { name: 'Yes, send it' }).click();
      await expect(page.getByText('was emailed to accounts@harbor-bakery.example, owner@harbor-bakery.example', { exact: false })).toBeVisible({ timeout: 10_000 });
      expect(state.schedules.at(-1)?.recipients).toEqual(['accounts@harbor-bakery.example', 'owner@harbor-bakery.example']);
    });
  });
}

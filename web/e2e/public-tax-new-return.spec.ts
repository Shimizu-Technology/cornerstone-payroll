import { expect, test, type Locator, type Page, type Route } from '@playwright/test';

// "New return" in one save: someone new or a client we have, the return, its
// fee and the papers to ask for, at a phone and a desktop width. The API is
// mocked with the server's own answers (TaxReturnStartsController). Every
// person, phone and amount is made up. Set E2E_EVIDENCE_DIR to save pictures.

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;
const NOW = new Date('2027-01-12T02:00:00Z');

type Json = Record<string, unknown>;
interface Start { request_key: string; tax_client_id?: number; client?: Json; confirmed_client_ids?: number[]; tax_return: Json; requests: Json[] }

const client = (id: number, name: string, extra: Json = {}): Json => ({
  id, client_type: 'individual', display_name: name, first_name: name.split(' ')[0], last_name: name.split(' ')[1], business_name: null, email: null,
  phone: null, filing_status: null, system_kind: null, internal: false, archived: false, archived_at: null,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});
const stage = (id: number, name: string, extra: Json = {}): Json => ({
  id, name, slug: name.toLowerCase().replace(' ', '_'), description: null, color: null, position: id * 10, notify_client: false, is_active: true,
  requires_signature_before_entry: false, requires_review_before_entry: false, requests_signature_on_entry: false, is_terminal: false,
  portal_action_kind: 'none', platform_default_key: null, ...extra,
});

/** A firm with two clients called Rosa Demo, told apart by phone. */
class Firm {
  clients: Json[] = [client(5, 'Rosa Demo', { phone: '671-555-0100' }), client(6, 'Rosa Demo', { phone: '671-555-0199', business_name: 'Demo Bakery' })];
  returns: Json[] = [];
  starts: Start[] = [];
  /** Answers the next start with this instead. */
  refuseNext?: { status: number; body: Json } | 'offline';

  async open(page: Page, path: string): Promise<void> {
    await page.clock.setFixedTime(NOW);
    await page.route('**/api/v1/**', (route) => this.answer(route));
    await page.goto(path);
  }

  private start(input: Start): { status: number; body: Json } {
    this.starts.push(input);
    const known = input.client
      ? this.clients.filter((item) => !input.confirmed_client_ids?.includes(item.id as number)
        && (item.display_name === `${input.client?.first_name} ${input.client?.last_name}` || (item.phone && item.phone === input.client?.phone)))
      : [];
    if (known.length > 0) {
      return { status: 409, body: { code: 'tax_client_exists', error: `We already have a ${known[0].display_name}.`,
        matches: known.map((item) => ({ id: item.id, name: item.display_name, client_type: item.client_type, business_name: item.business_name, phone: item.phone, archived: false })) } };
    }
    let who = this.clients.find((item) => item.id === input.tax_client_id);
    if (!who) {
      who = client(20 + this.clients.length, `${input.client?.first_name} ${input.client?.last_name}`, { phone: input.client?.phone });
      this.clients.push(who);
    }
    const started: Json = {
      ...input.tax_return, id: 71 + this.returns.length, tax_client_id: who.id, client_display_name: who.display_name,
      stage: { id: input.tax_return.tax_workflow_stage_id, name: 'Documents Pending', color: null, is_terminal: false },
      assigned_to: input.tax_return.assigned_to_id ? { id: 3, name: 'Example Preparer' } : null, reviewed_by: null, signature_status: 'not_needed', payment_status: 'unpaid',
    };
    this.returns.push(started);
    return { status: 201, body: { return: started, client: who, document_requests: input.requests, client_email: null, repeated: false } };
  }

  private async answer(route: Route): Promise<void> {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'preparer@example.test', name: 'Example Preparer', role: 'org_admin', organization_id: 1, organization_name: 'Sample Tax Firm',
          company_id: 7, company_name: 'Sample Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Sample Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Sample Tax Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin', client_portal_active: true });
    if (path === '/tax_practice/staff_members') return json({ staff_members: [{ id: 3, name: 'Example Preparer', tax_role: 'admin' }, { id: 4, name: 'Example Checker', tax_role: 'employee' }] });
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/workflow_stages') {
      return json({ workflow_stages: [stage(1, 'Intake Received'), stage(2, 'Documents Pending', { portal_action_kind: 'documents_needed' }), stage(3, 'Complete', { is_terminal: true })] });
    }
    if (path === '/tax_practice/returns/summary') {
      return json({
        counts: { total: 12, open: 12, finished: 0, late: 0, due_soon: 0, in_review: 0, ready_for_pickup: 0, unpaid: 0, mine: 4, waiting_for_my_review: 0 },
        by_stage: [], today: '2027-01-12', late_returns: [], waiting_for_my_review: [],
      });
    }
    if (path === '/tax_practice/clients') {
      const wanted = (url.searchParams.get('q') ?? '').toLowerCase();
      const digits = wanted.replace(/\D/g, '');
      const found = this.clients.filter((item) => [item.display_name, item.business_name].some((value) => String(value ?? '').toLowerCase().includes(wanted))
        || (digits && String(item.phone ?? '').replace(/\D/g, '').includes(digits)));
      return json({ clients: found, meta: { page: 1, per_page: 8, total: found.length } });
    }
    const one = /^\/tax_practice\/clients\/(\d+)$/.exec(path);
    if (one) return json({ client: { ...this.clients.find((item) => item.id === Number(one[1])), contacts: [], dependents: [], service_types: [] } });
    if (path === '/tax_practice/returns/start') {
      const refused = this.refuseNext;
      this.refuseNext = undefined;
      if (refused) this.starts.push(request.postDataJSON() as Start);
      if (refused === 'offline') return route.abort('internetdisconnected');
      const { status, body } = refused ?? this.start(request.postDataJSON() as Start);
      return json(body, status);
    }
    if (path === '/tax_practice/returns') return json({ returns: this.returns, meta: { page: 1, per_page: 50, total: this.returns.length } });
    return json({ error: 'Not mocked', code: 'not_mocked' }, 404);
  }
}

/** Nothing scrolls sideways; saves a picture when asked. */
async function check(page: Page, name: string, top?: Locator): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll).toBeLessThanOrEqual(widths.inner);
  const body = page.getByRole('dialog').locator('form').locator('..');
  expect(await body.evaluate((node) => node.scrollWidth - node.clientWidth)).toBeLessThanOrEqual(0);
  await top?.scrollIntoViewIfNeeded();
  const dir = process.env.E2E_EVIDENCE_DIR;
  if (dir) await page.screenshot({ path: `${dir}/after-${name}-${widths.inner}.png`, animations: 'disabled' });
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`New return at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    const form = (page: Page): Locator => page.getByRole('dialog', { name: 'New return' });
    const typePerson = async (dialog: Locator, first: string, last: string): Promise<void> => {
      await dialog.getByLabel('First name').fill(first);
      await dialog.getByLabel('Last name').fill(last);
    };

    test('someone new, their return, its fee and two papers take one save from Tax Home', async ({ page }) => {
      const firm = new Firm();
      const did = { taps: 0, boxes: 0 };
      const tap = async (target: Locator) => { await target.click(); did.taps += 1; };
      const type = async (label: string, text: string) => { await form(page).getByLabel(label).fill(text); did.boxes += 1; };
      await firm.open(page, '/tax');
      await tap(page.getByRole('button', { name: /New return/ }));
      await expect(form(page)).toBeVisible();
      await check(page, 'new-return');
      await expect(form(page).getByText('Social Security numbers stay in your tax software, not here.')).toBeVisible();
      await type('First name', 'Mina');
      await type('Last name', 'Example');
      await type('Address (optional)', '12 Sample Street, Hagåtña');
      await type('Phone (optional)', '671-555-0123');
      await type('Email (optional)', 'mina@example.test');
      await type('Our fee (optional)', '175');
      await expect(form(page).getByLabel('Tax year')).toHaveValue('2026');
      await expect(form(page).getByLabel('Due date')).toHaveValue('2027-04-15');
      // The job itself, client, return and fee, is two taps and six boxes. Each paper is one more tap.
      await form(page).getByRole('button', { name: 'W-2', exact: true }).click();
      await form(page).getByRole('button', { name: 'Photo ID' }).click();
      await expect(form(page).getByText(/the client gets one email in about 5 minutes/)).toBeVisible();
      await check(page, 'new-return-filled', form(page).getByText('Papers to ask for'));
      const save = form(page).getByRole('button', { name: 'Add Mina and start' });
      if (mobile) expect((await save.boundingBox())?.height ?? 0).toBeGreaterThanOrEqual(44);
      await tap(save);
      await expect(page).toHaveURL(/\/tax\/returns\/71$/);
      expect(did).toEqual({ taps: 2, boxes: 6 });
      expect(firm.starts).toHaveLength(1);
      expect(firm.starts[0]).toMatchObject({
        client: { first_name: 'Mina', last_name: 'Example', phone: '671-555-0123', mailing_address: '12 Sample Street, Hagåtña' },
        tax_return: { tax_year: 2026, form_type: '1040', due_on: '2027-04-15', base_fee_cents: 17500, assigned_to_id: null, tax_workflow_stage_id: 2 },
        requests: [{ label: 'W-2', category: 'w2' }, { label: 'Photo ID', category: 'id' }],
      });
    });

    test('a name we already have is shown before anyone is added twice', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page, '/tax/returns?new=return');
      await typePerson(form(page), 'Rosa', 'Demo');
      await form(page).getByLabel('Our fee (optional)').fill('200');
      await form(page).getByRole('button', { name: 'Add Rosa and start' }).click();
      const known = form(page).getByRole('list', { name: 'Clients we have' });
      await expect(known.getByRole('listitem')).toHaveCount(2);
      await expect(known.getByText('Demo Bakery · 671-555-0199')).toBeVisible();
      await expect(known).toBeInViewport();
      await expect(form(page).getByText('We already have a Rosa Demo. Nothing was saved yet.')).toBeVisible();
      expect(firm.returns).toHaveLength(0);
      await check(page, 'same-name');

      await known.getByRole('listitem').filter({ hasText: '671-555-0100' }).getByRole('button', { name: 'Use this client' }).click();
      await expect(form(page).getByLabel('Our fee (optional)')).toHaveValue('200');
      await form(page).getByRole('button', { name: 'Start the return' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/71$/);
      expect(firm.starts[1].tax_client_id).toBe(5);
      expect(firm.clients).toHaveLength(2);
    });

    test('a different person with the same name is added once staff say so', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page, '/tax/returns?new=return');
      await typePerson(form(page), 'Rosa', 'Demo');
      await form(page).getByRole('button', { name: 'Add Rosa and start' }).click();
      await form(page).getByRole('button', { name: 'It’s someone else. Add another Rosa Demo' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/71$/);
      expect(firm.starts[1].confirmed_client_ids).toEqual([5, 6]);
      expect(firm.clients).toHaveLength(3);
    });

    test('long names, businesses and papers stay inside the form', async ({ page }) => {
      const firm = new Firm();
      const first = 'Maximiliana-Alexandrina-Wilhelmina';
      const last = 'Featherstonehaugh-Cholmondeley-Marjoribanks';
      firm.clients.push(client(7, `${first} ${last}`, { business_name: 'Supercalifragilistic Import Export and General Merchandise Company', phone: '671-555-0177' }));
      await firm.open(page, '/tax/returns?new=return');
      await typePerson(form(page), first, last);
      await form(page).getByLabel('Another paper (optional)').fill('Every-single-bank-statement-from-every-account-you-have-used-since-January');
      await form(page).getByRole('button', { name: 'Add paper' }).click();
      await form(page).getByRole('button', { name: /^Add Maximiliana/ }).click();
      await expect(form(page).getByRole('list', { name: 'Clients we have' })).toBeVisible();
      await check(page, 'long-names');
    });

    test('a client we have is found by phone, and a business picks its form', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page, '/tax/returns?new=return');
      await form(page).getByRole('radio', { name: 'A client we have' }).click();
      await form(page).getByLabel('Client', { exact: true }).fill('555 0199');
      const results = form(page).getByRole('list', { name: 'Matching clients' });
      await expect(results.getByRole('listitem')).toHaveCount(1);
      await check(page, 'find-by-phone');
      await results.getByRole('button', { name: /Demo Bakery/ }).click();
      await form(page).getByLabel('Form', { exact: true }).selectOption('GRT');
      await expect(form(page).getByLabel('Due date')).toHaveValue('');
      await form(page).getByRole('button', { name: 'Start the return' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/71$/);
      expect(firm.starts[0]).toMatchObject({ tax_client_id: 6, tax_return: { form_type: 'GRT', return_type: 'business', jurisdiction: 'guam' } });
    });

    test('the client is already chosen from their page', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page, '/tax/clients/5');
      await page.getByRole('link', { name: 'New return' }).first().click();
      await expect(form(page).getByText('Rosa Demo')).toBeVisible();
      await check(page, 'from-client-page');
      await form(page).getByRole('button', { name: 'Start the return' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/71$/);
      expect(firm.starts[0].tax_client_id).toBe(5);
    });

    test('a refused or lost save keeps what was typed and goes to the problem', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page, '/tax/returns?new=return');
      await form(page).getByLabel('First name').fill('Mina');
      await form(page).getByLabel('Our fee (optional)').fill('175');
      const save = form(page).getByRole('button', { name: 'Add Mina and start' });
      await save.click();
      await expect(form(page).getByLabel('Last name')).toBeFocused();
      expect(firm.starts).toHaveLength(0);
      await form(page).getByLabel('Last name').fill('Example');

      firm.refuseNext = { status: 422, body: { error: 'Validation failed', code: 'tax_return_duplicate', errors: ['Tax year already has a return of this type'] } };
      await save.click();
      await expect(form(page).getByText(/Mina Example already has a 2026 individual return on Form 1040/)).toBeInViewport();
      await expect(form(page).getByLabel('Form', { exact: true })).toBeFocused();
      await check(page, 'refused');

      firm.refuseNext = 'offline';
      await save.click();
      await expect(form(page).getByText('We couldn’t tell whether that saved. Try again: it won’t be added twice.')).toBeInViewport();
      for (const [label, text] of [['First name', 'Mina'], ['Last name', 'Example'], ['Our fee (optional)', '175']]) {
        await expect(form(page).getByLabel(label)).toHaveValue(text);
      }
      await save.click();
      await expect(page).toHaveURL(/\/tax\/returns\/71$/);
      expect(new Set(firm.starts.map((start) => start.request_key)).size).toBe(1);
    });
  });
}

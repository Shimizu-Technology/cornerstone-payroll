import { expect, test, type Locator, type Page, type Route } from '@playwright/test';

// Tax Home (Tax slice 9): find whoever is on the phone, one line of counts that
// open their own lists, what to open next, today's tasks, who's in, and pages
// that stay current without moving under anyone. The mock works the counts,
// lists and order out like the server does. Every person, business and number
// here is made up.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;
const EVIDENCE = process.env.E2E_EVIDENCE_DIR;
const TODAY = '2027-01-04';
const ME = 3;
const PEOPLE = [{ id: ME, name: 'Joel Ada', tax_role: 'employee' }, { id: 4, name: 'Tina Flores', tax_role: 'admin' }];
const LONG_NAME = 'Maria Concepcion Guadalupe Villagomez-Quitugua de los Santos and Family';

const stage = (id: number, name: string, key: string, color: string, extra: object = {}) => ({
  id, name, slug: key, description: null, color, position: id * 10, notify_client: false, is_active: true, requires_review_before_entry: false,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: key, ...extra,
});
const STAGES = [
  stage(1, 'Intake Received', 'intake_received', '#6B7280'), stage(2, 'Documents Pending', 'documents_pending', '#F59E0B'),
  stage(3, 'In Preparation', 'in_preparation', '#3B82F6'), stage(4, 'In Review', 'in_review', '#8B5CF6'), stage(5, 'Ready to Sign', 'ready_to_sign', '#10B981'),
  stage(6, 'Filing', 'filing', '#06B6D4'), stage(7, 'Ready for Pickup', 'ready_for_pickup', '#22C55E', { portal_action_kind: 'ready_for_pickup' }),
  stage(8, 'Complete', 'complete', '#64748B', { is_terminal: true }),
];
const KINDS: Record<number, string> = { 5: 'sign', 6: 'file', 7: 'pickup' };

interface Row {
  id: number; client: number; tax_year: number; letter?: string; due_on: string | null; stage_id: number; person: number | null; reviewer: number | null;
  owes: number; paper: boolean; step: string; detail: string;
}
interface Client { id: number; first_name: string | null; last_name: string | null; business_name: string | null; phone: string | null }

const CLIENTS: Client[] = [
  { id: 1, first_name: 'Joseph', last_name: 'Cruz', business_name: null, phone: '671-555-0188' },
  { id: 2, first_name: null, last_name: null, business_name: 'Harbor Kitchen LLC', phone: '671-555-0121' },
  { id: 3, first_name: 'Mina', last_name: 'Toves', business_name: null, phone: '671-555-0142' },
  { id: 4, first_name: LONG_NAME, last_name: null, business_name: null, phone: '671-555-0160' },
  { id: 5, first_name: 'Ray', last_name: 'Salas', business_name: null, phone: null },
];
const nameOf = (client: Client) => client.business_name ?? (client.last_name ? `${client.last_name}, ${client.first_name}` : String(client.first_name));
const row = (id: number, client: number, stageId: number, step: string, extra: Partial<Row> = {}): Row => ({
  id, client, tax_year: 2026, due_on: '2027-04-15', stage_id: stageId, person: ME, reviewer: null, owes: 0, paper: false, step, detail: '', ...extra,
});
const firstReturns = (): Row[] => [
  row(11, 2, 1, 'Answer the letter', { letter: 'CP2000', due_on: '2027-01-08', detail: 'Answer by Jan 8. You have it.' }),
  row(12, 1, 3, 'Prepare the return', { tax_year: 2025, due_on: '2026-10-15', detail: 'You have it. It needs a review when it’s done.' }),
  row(13, 3, 4, 'Ready for your review', { person: 4, reviewer: ME, detail: 'Prepared by Tina Flores. Approve it, or send it back with a note.' }),
  row(14, 4, 3, 'Prepare the return', { due_on: '2027-02-01', detail: 'You have it. It needs a review when it’s done.' }),
  row(15, 5, 2, 'Papers are all in, start it', { due_on: '2027-01-09', detail: 'Everything we asked for is in. You have it.' }),
  row(16, 3, 5, 'Mina needs to sign', { person: 4, tax_year: 2024 }), row(17, 5, 6, 'File it, then record it here', { person: 4, tax_year: 2024, owes: 17500 }),
  row(18, 1, 7, 'Give Joseph the papers', { person: null, tax_year: 2024 }), row(19, 5, 8, 'Finished', { tax_year: 2023, due_on: '2024-04-15' }),
];

const isOpen = (item: Row) => item.stage_id !== 8;
const isLate = (item: Row) => isOpen(item) && item.stage_id < 7 && item.due_on !== null && item.due_on < TODAY;
const toReview = (item: Row) => item.stage_id === 4 && item.reviewer === ME;
const within7 = (item: Row) => isOpen(item) && !isLate(item) && item.due_on !== null && item.due_on <= '2027-01-11';

class Firm {
  rows = firstReturns();
  clients = CLIENTS.map((client) => ({ ...client }));
  tasks = [
    { id: 50, title: 'Call DRT about Harbor Kitchen', status: 'not_started', done: false, tax_client_id: 2, due_on: null as string | null },
    { id: 51, title: 'Scan the Cruz W-2s', status: 'not_started', done: false, tax_client_id: null as number | null, due_on: '2027-01-02' as string | null },
  ];
  clock: 'on' | 'off' | 'refused' = 'on';
  down = false;
  reads: string[] = [];
  /** Everything typed in a search that reached the server. */
  searched: string[] = [];
  starts: Record<string, unknown>[] = [];

  async open(page: Page, path = '/tax'): Promise<void> {
    await page.route('**/api/v1/**', (route) => this.answer(route));
    await page.goto(path);
  }

  payload(item: Row) {
    const client = this.clients.find((entry) => entry.id === item.client) as Client;
    const person = (id: number | null) => PEOPLE.find((entry) => entry.id === id) ?? null;
    return {
      id: item.id, tax_client_id: item.client, client_display_name: nameOf(client), tax_year: item.tax_year, return_type: item.letter ? 'notice' : 'individual',
      form_type: item.letter ? 'Proposed changes' : '1040', agency_name: item.letter ? 'IRS' : null, notice_number: item.letter ?? null, jurisdiction: 'both', due_on: item.due_on, late: isLate(item),
      stage: STAGES.find((entry) => entry.id === item.stage_id), assigned_to: person(item.person), reviewed_by: person(item.reviewer), filed_at: null,
      signature_status: 'not_needed', payment_status: item.owes ? 'unpaid' : 'not_set', balance_due_cents: item.owes,
      next_step: { key: item.letter ? 'letter' : 'example', waiting_on: 'us', text: item.step, detail: item.detail || null },
    };
  }

  private home(skip: number[]) {
    const group = (item: Row) => (item.letter && within7(item) ? 0 : item.paper ? 1 : isLate(item) ? 2 : toReview(item) ? 3 : 4);
    const mine = this.rows.filter((item) => isOpen(item) && (item.person === ME || toReview(item)))
      .sort((a, b) => group(a) - group(b) || (a.due_on ?? '9999').localeCompare(b.due_on ?? '9999'));
    const count = (test: (item: Row) => boolean) => this.rows.filter(test).length;
    return {
      today: TODAY,
      counts: {
        total: this.rows.length, open: count(isOpen), late: count(isLate), mine: count((item) => isOpen(item) && item.person === ME), waiting_for_my_review: count(toReview),
        due_soon: count(within7), nobody: count((item) => isOpen(item) && item.person === null), unpaid: count((item) => item.owes > 0),
      },
      stages: this.rows.length === 0 ? [] : STAGES.filter((entry) => KINDS[entry.id])
        .map((entry) => ({ stage_id: entry.id, name: entry.name, kind: KINDS[entry.id], count: count((item) => item.stage_id === entry.id) })),
      next_up: {
        total: mine.length, skipped: mine.filter((item) => skip.includes(item.id)).length,
        items: mine.filter((item) => !skip.includes(item.id)).slice(0, 4).map((item) => ({ reason: 'own', new_paper: item.paper, return: this.payload(item) })),
      },
      tasks: this.tasks,
    };
  }

  private async answer(route: Route): Promise<void> {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const params = url.searchParams;
    if (params.has('q')) this.searched.push(params.get('q') as string);
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/auth/me') {
      return json({
        user: { id: ME, email: 'joel@example.test', name: 'Joel Ada', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm', company_id: 7,
          company_name: 'Example Firm Office', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {} },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Firm Office', organization_id: 1, active: true, pay_frequency: 'biweekly', timekeeping_practice_company: true, phone_clock_on: this.clock !== 'off' }],
        current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Example Firm', demo: false, user_id: ME, grant_id: 4, tax_role: 'employee' });
    if (path === '/tax_practice/staff_members') return json({ staff_members: PEOPLE });
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: STAGES });
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/portal_share_requests') return json({ share_requests: [], can_invite: false });
    if (path === '/admin/timekeeping_today/whos_working') {
      this.reads.push('who');
      if (this.clock === 'refused') return json({ error: 'Forbidden' }, 403);
      return json({
        company_id: 7, timezone: 'Pacific/Guam', as_of: '2027-01-04T00:00:00Z', work_date: TODAY, whole_team: true, scheduled_not_clocked_in: [], summary: {},
        working: [
          { employee_id: 1, full_name: 'Joel Ada', shift_id: 'a', status: 'working', clocked_in_at: '2027-01-03T22:02:00Z', elapsed_seconds: 7000, view_only: true, work_category_name: null },
          { employee_id: 2, full_name: 'Tina Flores', shift_id: 'b', status: 'on_break', clocked_in_at: '2027-01-03T21:58:00Z', elapsed_seconds: 7200, view_only: true, work_category_name: null },
        ],
      });
    }
    if (path === '/tax_practice/home') {
      this.reads.push(params.get('refresh') ? 'home again' : 'home');
      if (this.down) return json({ error: 'Down' }, 503);
      return json(this.home((params.get('skip') ?? '').split(',').filter(Boolean).map(Number)));
    }
    if (path === '/tax_practice/clients') {
      const words = (params.get('q') ?? '').toLowerCase().replace(/,/g, ' ').split(/\s+/).filter(Boolean);
      const digits = words.join('').replace(/\D/g, '');
      const found = this.clients.filter((client) => words.every((word) => nameOf(client).toLowerCase().includes(word)) || (digits && client.phone?.replace(/\D/g, '').includes(digits)));
      return json({
        clients: found.map((client) => {
          const open = this.rows.filter((item) => item.client === client.id && isOpen(item)).sort((a, b) => (a.due_on ?? '').localeCompare(b.due_on ?? ''));
          return { ...client, display_name: nameOf(client), client_type: client.business_name ? 'business' : 'individual', archived: false, internal: false,
            latest_return: null, open_return: open[0] ? this.payload(open[0]) : null, open_return_count: open.length };
        }), meta: { page: 1, per_page: 5, total: found.length },
      });
    }
    if (path === '/tax_practice/returns/start') {
      this.starts.push(request.postDataJSON() as Record<string, unknown>);
      return json({ return: this.payload(this.rows[0]), client: null, document_requests: [], client_email: null, repeated: false }, 201);
    }
    if (path === '/tax_practice/returns') {
      this.reads.push(params.get('refresh') ? 'list again' : 'list');
      if (this.down) return json({ error: 'Down' }, 503);
      const q = (params.get('q') ?? '').toLowerCase();
      const state = params.get('state') ?? 'all';
      const items = this.rows.filter((item) => (state === 'all' || (state === 'open') === isOpen(item))
        && (!q || item.letter?.toLowerCase().includes(q) || this.payload(item).client_display_name.toLowerCase().includes(q))
        && (params.get('due') !== 'late' || isLate(item)) && (params.get('due') !== 'week' || within7(item)) && (params.get('review') !== 'me' || toReview(item))
        && (params.get('balance') !== 'unpaid' || item.owes > 0) && (params.get('assigned_to_id') !== 'none' || item.person === null)
        && (params.get('assigned_to_id') !== String(ME) || item.person === ME)
        && (!params.get('tax_workflow_stage_id') || item.stage_id === Number(params.get('tax_workflow_stage_id'))))
        .sort((a, b) => Number(isLate(b)) - Number(isLate(a)) || (a.due_on ?? '9999').localeCompare(b.due_on ?? '9999') || a.id - b.id);
      return json({ returns: items.slice(0, Number(params.get('per_page') ?? 50)).map((item) => this.payload(item)), meta: { page: 1, per_page: 50, total: items.length } });
    }
    const task = this.tasks.find((entry) => path === `/tax_practice/daily_tasks/${entry.id}`);
    if (task && request.method() === 'PATCH') {
      const { status } = (request.postDataJSON() as { daily_task: { status: string } }).daily_task;
      Object.assign(task, { status, done: status === 'completed' });
      return json({ daily_task: task });
    }
    if (path === '/tax_practice/letters') {
      return json({ letters: [], counts: { to_answer: 0, mine: 0, answered: 0 }, meta: { today: TODAY, after: null, can_open_payroll: false, can_log_payroll: false } });
    }
    const one = /^\/tax_practice\/clients\/(\d+)$/.exec(path);
    const client = one && this.clients.find((entry) => entry.id === Number(one[1]));
    if (client) return json({ client: { ...client, display_name: nameOf(client), client_type: 'individual', archived: false, contacts: [], dependents: [], service_types: [] } });
    return json({ error: 'Not mocked', code: 'not_mocked' }, 404);
  }
}

/** A minute passes on the page's own clock. */
async function aMinute(page: Page, ms = 61_000): Promise<void> {
  await page.clock.runFor(ms);
}

for (const { name, width, height } of VIEWPORTS) {
  const phone = name === 'phone';
  test.describe(`Tax Home at ${width}px`, () => {
    test.use({ viewport: { width, height }, hasTouch: phone, isMobile: phone });

    const box = (page: Page) => page.getByRole('combobox', { name: 'Who are you helping?' });
    const line = (page: Page) => page.getByRole('group', { name: 'Jump to returns' });
    const next = (page: Page) => page.getByRole('region', { name: 'Your next one' });
    const rows = (page: Page) => (phone ? page.getByRole('list', { name: 'Returns' }).getByRole('listitem') : page.getByRole('table', { name: 'Returns' }).locator('tbody tr'));
    async function check(page: Page, picture?: string, show?: Locator): Promise<void> {
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBe(0);
      if (!EVIDENCE || !picture) return;
      await show?.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${EVIDENCE}/${picture}-${width}.png`, animations: 'disabled' });
    }

    test('finds a caller by phone with the keyboard, in one tap and one box', async ({ page }) => {
      await new Firm().open(page);
      await expect(next(page)).toBeVisible();
      await box(page).click();
      await page.keyboard.type('0142');
      const found = page.getByRole('option');
      await expect(found).toHaveCount(1);
      await expect(found).toContainText('Toves, Mina 671-555-0142');
      await expect(found).toContainText('In Review');
      await expect(found).toContainText('2026 1040: Ready for your review (and 1 more open)');
      await check(page, 'after-find-by-phone');
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/tax\/clients\/3$/);
    });

    test('finds someone by name in any order, moves with the arrows, and finds a letter by its number', async ({ page }) => {
      await new Firm().open(page);
      await box(page).focus();
      await page.keyboard.type('cruz joseph');
      await expect(page.getByRole('option')).toHaveCount(1);
      await page.keyboard.press('ControlOrMeta+A');
      await page.keyboard.type('sa');
      await expect(page.getByRole('option')).toHaveCount(2);
      await page.keyboard.press('ArrowDown');
      await expect(page.getByRole('option').nth(1)).toHaveAttribute('aria-selected', 'true');
      await check(page, 'after-find-long-name');
      await page.keyboard.press('Escape');
      await expect(box(page)).toHaveValue('');
      await page.keyboard.type('CP2000');
      await expect(page.getByRole('option')).toContainText('Harbor Kitchen LLC Letter CP2000 · IRS · Proposed changes');
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/tax\/returns\/11$/);
    });

    test('adds someone new from a search that found nobody', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page);
      await box(page).fill('rosa quan');
      await expect(page.getByText('Nobody matches “rosa quan”. Try the last name, or the end of their phone number.')).toBeVisible();
      await check(page, 'after-nobody');
      await page.getByRole('button', { name: 'Add “rosa quan” as someone new' }).click();
      const form = page.getByRole('dialog', { name: 'New return' });
      await expect(form.getByLabel('First name')).toHaveValue('Rosa');
      await expect(form.getByLabel('Last name')).toHaveValue('Quan');
      await check(page, 'after-someone-new');
      await form.getByRole('button', { name: 'Add Rosa and start' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/11$/);
      expect(firm.starts).toHaveLength(1);
      expect(firm.starts[0]).toMatchObject({ client: { first_name: 'Rosa', last_name: 'Quan' }, tax_return: { assigned_to_id: null } });
    });

    test('never sends or keeps a tax number typed in the search', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page);
      for (const typed of ['Mina 123-45-6789', '12-3456789', '123456789']) {
        await box(page).fill(typed);
        await expect(page.getByText('You can’t search by tax number. Use a name, phone or letter number.')).toBeVisible();
        await box(page).press('Enter');
        await expect(page.getByRole('button', { name: /as someone new/ })).toHaveCount(0);
      }
      await check(page, 'after-tax-number');
      expect(firm.searched).toEqual([]);
      await expect(page).toHaveURL(/\/tax$/);
      expect(await page.evaluate(() => JSON.stringify({ ...sessionStorage, ...localStorage }))).not.toMatch(/6789/);
      for (const typed of ['671-555-0142', 'CP2000', 'DRT-2026-0012345']) {
        await box(page).fill(typed);
        await expect.poll(() => firm.searched).toContain(typed);
      }
    });

    test('logs a letter from “A letter came in”, then stays on Home and says what was saved', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page);
      await expect(next(page)).toBeVisible();
      await page.getByRole('button', { name: 'A letter came in' }).click();
      const form = page.getByRole('dialog', { name: 'Log a letter' });
      await form.getByRole('searchbox', { name: 'Client' }).fill('harbor');
      await form.getByRole('button', { name: /Harbor Kitchen LLC/ }).click();
      await form.getByLabel('Letter number').fill('CP2000');
      await form.getByRole('textbox', { name: 'What the letter is about' }).fill('Proposed changes');
      await form.getByLabel('Who sent it').selectOption({ label: 'Guam DRT' });
      await form.getByLabel('Answer by').fill('2027-01-08');
      const before = firm.reads.filter((read) => read === 'home').length;
      await form.getByRole('button', { name: 'Log the letter' }).click();
      await expect(page.getByText('Letter saved for Harbor Kitchen LLC: Proposed changes.')).toBeVisible();
      await expect(form).toHaveCount(0);
      expect(firm.starts).toHaveLength(1);
      expect(firm.starts[0]).toMatchObject({ tax_client_id: 2, letter: { agency: 'guam_drt', subject: 'Proposed changes' } });
      await expect.poll(() => firm.reads.filter((read) => read === 'home').length).toBe(before + 1);
      await expect(page).toHaveURL(/\/tax$/);
      await check(page, 'after-letter-saved');
    });

    test('no Tax list searches for a tax number either', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page);
      for (const [path, label] of [['returns', 'Search returns'], ['clients', 'Search clients'], ['letters', 'Search letters']]) {
        await page.goto(`/tax/${path}`);
        const search = page.getByRole('searchbox', { name: label });
        const sent: string[] = [];
        page.on('request', (request) => { sent.push(decodeURIComponent(request.url())); });
        await search.fill('Mina 123-45-6789');
        const why = page.getByText('You can’t search by tax number. Use a name, phone or letter number.');
        await expect(why).toBeVisible();
        await check(page, `after-tax-number-${path}`);
        await search.fill('Mina');
        await expect(why).toBeHidden();
        await expect.poll(() => sent.some((url) => url.includes('q=Mina'))).toBe(true);
        expect(sent.join(' ')).not.toMatch(/6789/);
      }
    });

    test('every count opens a list of exactly that many', async ({ page }) => {
      await new Firm().open(page);
      await expect(next(page)).toBeVisible();
      const labels = await line(page).getByRole('link').allInnerTexts();
      expect(labels.map((text) => text.replace(/\s+/g, ' '))).toEqual([
        'Late 1', 'Waiting for my review 1', 'Mine 4', 'Ready to sign 1', 'To file 1', 'Ready for pickup 1',
      ]);
      const heights = await line(page).getByRole('link').evaluateAll((links) => links.map((link) => ({ top: link.getBoundingClientRect().top, height: link.getBoundingClientRect().height })));
      expect(new Set(heights.map(({ top }) => top)).size).toBe(1);
      if (phone) heights.forEach(({ height: tall }) => expect(tall).toBeGreaterThanOrEqual(44));
      await check(page, 'after-home');
      const small = page.getByRole('list', { name: 'More returns to look at' });
      const links = [...await line(page).getByRole('link').all(), ...await small.getByRole('link').all()];
      for (let index = 0; index < links.length; index += 1) {
        const link = index < labels.length ? line(page).getByRole('link').nth(index) : small.getByRole('link').nth(index - labels.length);
        const count = Number((await link.innerText()).match(/\d+(?=$|\s(due|nobody|with))/)?.[0]);
        await link.click();
        await expect(rows(page)).toHaveCount(count);
        await page.goBack();
        await expect(next(page)).toBeVisible();
      }
    });

    test('skips one for now, opens the one after it, and brings it back', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page);
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText('Harbor Kitchen LLC');
      await expect(next(page)).toContainText('5 things to do');
      await expect(next(page)).toContainText('Letter CP2000 · IRS · Proposed changes');
      await next(page).getByRole('button', { name: 'Skip for now' }).click();
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText('Cruz, Joseph');
      await expect(next(page)).toContainText('Late, was due Oct 15, 2026');
      await expect(next(page)).toContainText('1 skipped.');
      await check(page, 'after-skipped', next(page));
      await next(page).getByRole('link', { name: 'Open it' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/12$/);
      await page.goBack();
      // Still skipped in this visit, until asked for.
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText('Cruz, Joseph');
      await next(page).getByRole('button', { name: 'Show it again' }).click();
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText('Harbor Kitchen LLC');
    });

    test('ticks off a task where it is', async ({ page }) => {
      const firm = new Firm();
      await firm.open(page);
      const tasks = page.getByRole('region', { name: 'Today’s tasks' });
      const task = tasks.getByRole('checkbox', { name: 'Call DRT about Harbor Kitchen' });
      await task.check();
      await expect.poll(() => firm.tasks[0].status).toBe('completed');
      await expect(task).toBeChecked();
      await expect(tasks.getByRole('link', { name: 'Open client for Call DRT about Harbor Kitchen' })).toHaveAttribute('href', '/tax/clients/2');
      await expect(tasks.getByRole('link', { name: 'Everyone’s' })).toHaveAttribute('href', '/tax/daily-tasks');
      await task.uncheck();
      await expect.poll(() => firm.tasks[0].status).toBe('not_started');
      const whosIn = page.getByRole('region', { name: 'Who’s in' });
      await expect(whosIn).toContainText('Joel AdaSince 8:02 AM');
      await expect(whosIn).toContainText('Tina FloresOn a break');
      await check(page, 'after-tasks', whosIn);
    });

    test('leaves Who’s in out when the clock is off, and when Payroll refuses', async ({ page }) => {
      const firm = new Firm();
      firm.clock = 'refused';
      await firm.open(page);
      await expect(page.getByRole('region', { name: 'Today’s tasks' })).toBeVisible();
      await expect.poll(() => firm.reads).toContain('who');
      await expect(page.getByText('Who’s in')).toHaveCount(0);
      firm.clock = 'off';
      firm.reads = [];
      await page.reload();
      await expect(page.getByRole('region', { name: 'Today’s tasks' })).toBeVisible();
      expect(firm.reads).not.toContain('who');
    });

    test('shows somebody else’s change by itself, and keeps what’s being typed', async ({ page }) => {
      await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
      const firm = new Firm();
      await firm.open(page);
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText('Harbor Kitchen LLC');
      await box(page).fill('zz');
      firm.rows = firm.rows.filter((item) => item.id !== 11);
      firm.rows[2].paper = true;
      await aMinute(page);
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText(LONG_NAME);
      await expect(next(page).getByText('New paper').first()).toBeVisible();
      await expect(box(page)).toBeFocused();
      await expect(box(page)).toHaveValue('zz');
      expect(firm.reads.filter((read) => read === 'home again')).toHaveLength(1);
      await check(page, 'after-new-paper', next(page));
    });

    test('shows a tick straight away while the tasks are being held', async ({ page }) => {
      await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
      const firm = new Firm();
      await firm.open(page);
      const tasks = page.getByRole('region', { name: 'Today’s tasks' });
      const task = tasks.getByRole('checkbox', { name: 'Call DRT about Harbor Kitchen' });
      await task.focus();
      firm.tasks.push({ id: 52, title: 'Somebody just added this', status: 'not_started', done: false, tax_client_id: null, due_on: null });
      await aMinute(page);
      await expect(tasks.getByText('Your tasks changed.')).toBeVisible();
      await page.keyboard.press('Space');
      await expect(task).toBeChecked();
      await expect(tasks.getByText('Your tasks changed.')).toBeVisible();
      await expect.poll(() => firm.tasks[0].status).toBe('completed');
      await tasks.getByRole('button', { name: 'Show the latest' }).click();
      await expect(tasks.getByRole('checkbox', { name: 'Somebody just added this' })).toBeVisible();
      await expect(task).toBeChecked();
    });

    test('reads Home every minute and Who’s in beside it every third time', async ({ page }) => {
      await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
      const firm = new Firm();
      await firm.open(page);
      await expect(page.getByRole('region', { name: 'Who’s in' })).toBeVisible();
      firm.reads = [];
      for (let minute = 1; minute <= 3; minute += 1) {
        await aMinute(page);
        await expect.poll(() => firm.reads.filter((read) => read === 'home again').length).toBe(minute);
        await expect.poll(() => firm.reads.filter((read) => read === 'who').length).toBe(minute === 3 ? 1 : 0);
      }
    });

    test('says it may be out of date when a refresh fails, and recovers', async ({ page }) => {
      await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
      const firm = new Firm();
      await firm.open(page);
      await expect(next(page)).toBeVisible();
      firm.down = true;
      await aMinute(page);
      await expect(page.getByText(/it may be out of date/)).toBeVisible();
      await expect(next(page).getByRole('heading', { level: 3 })).toHaveText('Harbor Kitchen LLC');
      await check(page, 'after-out-of-date');
      firm.down = false;
      await page.getByRole('button', { name: 'Check now' }).click();
      await expect(page.getByText(/it may be out of date/)).toHaveCount(0);
    });

    test('an empty firm on its first day says what to do', async ({ page }) => {
      const firm = new Firm();
      Object.assign(firm, { rows: [], clients: [], tasks: [], clock: 'off' });
      await firm.open(page);
      await expect(page.getByText('No returns yet. Look for a client above, or choose Someone new to start the first one.')).toBeVisible();
      await expect(page.getByText('No tasks for you today.')).toBeVisible();
      await expect(line(page).getByRole('link')).toHaveCount(2);
      await check(page, 'after-first-day');
    });

    test.describe('the Returns list stays current', () => {
      /** Enough returns to scroll, all due after today. */
      function many(firm: Firm): void {
        firm.rows = Array.from({ length: 40 }, (_, index) => row(100 + index, 1 + (index % 5), 3, `Step ${index}`, { due_on: '2027-03-01', tax_year: 2000 + (index % 25) }));
      }
      const at = (page: Page, id: number) => page.locator(`[data-return-row="${id}"]`).filter({ visible: true });

      test('a change by someone else appears with the page at the same place', async ({ page }) => {
        await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
        const firm = new Firm();
        many(firm);
        await firm.open(page, '/tax/returns');
        await expect(rows(page)).toHaveCount(40);
        await at(page, 120).evaluate((element) => element.scrollIntoView({ block: 'center' }));
        const before = (await at(page, 120).boundingBox())?.y ?? 0;
        // Five new returns land above it, and its own stage moves.
        firm.rows.push(...Array.from({ length: 5 }, (_, index) => row(200 + index, 1, 3, 'Brand new', { due_on: '2027-02-01' })));
        Object.assign(firm.rows.find((item) => item.id === 120) as Row, { stage_id: 4, step: 'With Tina for review' });
        await aMinute(page, 80_000);
        await expect(rows(page)).toHaveCount(45);
        await expect(at(page, 120)).toContainText('With Tina for review');
        expect(Math.abs(((await at(page, 120).boundingBox())?.y ?? 0) - before)).toBeLessThanOrEqual(1);
        expect(firm.reads.filter((read) => read === 'list again')).toHaveLength(1);
      });

      test('nothing moves under a picker in use; the new order waits until it’s asked for', async ({ page }) => {
        await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
        const firm = new Firm();
        many(firm);
        await firm.open(page, '/tax/returns');
        const picker = at(page, 102).getByRole('combobox').first();
        await picker.focus();
        const before = (await picker.boundingBox())?.y ?? 0;
        firm.rows.push(row(200, 1, 3, 'Brand new', { due_on: '2027-02-01' }));
        Object.assign(firm.rows.find((item) => item.id === 103) as Row, { step: 'Somebody changed this' });
        Object.assign(firm.rows.find((item) => item.id === 102) as Row, { stage_id: 4 });
        await aMinute(page);
        await expect(at(page, 103)).toContainText('Somebody changed this');
        await expect(rows(page)).toHaveCount(40);
        await expect(picker).toBeFocused();
        await expect(picker).toHaveValue('3');
        expect((await picker.boundingBox())?.y).toBe(before);
        await expect(page.getByText('The list changed while you were using it.')).toBeVisible();
        await check(page, 'after-list-changed');
        await page.getByRole('button', { name: 'Show the latest' }).click();
        await expect(rows(page)).toHaveCount(41);
        await expect(picker).toHaveValue('4');
        await expect(page.getByText('The list changed while you were using it.')).toHaveCount(0);
      });

      test('selected returns that leave the list are unselected when the new one shows', async ({ page }) => {
        await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
        const firm = new Firm();
        many(firm);
        await firm.open(page, '/tax/returns');
        await at(page, 101).getByRole('checkbox').check();
        await at(page, 102).getByRole('checkbox').check();
        firm.rows = firm.rows.filter((item) => item.id !== 101);
        await aMinute(page);
        await expect(page.getByText('Selected 2 of 40')).toBeVisible();
        await page.getByRole('button', { name: 'Show the latest' }).click();
        await expect(page.getByText('Selected 1 of 39')).toBeVisible();
        await expect(page.getByText('A return you’d selected left this page, so it isn’t selected now.')).toBeVisible();
        await expect(at(page, 102).getByRole('checkbox')).toBeChecked();
        await check(page, 'after-list-unselected');
      });

      test('a failed refresh keeps the list and says it may be out of date', async ({ page }) => {
        await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
        const firm = new Firm();
        await firm.open(page, '/tax/returns');
        await expect(rows(page)).toHaveCount(8);
        firm.down = true;
        await aMinute(page);
        await expect(page.getByText(/this list may be out of date/)).toBeVisible();
        await expect(rows(page)).toHaveCount(8);
        await check(page, 'after-list-out-of-date');
      });
    });
  });
}

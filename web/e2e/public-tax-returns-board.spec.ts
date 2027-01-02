import { expect, test, type Page } from '@playwright/test';

// Returns as a Board (p2.86b): one lane for each of the firm's open stages,
// with the List's own filters and status picker. The mock below filters,
// counts, ranks and sends each lane's first 20 like the server does. Every
// person, business and number here is made up.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;

const TODAY = '2027-01-04';
const PER_LANE = 20;
const ME = 3;
const PEOPLE = [
  { id: ME, name: 'Joel Ada', tax_role: 'employee' }, { id: 4, name: 'Tina Flores', tax_role: 'admin' },
  { id: 5, name: 'Ray Santos', tax_role: 'employee' },
];
const stage = (id: number, name: string, key: string, color: string, extra: object = {}) => ({
  id, name, slug: key, description: null, color, position: id * 10, notify_client: false, is_active: true, requires_review_before_entry: false,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: key as string | null, ...extra,
});
type Stage = ReturnType<typeof stage>;
const firmStages = (): Stage[] => [
  stage(1, 'Intake Received', 'intake_received', '#6B7280'), stage(2, 'Documents Pending', 'documents_pending', '#F59E0B', { notify_client: true }),
  stage(3, 'In Preparation', 'in_preparation', '#3B82F6'), stage(4, 'In Review', 'in_review', '#8B5CF6'),
  stage(5, 'Ready to Sign', 'ready_to_sign', '#10B981'),
  stage(6, 'Filing', 'filing', '#06B6D4', { requires_review_before_entry: true }),
  stage(7, 'Ready for Pickup', 'ready_for_pickup', '#22C55E', { portal_action_kind: 'ready_for_pickup' }),
  stage(8, 'Complete', 'complete', '#64748B', { is_terminal: true }),
];

interface Row {
  id: number; name: string; year: number; form: string; due: string | null; stage: number | null; person: number | null; reviewer: number | null;
  owes: number; step: string; paper: boolean; days: number | null;
}
const row = (id: number, name: string, stageId: number | null, step: string, extra: Partial<Row> = {}): Row => ({
  id, name, year: 2026, form: name.endsWith('LLC') ? '1120S' : '1040', due: '2027-04-15', stage: stageId, person: ME, reviewer: null, owes: 0, step, paper: false, days: 8, ...extra,
});
const LONG_NAME = 'Maria Concepcion Guadalupe Villagomez-Quitugua de los Santos and Family';
const firstReturns = (): Row[] => [
  row(1, 'Bea Naputi', 2, 'Waiting for W-2', { year: 2025, due: '2026-04-15', person: 4 }),
  row(2, 'Joseph Cruz', 3, 'Prepare the return', { year: 2025, due: '2026-10-15' }),
  row(4, 'Mina Toves', 7, 'Ready for pickup. Mina owes $250', { year: 2025, owes: 25000 }),
  row(5, 'Guerrero Trading LLC', 2, 'Papers are all in, start it', { person: null, due: '2027-01-15' }),
  row(6, LONG_NAME, 2, 'Waiting for W-2, 1099-INT, 1099-NEC, Photo ID', { person: 5, due: '2027-01-20', days: 22 }),
  row(7, 'Arroyo Trading LLC', 4, 'Ready for your review', { person: 5, reviewer: ME, days: 1 }),
  row(9, 'Jesus Landscaping LLC', 5, 'Jesus Landscaping needs to sign', { person: 5, days: 0 }),
  row(10, 'Salas Fitness LLC', 6, 'File it, then record it here', { person: null, days: null }),
  row(11, 'Duenas Market LLC', 1, 'Check what papers we have', { person: null }),
  row(13, 'Kai Lujan', 3, 'Prepare the return'), row(14, 'Nico Borja', 3, 'Prepare the return'),
  row(15, 'Tomas Reyes', 3, 'Prepare the return', { person: 5, due: null }),
  row(16, 'Rosa Camacho', 8, 'Finished', { year: 2025, owes: 10000 }),
];
/** As many as the office has in the season, 236 of them in one lane. */
const season = (): Row[] => {
  const sizes = [148, 236, 214, 190, 172, 130, 110];
  let id = 100;
  return sizes.flatMap((size, index) => Array.from({ length: size }, (_, place) => {
    id += 1;
    return row(id, `Sample Client ${String(place + 1).padStart(3, '0')}`, index + 1, 'Prepare the return', { person: place % 3 ? 5 : ME, due: `2027-${place < 200 ? '04' : '05'}-15` });
  }));
};

interface Mock { rows: Row[]; stages: Stage[]; boards: URLSearchParams[]; lists: URLSearchParams[]; moves: unknown[]; failBoards: number; role: string; me: number; org: number }

async function mockApi(page: Page, options: Partial<Mock> = {}): Promise<Mock> {
  const state: Mock = { rows: firstReturns(), stages: firmStages(), boards: [], lists: [], moves: [], failBoards: 0, role: 'employee', me: ME, org: 1, ...options };
  const stageOf = (item: Row) => state.stages.find((entry) => entry.id === item.stage);
  const open = (item: Row) => !stageOf(item)?.is_terminal;
  const late = (item: Row) => open(item) && item.due !== null && item.due < TODAY;
  const person = (id: number | null) => PEOPLE.find((entry) => entry.id === id) ?? null;
  const payload = (item: Row) => ({
    id: item.id, tax_client_id: item.id, client_display_name: item.name, tax_year: item.year, return_type: item.form === '1040' ? 'individual' : 'business', form_type: item.form,
    jurisdiction: 'guam', due_on: item.due, late: late(item), stage: stageOf(item) ?? null, assigned_to: person(item.person), reviewed_by: person(item.reviewer),
    filed_at: null, signature_status: 'not_needed', payment_status: 'unpaid', balance_due_cents: item.owes, new_paper: item.paper, days_in_stage: item.days,
    next_step: { key: 'example', waiting_on: 'us', text: item.step, detail: item.step },
  });
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const params = url.searchParams;
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/auth/me') {
      return json({
        user: { id: state.me, email: 'joel@example.test', name: 'Joel Ada', role: 'org_admin', organization_id: state.org, organization_name: 'Example Firm', company_id: 7,
          company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {} },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true }, entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Example Payroll', organization_id: state.org, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') return json({ organization_id: state.org, organization_name: 'Example Firm', demo: true, user_id: state.me, grant_id: 4, tax_role: state.role });
    if (path === '/tax_practice/staff_members') return json({ staff_members: PEOPLE });
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: state.stages });

    const q = (params.get('q') ?? '').toLowerCase();
    const mine = (item: Row) => open(item) && item.person === state.me;
    const toReview = (item: Row) => item.stage === 4 && item.reviewer === state.me;
    const found = state.rows.filter((item) => item.name.toLowerCase().includes(q)).filter((item) => !params.get('tax_year') || item.year === Number(params.get('tax_year')));
    const worked = found.filter((item) => (params.get('due') !== 'late' || late(item)) && (params.get('review') !== 'me' || toReview(item))
      && (params.get('balance') !== 'unpaid' || item.owes > 0) && (params.get('assigned_to_id') !== 'none' || item.person === null)
      && (params.get('assigned_to_id') !== String(state.me) || item.person === state.me));
    const counts = (onlyOpen: boolean) => ({
      open: found.filter(open).length, late: found.filter(late).length, due_three_weeks: 2, mine: found.filter(mine).length, to_review: found.filter(toReview).length,
      nobody: found.filter((item) => open(item) && item.person === null).length, unpaid: found.filter((item) => item.owes > 0 && (!onlyOpen || open(item))).length,
      finished: found.filter((item) => !open(item)).length,
      by_stage: [null, ...state.stages.map((entry) => entry.id)].map((id) => ({ stage_id: id, count: worked.filter((item) => item.stage === id).length })).filter((entry) => entry.count > 0),
    });
    if (path === '/tax_practice/returns/board') {
      state.boards.push(params);
      if (state.failBoards > 0) {
        state.failBoards -= 1;
        return json({ error: 'Down' }, 500);
      }
      const show = Object.fromEntries((params.get('show') ?? '').split(',').filter(Boolean).map((part) => part.split(':')));
      const first = Number(params.get('first') ?? 0);
      const lanes = [null, ...state.stages.filter((entry) => !entry.is_terminal)].map((entry) => {
        const items = worked.filter((item) => item.stage === (entry?.id ?? null)).sort((a, b) => Number(b.id === first) - Number(a.id === first) || Number(b.paper) - Number(a.paper)
          || Number(late(b)) - Number(late(a)) || Number(mine(b)) - Number(mine(a)) || (a.due ?? '9999').localeCompare(b.due ?? '9999') || a.id - b.id);
        const own = items.filter((item) => (mine(item) && item.stage !== 4) || toReview(item)).length;
        return { stage_id: entry?.id ?? null, name: entry?.name ?? null, color: entry?.color ?? null, is_active: entry?.is_active ?? true, total: items.length, waiting_on_me: own,
          returns: items.slice(0, Number(show[String(entry?.id ?? 'none')] ?? PER_LANE)).map(payload) };
      }).filter((lane) => lane.total > 0 || (lane.stage_id !== null && lane.is_active)).filter((lane) => !params.get('lane') || String(lane.stage_id ?? 'none') === params.get('lane'));
      const total = lanes.reduce((sum, lane) => sum + lane.total, 0);
      return json({ lanes, meta: { per_lane: PER_LANE, max_per_lane: 500, total, ...(params.get('lane') ? {} : { counts: counts(true) }) } });
    }
    if (path === '/tax_practice/returns') {
      state.lists.push(params);
      const asked = params.get('state') ?? 'all';
      const items = worked.filter((item) => asked === 'all' || (asked === 'open') === open(item))
        .filter((item) => !params.get('tax_workflow_stage_id') || item.stage === Number(params.get('tax_workflow_stage_id')));
      return json({ returns: items.slice(0, 50).map(payload), meta: { page: 1, per_page: 50, total: items.length, counts: counts(false) } });
    }
    if (/client_emails\/preview$/.test(path)) return json({ preview: { will_email: true, subject: 'We need a few papers from you', hold_minutes: 5, skip_reason: null, skip_label: null } });
    const match = path.match(/^\/tax_practice\/returns\/(\d+)(\/transition)?$/);
    const item = match && state.rows.find((entry) => entry.id === Number(match[1]));
    if (match && item) {
      const input = request.postDataJSON() as { tax_workflow_stage_id?: number; tax_return?: { reviewed_by_id?: number | null } } | null;
      if (input) state.moves.push(input);
      if (match[2]) {
        const target = state.stages.find((entry) => entry.id === input?.tax_workflow_stage_id) as Stage;
        if (target.requires_review_before_entry) return json({ error: 'A reviewer needs to approve this first.', code: 'tax_review_required' }, 422);
        Object.assign(item, { stage: target.id, days: 0, paper: false });
      } else if (request.method() === 'PATCH' && input?.tax_return) item.reviewer = input.tax_return.reviewed_by_id ?? null;
      // What the server says it did about the client's email, when the stage has one.
      const asked = match[2] ? (input as { skip_client_email?: boolean }) : null;
      const emails = asked && stageOf(item)?.notify_client;
      return json({ return: payload(item), client_email: emails ? { id: item.id, status: asked.skip_client_email ? 'skipped' : 'pending', subject: 'We need a few papers from you',
        skip_reason: asked.skip_client_email ? 'staff_skipped' : null, skip_label: asked.skip_client_email ? 'Staff chose not to email the client' : null,
        deliver_after: '2027-01-04T01:05:00Z', created_at: '2027-01-04T01:00:00Z' } : null });
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return state;
}

// A move nobody was asked about, or said no to, tells the server not to email.
const NO_EMAIL = { skip_client_email: true, real_skip_reason: true };
const sidewaysScroll = (page: Page) => page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
const view = (page: Page, name: 'List' | 'Board') => page.getByRole('group', { name: 'Show returns as' }).getByRole('button', { name });
const chips = (page: Page) => page.getByRole('group', { name: 'Which returns to show' });
const lane = (page: Page, name: string | RegExp) => page.getByRole('region', { name });
const cards = (page: Page, name: string | RegExp) => lane(page, name).getByRole('listitem');
const heading = (name: string, count: number) => new RegExp(`^${name}\\s*${count} returns?$`);
const status = (page: Page, title: string) => page.getByLabel(`Status for ${title}`);
/** What the address asks for, in whatever order it says it. */
const asked = (page: Page) => Object.fromEntries(new URL(page.url()).searchParams);

for (const viewport of VIEWPORTS) {
  const phone = viewport.width < 640;

  test.describe(`Returns board at ${viewport.width}px`, () => {
    test.use({ viewport: { width: viewport.width, height: viewport.height }, hasTouch: phone, isMobile: phone });
    const stageChip = (page: Page, name: string) => page.getByRole('group', { name: 'Stages' }).getByRole('button', { name });
    /** Puts a lane on screen: its chip on a phone, already there on a computer. */
    const goTo = async (page: Page, name: string) => { if (phone) await stageChip(page, name).click(); };
    const open = async (page: Page, search = '') => {
      await page.goto(`/tax/returns?view=board${search}`);
      await expect(page.locator('[data-board-card]').first()).toBeVisible();
    };

    test('starts on the List, and switches with the filters kept both ways', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns');
      await expect(view(page, 'List')).toHaveAttribute('aria-pressed', 'true');
      await chips(page).getByRole('button', { name: /^Mine/ }).click();
      await page.getByRole('searchbox', { name: 'Search returns' }).fill('o');
      await expect(page).toHaveURL(/assigned=me&q=o$/);
      await view(page, 'Board').click();
      await expect.poll(() => asked(page)).toMatchObject({ assigned: 'me', q: 'o', view: 'board' });
      await expect(chips(page).getByRole('button', { name: /^Mine/ })).toHaveAttribute('aria-pressed', 'true');
      await expect(chips(page).getByRole('button', { name: /In Preparation/ })).toHaveCount(0);
      await expect(cards(page, heading('In Preparation', 2))).toHaveCount(2);
      expect(Object.fromEntries(state.boards[0])).toEqual({ q: 'o', assigned_to_id: String(ME) });
      await page.reload();
      await expect(view(page, 'Board')).toHaveAttribute('aria-pressed', 'true');
      await view(page, 'List').click();
      await expect(page.getByRole('searchbox', { name: 'Search returns' })).toHaveValue('o');
      await expect.poll(() => asked(page)).toEqual({ assigned: 'me', q: 'o', view: 'list' });
      await expect(page.getByText('1–3 of 3')).toBeVisible();
      expect(await sidewaysScroll(page)).toBe(0);
    });

    test('pressing Board before a search is on screen keeps the search, and never loads the returns without it', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns?assigned=me');
      await expect(view(page, 'List')).toHaveAttribute('aria-pressed', 'true');
      // The moment the search is in the address, before the page is drawn again.
      await page.evaluate(() => {
        const real = window.history.replaceState.bind(window.history);
        window.history.replaceState = (...entry) => {
          real(...entry);
          if (!String(entry[2]).includes('q=o')) return;
          window.history.replaceState = real;
          queueMicrotask(() => [...document.querySelectorAll('button')].find((item) => item.textContent?.trim() === 'Board')?.click());
        };
      });
      await page.getByRole('searchbox', { name: 'Search returns' }).fill('o');
      await expect(view(page, 'Board')).toHaveAttribute('aria-pressed', 'true');
      await expect(page.locator('[data-board-card]').first()).toBeVisible();
      await expect.poll(() => asked(page)).toMatchObject({ assigned: 'me', q: 'o', view: 'board' });
      expect(state.boards.map((item) => item.get('q'))).toEqual(state.boards.map(() => 'o'));
    });

    test('a picked status becomes the lane it opens at, and the List shows every status again', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns?stage=6');
      await expect(page.getByText('1–1 of 1')).toBeVisible();
      await view(page, 'Board').click();
      await expect.poll(() => asked(page)).toEqual({ view: 'board', lane: '6' });
      await expect(lane(page, heading('Filing', 1)).getByRole('link')).toBeInViewport();
      if (!phone) await expect(lane(page, heading('In Review', 1))).toBeAttached();
      await view(page, 'List').click();
      await expect(page.getByText('1–12 of 12')).toBeVisible();
      await expect(chips(page).getByRole('button', { name: 'All open 12' })).toHaveAttribute('aria-pressed', 'true');
    });

    test('remembers the choice for each person, not the computer', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns');
      await view(page, 'Board').click();
      await expect(page.locator('[data-board-card]').first()).toBeVisible();
      await page.goto('/tax/returns');
      await expect(view(page, 'Board')).toHaveAttribute('aria-pressed', 'true');
      await expect(page).toHaveURL(/view=board/);
      // Somebody else on the same browser, then the same person in another firm.
      for (const other of [{ me: 4, org: 1 }, { me: ME, org: 2 }]) {
        Object.assign(state, other);
        await page.goto('/tax/returns');
        await expect(view(page, 'List')).toHaveAttribute('aria-pressed', 'true');
      }
      Object.assign(state, { me: ME, org: 1 });
      // An address that asks for finished returns opens the only view that has them.
      await page.goto('/tax/returns?state=finished');
      await expect(view(page, 'List')).toHaveAttribute('aria-pressed', 'true');
      await page.goto('/tax/returns');
      await expect(view(page, 'Board')).toHaveAttribute('aria-pressed', 'true');
    });

    test('works with no storage at all', async ({ page }) => {
      await page.addInitScript(() => {
        for (const name of ['localStorage', 'sessionStorage']) {
          const real = window[name as 'localStorage'];
          const get = real.getItem.bind(real);
          real.getItem = (key: string) => { if (key.startsWith('tax-practice:')) throw new Error('blocked'); return get(key); };
        }
        const set = Storage.prototype.setItem;
        Storage.prototype.setItem = function blocked(key: string, value: string) { if (key.startsWith('tax-practice:')) throw new Error('blocked'); set.call(this, key, value); };
      });
      await mockApi(page);
      await page.goto('/tax/returns');
      await view(page, 'Board').click();
      await expect(page.locator('[data-board-card]').first()).toBeVisible();
      await page.locator('[data-board-link]').first().click();
      await expect(page).toHaveURL(/\/tax\/returns\/\d+$/);
      await page.goBack();
      await expect(view(page, 'Board')).toHaveAttribute('aria-pressed', 'true');
    });

    test('each card says whose return it is, what is next, and late or how long it has been here', async ({ page }) => {
      const rows = firstReturns();
      rows[3].paper = true;
      await mockApi(page, { rows });
      await open(page, '&lane=2');
      const [paper, late, long] = [0, 1, 2].map((index) => cards(page, heading('Documents Pending', 3)).nth(index));
      await expect(paper.getByRole('link', { name: 'Guerrero Trading LLC , 2026 1120S, nobody has it yet' })).toBeVisible();
      await expect(paper).toContainText('New paper Papers are all in, start it');
      await expect(paper).toContainText('8 days here');
      await expect(late.getByRole('link', { name: 'Bea Naputi , 2025 1040, assigned to Tina Flores' })).toBeVisible();
      await expect(late).toContainText('Waiting for W-2');
      await expect(late).toContainText('Late');
      await expect(late).not.toContainText('days here');
      await expect(late.getByTitle('Tina Flores')).toBeVisible();
      await expect(long.getByRole('link')).toContainText(LONG_NAME);
      const column = await lane(page, heading('Documents Pending', 3)).boundingBox();
      const box = await long.boundingBox();
      expect((box?.x ?? 0) + (box?.width ?? 0)).toBeLessThanOrEqual((column?.x ?? 0) + (column?.width ?? 0));
      expect(await sidewaysScroll(page)).toBe(0);
      await goTo(page, 'Ready to Sign');
      await expect(cards(page, heading('Ready to Sign', 1))).toContainText('Here since today');
      // Nobody recorded when this one got here, so nothing is claimed.
      await goTo(page, 'Filing');
      await expect(cards(page, heading('Filing', 1))).not.toContainText(/days? here|since today|Late/);
    });

    test('opens a return from a far lane, and Back comes to the same place', async ({ page }) => {
      await mockApi(page, { rows: season() });
      await open(page);
      await goTo(page, 'Ready for Pickup');
      const column = lane(page, heading('Ready for Pickup', 110));
      const more = column.getByRole('button', { name: /Show 20 more/ });
      await more.click();
      await expect(column.getByRole('listitem')).toHaveCount(40);
      // Go on reading from the first one that wasn't there before.
      await expect(column.getByRole('link').nth(20)).toBeFocused();
      const card = column.getByRole('listitem').nth(30);
      await card.scrollIntoViewIfNeeded();
      const before = await card.boundingBox();
      const name = await card.getByRole('link').innerText();
      // The whole card opens it, not only the name.
      await card.click({ position: { x: 30, y: 45 } });
      await expect(page).toHaveURL(/\/tax\/returns\/\d+$/);
      await page.goBack();
      await expect(column.getByRole('listitem')).toHaveCount(40);
      await expect(card).toContainText(name.split('\n')[0]);
      await expect.poll(async () => Math.abs(((await card.boundingBox())?.y ?? -999) - (before?.y ?? 0))).toBeLessThanOrEqual(2);
      expect(Math.abs(((await card.boundingBox())?.x ?? -999) - (before?.x ?? 0))).toBeLessThanOrEqual(2);
      await expect(card.getByRole('link')).toBeFocused();
    });

    test('leaves the keyboard on another lane’s Show more when somebody went there while one loaded', async ({ page }) => {
      test.skip(viewport.name === 'phone', 'A phone shows one lane at a time.');
      await mockApi(page, { rows: season() });
      await open(page);
      const column = lane(page, heading('Documents Pending', 236));
      const other = lane(page, heading('In Preparation', 214)).getByRole('button', { name: /Show 20 more/ });
      let answer: () => void = () => undefined;
      const held = new Promise<void>((resolve) => { answer = resolve; });
      await page.route(/\/tax_practice\/returns\/board/, async (route) => { await held; await route.fallback(); });
      await column.getByRole('button', { name: /Show 20 more/ }).click();
      await expect(column.getByRole('button', { name: /Loading/ })).toBeVisible();
      await other.focus();
      answer();
      await expect(column.getByRole('listitem')).toHaveCount(40);
      await expect(column.getByRole('button', { name: /Show 20 more/ })).toBeVisible();
      await expect(other).toBeFocused();
    });

    test('the return’s own back link comes to the same lane', async ({ page }) => {
      await mockApi(page);
      await open(page, '&lane=5');
      await lane(page, heading('Ready to Sign', 1)).getByRole('link').click();
      await expect(page).toHaveURL(/\/tax\/returns\/9$/);
      expect(await page.evaluate(() => sessionStorage.getItem('tax-practice:3:1:return-origin'))).toBe('/tax/returns?view=board&lane=5');
    });

    test('moves a return in one pick: its new lane, both counts, and the focus on the next card', async ({ page }) => {
      const state = await mockApi(page);
      await open(page, '&lane=3');
      await status(page, 'Kai Lujan, 2026 1040').selectOption('5');
      await expect(page.getByText('Kai Lujan moved to Ready to Sign.')).toBeVisible();
      await expect(cards(page, heading('In Preparation', 3))).toHaveCount(3);
      await expect(status(page, 'Nico Borja, 2026 1040')).toBeFocused();
      if (phone) await expect(stageChip(page, 'Ready to Sign 2')).toBeVisible();
      await goTo(page, 'Ready to Sign');
      // At the top of its lane, so whoever moved it can see where it went.
      await expect(cards(page, heading('Ready to Sign', 2)).first()).toContainText('Kai Lujan');
      expect(state.moves).toEqual([{ tax_workflow_stage_id: 5, ...NO_EMAIL }]);
      expect(state.boards.at(-1)?.get('first')).toBe('13');
      // Finished returns leave the Board, and it says where they went.
      await status(page, 'Kai Lujan, 2026 1040').selectOption('8');
      await expect(page.getByText('Kai Lujan moved to Complete. It’s finished, so it’s on the List now.')).toBeVisible();
      await expect(cards(page, heading('Ready to Sign', 1))).toHaveCount(1);
    });

    test('a refused move says why in the server’s words and changes nothing', async ({ page }) => {
      await mockApi(page);
      await open(page, '&lane=3');
      await status(page, 'Kai Lujan, 2026 1040').selectOption('6');
      await expect(page.getByText('A reviewer needs to approve this first. Kai Lujan stayed in In Preparation.')).toBeInViewport({ ratio: 1 });
      await expect(page.getByRole('link', { name: 'Open return' })).toHaveAttribute('href', '/tax/returns/13');
      await expect(cards(page, heading('In Preparation', 4))).toHaveCount(4);
      await expect(status(page, 'Kai Lujan, 2026 1040')).toHaveValue('3');
      await expect(status(page, 'Kai Lujan, 2026 1040')).toBeFocused();
      // Opening it from the message comes back to its card too.
      await page.getByRole('link', { name: 'Open return' }).click();
      await expect(page.locator('[data-board-card]')).toHaveCount(0);
      await page.goBack();
      await expect(cards(page, heading('In Preparation', 4)).filter({ hasText: 'Kai Lujan' }).getByRole('link')).toBeFocused();
    });

    for (const where of ['Board', 'List'] as const) {
      test(`says so before a move that emails the client, from the ${where}`, async ({ page }) => {
        const state = await mockApi(page);
        if (where === 'Board') await open(page, '&lane=3');
        else await page.goto('/tax/returns');
        const picker = (name: string) => status(page, `${name}, 2026 1040`).filter({ visible: true });
        await picker('Kai Lujan').selectOption('2');
        const dialog = page.getByRole('dialog', { name: 'Move to Documents Pending?' });
        await expect(dialog).toContainText('The client will be emailed: ‘We need a few papers from you’');
        expect(state.moves).toEqual([]);
        await dialog.getByRole('button', { name: 'Cancel' }).click();
        await expect(picker('Kai Lujan')).toHaveValue('3');
        await picker('Kai Lujan').selectOption('2');
        await dialog.getByRole('button', { name: 'Move to Documents Pending' }).click();
        await expect(page.getByText('Kai Lujan moved to Documents Pending. The client will be emailed in 5 minutes.')).toBeVisible();
        await picker('Nico Borja').selectOption('2');
        await dialog.getByRole('checkbox', { name: /Email the client/ }).uncheck();
        await dialog.getByRole('button', { name: 'Move to Documents Pending' }).click();
        await expect(page.getByText('Nico Borja moved to Documents Pending. The client wasn’t emailed.')).toBeVisible();
        expect(state.moves).toEqual([{ tax_workflow_stage_id: 2 }, { tax_workflow_stage_id: 2, ...NO_EMAIL }]);
      });
    }

    test('asks who should review before sending one to review', async ({ page }) => {
      const state = await mockApi(page);
      await open(page, '&lane=3');
      await status(page, 'Kai Lujan, 2026 1040').selectOption('4');
      const dialog = page.getByRole('dialog', { name: 'Who should review this return?' });
      await dialog.getByLabel('Reviewer (optional)').selectOption('4');
      await dialog.getByRole('button', { name: 'Send to In Review' }).click();
      await expect(page.getByText('Sent Kai Lujan to In Review for Tina Flores.')).toBeVisible();
      expect(state.moves).toEqual([{ tax_workflow_stage_id: 4, ...NO_EMAIL }, { tax_return: { reviewed_by_id: 4 } }]);
      await expect(status(page, 'Nico Borja, 2026 1040')).toBeFocused();
    });

    test('a move the page asked nothing about never emails, even when the stage started emailing since', async ({ page }) => {
      const stages = firmStages();
      stages[1].notify_client = false;
      const state = await mockApi(page, { stages });
      await open(page, '&lane=3');
      stages[1].notify_client = true;
      // The page reads the stages again once it learns this one emails now.
      const stagesAgain = page.waitForResponse('**/tax_practice/workflow_stages');
      await status(page, 'Kai Lujan, 2026 1040').selectOption('2');
      await expect(page.getByText('Kai Lujan moved to Documents Pending. This stage emails clients now, and the client wasn’t emailed.')).toBeVisible();
      expect(state.moves).toEqual([{ tax_workflow_stage_id: 2, ...NO_EMAIL }]);
      await (await stagesAgain).finished();
      await page.evaluate(() => new Promise((resolve) => { requestAnimationFrame(() => requestAnimationFrame(resolve)); }));
      // The next one is asked about.
      await status(page, 'Nico Borja, 2026 1040').selectOption('2');
      await expect(page.getByRole('dialog', { name: 'Move to Documents Pending?' })).toBeVisible();
    });

    test('a season’s worth of returns loads 20 a lane in one request, and more of a lane on its own', async ({ page }) => {
      const state = await mockApi(page, { rows: season() });
      const started = Date.now();
      await open(page, '&lane=2');
      const ready = Date.now() - started;
      const column = lane(page, heading('Documents Pending', 236));
      await expect(column.getByRole('listitem')).toHaveCount(20);
      expect(state.boards).toHaveLength(1);
      expect(state.lists).toHaveLength(0);
      await column.getByRole('button', { name: 'Show 20 more in Documents Pending' }).click();
      await expect(column.getByRole('listitem')).toHaveCount(40);
      expect(Object.fromEntries(state.boards[1])).toEqual({ show: '2:40', lane: '2' });
      test.info().annotations.push({ type: 'board ready', description: `${ready} ms` });
      // Every one of them can be reached, and the lane says when it has them all.
      for (let shown = 60; shown < 256; shown += 20) {
        await column.getByRole('button', { name: /Show \d+ more/ }).click();
        await expect(column.getByRole('listitem')).toHaveCount(Math.min(shown, 236));
      }
      await expect(column.getByRole('button', { name: /more/ })).toHaveCount(0);
      expect(await sidewaysScroll(page)).toBe(0);
    });

    test('says when more of a lane couldn’t load, and tries again', async ({ page }) => {
      const state = await mockApi(page, { rows: season() });
      await open(page, '&lane=2');
      state.failBoards = 5;
      const column = lane(page, heading('Documents Pending', 236));
      await column.getByRole('button', { name: /Show 20 more/ }).click();
      await expect(column.getByRole('alert')).toHaveText('The rest couldn’t be loaded. Try again.', { timeout: 20_000 });
      state.failBoards = 0;
      await column.getByRole('button', { name: /Show 20 more/ }).click();
      await expect(column.getByRole('listitem')).toHaveCount(40);
      await expect(column.getByRole('alert')).toHaveCount(0);
    });

    test('a new paper shows by itself, and nothing moves while the Board is in use', async ({ page }) => {
      await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
      const state = await mockApi(page);
      await open(page, '&lane=3');
      const first = cards(page, /^In Preparation/).first();
      await expect(first).toContainText('Joseph Cruz');
      const nico = state.rows.find((item) => item.name === 'Nico Borja') as Row;
      nico.paper = true;
      await page.clock.runFor(61_000);
      await expect(first).toContainText('Nico Borja');
      await expect(first).toContainText('New paper');
      expect(state.boards.at(-1)?.get('refresh')).toBe('true');
      // Somebody has a picker open: the cards change where they stand, and the order waits.
      await status(page, 'Kai Lujan, 2026 1040').focus();
      const tomas = state.rows.find((item) => item.name === 'Tomas Reyes') as Row;
      Object.assign(tomas, { paper: true, step: 'Papers are all in, start it' });
      await page.clock.runFor(61_000);
      await expect(page.getByText('The Board changed while you were using it.')).toBeVisible();
      await expect(cards(page, /^In Preparation/).last()).toContainText('New paper Papers are all in, start it');
      await expect(status(page, 'Kai Lujan, 2026 1040')).toBeFocused();
      await page.getByRole('button', { name: 'Show the latest' }).click();
      await expect(cards(page, /^In Preparation/).nth(1)).toContainText('Tomas Reyes');
      // The lane on a phone never changes by itself.
      await expect(lane(page, /^In Preparation/)).toBeVisible();
    });

    test('the keyboard on the lanes, and turning the screen, both count as using the Board', async ({ page }) => {
      await page.clock.install({ time: new Date('2027-01-04T01:00:00Z') });
      const state = await mockApi(page);
      await open(page, '&lane=3');
      const target = () => (phone ? stageChip(page, 'In Preparation') : page.getByRole('region', { name: /^Board/ }));
      await page.keyboard.press('Tab');
      await target().focus();
      (state.rows.find((item) => item.name === 'Nico Borja') as Row).paper = true;
      await page.clock.runFor(76_000);
      await expect(page.getByText('The Board changed while you were using it.')).toBeVisible();
      await expect(cards(page, /^In Preparation/).first()).toContainText('Joseph Cruz');
      // The other layout, then the picker in it.
      await page.setViewportSize(phone ? { width: 1000, height: 700 } : { width: 700, height: 900 });
      await expect(page.getByRole('group', { name: 'Stages' })).toHaveCount(phone ? 0 : 1);
      await status(page, 'Kai Lujan, 2026 1040').focus();
      (state.rows.find((item) => item.name === 'Tomas Reyes') as Row).paper = true;
      await page.clock.runFor(61_000);
      await expect(page.getByText('The Board changed while you were using it.')).toBeVisible();
      await expect(status(page, 'Kai Lujan, 2026 1040')).toBeFocused();
    });

    test('a shared address with an odd lane, a status or finished returns still opens the Board', async ({ page }) => {
      await mockApi(page);
      for (const [search, url] of [['&lane=%22%5D', /view=board/], ['&state=finished', /view=board(&lane=\w+)?$/], ['&stage=5', /view=board&lane=5$/]] as const) {
        await open(page, search);
        await expect(page).toHaveURL(url);
        await expect(page.getByRole('button', { name: 'Clear filters' })).toHaveCount(0);
      }
      await expect(cards(page, heading('Ready to Sign', 1))).toBeInViewport();
    });

    test('says plainly when nothing matches, when there are no returns, and when it couldn’t load', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns?view=board&q=nobody-here');
      await expect(page.getByRole('heading', { name: 'No returns match' })).toBeVisible();
      await page.getByRole('button', { name: 'Clear filters' }).last().click();
      await expect(page.locator('[data-board-card]').first()).toBeVisible();
      await page.goto('/tax/returns?view=board&q=camacho');
      await expect(page.getByText('1 finished return does.')).toBeVisible();
      await page.getByRole('button', { name: 'Show 1 finished' }).click();
      await expect(page.getByRole(phone ? 'listitem' : 'row').filter({ hasText: 'Rosa Camacho' })).toBeVisible();
      await expect(view(page, 'List')).toHaveAttribute('aria-pressed', 'true');

      state.failBoards = 9;
      await page.goto('/tax/returns?view=board');
      await expect(page.getByText('The Board couldn’t be loaded. Check your connection and try again.')).toBeVisible({ timeout: 20_000 });
      state.failBoards = 0;
      await page.getByRole('button', { name: 'Try again' }).click();
      await expect(page.locator('[data-board-card]').first()).toBeVisible();

      state.rows = [];
      await page.goto('/tax/returns?view=board');
      await expect(page.getByRole('heading', { name: 'No returns yet' })).toBeVisible();
      await expect(page.getByRole('button', { name: 'New return' }).last()).toBeVisible();
    });

    test('shows who owes among open returns, and where the finished ones are', async ({ page }) => {
      await mockApi(page);
      await open(page);
      await chips(page).getByRole('button', { name: 'Owes us 1' }).click();
      await expect(page.locator('[data-board-card]')).toHaveCount(1);
      await expect(cards(page, heading('Ready for Pickup', 1))).toContainText('Mina owes $250');
      await page.getByRole('button', { name: 'Show 1 finished on the List' }).click();
      await expect(page).toHaveURL(/balance=unpaid&state=all$/);
      await expect(chips(page).getByRole('button', { name: 'Owes us 2' })).toHaveAttribute('aria-pressed', 'true');
      // Back on the Board the same chip is picked, with the Board's own count.
      await view(page, 'Board').click();
      await expect(chips(page).getByRole('button', { name: 'Owes us 1' })).toHaveAttribute('aria-pressed', 'true');
    });

    test('a firm’s own stages: its names, its order, 12 of them, one turned off and returns with none', async ({ page }) => {
      const own = ['Just in', 'Called twice', 'Waiting on the IRS', 'With Ray', 'Second look', 'Numbers typed', 'Waiting on a pen', 'Ready to send', 'Sent', 'Old lane', 'Front desk', 'Done']
        .map((name, index) => stage(20 + index, name, `own_${index}`, `#${String(111111 * ((index % 8) + 1))}`, { platform_default_key: null, is_active: name !== 'Old lane', is_terminal: name === 'Done' }));
      await mockApi(page, { stages: own, rows: [row(1, 'Bea Naputi', 29, 'Prepare the return'), row(2, 'Joseph Cruz', null, 'Check what papers we have', { person: 5 }), row(3, 'Kira Salas', 30, 'Prepare the return')] });
      await open(page);
      const names = ['No status yet', 'Just in', 'Called twice', 'Waiting on the IRS', 'With Ray', 'Second look', 'Numbers typed', 'Waiting on a pen', 'Ready to send', 'Sent', 'Old lane (turned off)', 'Front desk'];
      if (phone) {
        const row = page.getByRole('group', { name: 'Stages' });
        expect((await row.getByRole('button').allInnerTexts()).map((text) => text.replace(/\s+\d+$/, '').trim())).toEqual(names);
        const lines = await row.evaluate((element) => ({ lines: new Set(Array.from(element.children).map((child) => Math.round(child.getBoundingClientRect().top))).size, scrolls: element.scrollWidth > element.clientWidth }));
        expect(lines).toEqual({ lines: 1, scrolls: true });
      } else {
        expect((await page.getByRole('heading', { level: 2 }).allInnerTexts()).map((text) => text.replace(/\s+\d+\s*returns?$/, '').trim())).toEqual(names);
      }
      expect(await sidewaysScroll(page)).toBe(0);
    });

    test('ticked returns are let go when switching, and it says so', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      for (const name of ['Kai Lujan', 'Nico Borja']) await page.getByRole('checkbox', { name: new RegExp(`Select ${name}`) }).filter({ visible: true }).check();
      await expect(page.getByText('Selected 2 of 12')).toBeVisible();
      await view(page, 'Board').click();
      await expect(page.getByText('The 2 returns you’d selected aren’t selected any more. Choosing several is on the List.')).toBeVisible();
      await expect(page.getByText(/^Selected \d/)).toHaveCount(0);
      await expect(page.getByRole('checkbox')).toHaveCount(0);
      await view(page, 'List').click();
      await expect(page.getByText('1–12 of 12')).toBeVisible();
      await expect(page.getByRole('checkbox', { checked: true })).toHaveCount(0);
    });

    test('with reduced motion nothing slides', async ({ page }) => {
      await page.emulateMedia({ reducedMotion: 'reduce' });
      await mockApi(page);
      await open(page);
      if (phone) return;
      const area = page.getByRole('region', { name: /^Board/ });
      await page.getByRole('button', { name: 'Show more stages to the right' }).click();
      // Already there on the next frame, not on the way.
      const [first, later] = await area.evaluate(async (element) => {
        const at = element.scrollLeft;
        await new Promise((resolve) => { setTimeout(resolve, 400); });
        return [at, element.scrollLeft];
      });
      expect(first).toBeGreaterThan(200);
      expect(later).toBe(first);
    });

    if (phone) {
      test('opens on the lane with this person’s own work, and each chip is one lane with its count', async ({ page }) => {
        const state = await mockApi(page);
        await open(page);
        await expect(stageChip(page, 'In Preparation 4')).toHaveAttribute('aria-pressed', 'true');
        await expect(stageChip(page, 'In Preparation 4')).toBeInViewport();
        await expect(page.getByRole('heading', { level: 2 })).toHaveCount(1);
        // A reviewer's work is what waits for their review.
        state.rows = firstReturns().map((item) => ({ ...item, person: 5 }));
        await page.goto('/tax/returns?view=board');
        await expect(stageChip(page, 'In Review 1')).toHaveAttribute('aria-pressed', 'true');
        // Nothing of their own: the first lane with anything in it.
        state.rows = firstReturns().filter((item) => item.stage === 6);
        await page.goto('/tax/returns?view=board');
        await expect(stageChip(page, 'Filing 1')).toHaveAttribute('aria-pressed', 'true');
        await stageChip(page, 'In Review 0').click();
        await expect(lane(page, heading('In Review', 0))).toContainText('Nothing here');
        await expect(page).toHaveURL(/lane=4$/);
      });

      test('a filter that empties the lane on screen goes to one with something in it', async ({ page }) => {
        await mockApi(page);
        await open(page, '&lane=5');
        await chips(page).getByRole('button', { name: 'To review 1' }).click();
        await expect(stageChip(page, 'In Review 1')).toHaveAttribute('aria-pressed', 'true');
      });

      test('everything you tap is at least 44px tall', async ({ page }) => {
        await mockApi(page, { rows: season() });
        await open(page);
        const small = await page.locator('main button, main select, main input[type="search"], main [data-board-card]').evaluateAll((elements) => elements
          .filter((element) => (element as HTMLElement).offsetParent !== null)
          .filter((element) => (element as HTMLElement).offsetHeight < 44 || (element as HTMLElement).offsetWidth < 44)
          .map((element) => `${element.getAttribute('aria-label') ?? element.textContent} ${(element as HTMLElement).offsetWidth}x${(element as HTMLElement).offsetHeight}`));
        expect(small).toEqual([]);
      });
    } else {
      test('lanes scroll inside their own area, and it says there is more to the right', async ({ page }) => {
        await mockApi(page, { rows: season() });
        await open(page);
        const area = page.getByRole('region', { name: /^Board/ });
        const right = page.getByRole('button', { name: 'Show more stages to the right' });
        await expect(right).toBeInViewport();
        await expect(page.getByRole('button', { name: 'Show the stages to the left' })).toHaveCount(0);
        // Neither button covers a lane's name or count.
        const arrow = await right.boundingBox();
        const named = await page.getByRole('heading', { level: 2 }).first().boundingBox();
        expect(arrow?.y ?? 0).toBeGreaterThan((named?.y ?? 0) + (named?.height ?? 0));
        // The last lane in view is cut off, and the whole Board fits on the screen.
        const cut = await area.evaluate((element) => {
          const box = element.getBoundingClientRect();
          return { partly: Array.from(element.querySelectorAll('[data-lane]')).some((column) => { const at = column.getBoundingClientRect(); return at.left < box.right - 8 && at.right > box.right; }), bottom: box.bottom };
        });
        expect(cut.partly).toBe(true);
        expect(cut.bottom).toBeLessThanOrEqual(800);
        expect(await page.locator('#main-content').evaluate((element) => element.scrollHeight - element.clientHeight)).toBeLessThanOrEqual(1);
        while (await right.isVisible()) {
          const before = await area.evaluate((element) => element.scrollLeft);
          await right.click();
          await expect.poll(() => area.evaluate((element) => element.scrollLeft)).toBeGreaterThan(before);
          await page.waitForTimeout(500);
        }
        await expect(lane(page, heading('Ready for Pickup', 110)).getByRole('link').first()).toBeInViewport();
        await expect(page.getByRole('button', { name: 'Show the stages to the left' })).toBeVisible();
        // Down a long lane, its name stays in view.
        await area.evaluate((element) => { element.scrollTop = 600; });
        await expect(page.getByRole('heading', { name: /^Ready for Pickup/ })).toBeInViewport();
        expect(await sidewaysScroll(page)).toBe(0);
      });

      test('works by keyboard alone', async ({ page }) => {
        await mockApi(page);
        await page.goto('/tax/returns');
        await view(page, 'Board').focus();
        await page.keyboard.press('Enter');
        const area = page.getByRole('region', { name: /^Board/ });
        await expect(area).toBeVisible();
        await area.focus();
        await page.keyboard.press('ArrowRight');
        await expect.poll(() => area.evaluate((element) => element.scrollLeft)).toBeGreaterThan(0);
        // Each card is a link and then its status; a far one scrolls itself into view.
        const far = lane(page, heading('Ready for Pickup', 1)).getByRole('link');
        await lane(page, heading('Filing', 1)).getByRole('link').focus();
        await page.keyboard.press('Tab');
        await expect(status(page, 'Salas Fitness LLC, 2026 1120S')).toBeFocused();
        await page.keyboard.press('Tab');
        await expect(far).toBeFocused();
        await expect(far).toBeInViewport();
        await page.keyboard.press('Enter');
        await expect(page).toHaveURL(/\/tax\/returns\/4$/);
        await page.goBack();
        await expect(far).toBeFocused();
        await expect(far).toBeInViewport();
      });
    }

    test('pictures', async ({ page }) => {
      test.skip(!process.env.E2E_EVIDENCE_DIR, 'Only when making pictures for a pull request');
      const shot = (name: string) => page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/board-${name}-${viewport.width}.png`, animations: 'disabled' });
      const names = ['Tomas Watanabe', 'Gina Quichocho', 'Hugo Jesus', 'Esme Flores', 'Vic Reyes', 'Manibusan Trading LLC', 'Rosa Aguigui', 'Dino Delgado', 'Opal Jesus', 'Peter Quan', 'Frank Taitano'];
      const rows = season().map((item, index) => ({ ...item, name: names[(index * 7) % names.length], person: [ME, 4, 5, null][index % 4], days: (index * 3) % 23,
        step: ['Check what papers we have', 'Waiting for W-2', 'Prepare the return', 'With Tina for review', 'Needs to sign', 'File it, then record it here', 'Give them the papers'][(item.stage ?? 1) - 1],
        due: index % 19 === 0 ? '2026-10-15' : item.due, paper: index === 153 }));
      await mockApi(page, { rows });
      await open(page);
      await page.evaluate(() => document.fonts.ready);
      await shot('board');
      await goTo(page, 'Documents Pending');
      if (phone) await shot('documents');
      else {
        await page.getByRole('button', { name: 'Show more stages to the right' }).click();
        await page.waitForTimeout(600);
        await shot('right');
      }
      await mockApi(page);
      await open(page, '&lane=3');
      await status(page, 'Kai Lujan, 2026 1040').selectOption('2');
      await expect(page.getByText('The client will be emailed:')).toBeVisible();
      await shot('email-first');
      await page.getByRole('button', { name: 'Cancel' }).click();
      await status(page, 'Kai Lujan, 2026 1040').selectOption('6');
      await expect(page.getByText(/A reviewer needs to approve this first/)).toBeVisible();
      await shot('refused');
      await page.goto('/tax/returns');
      await expect(page.getByText('1–12 of 12')).toBeVisible();
      await shot('list');
    });
  });
}

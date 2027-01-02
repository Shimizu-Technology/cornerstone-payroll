import { expect, test, type Page } from '@playwright/test';

// The Returns list (Tax slice 4): each return's next step, one-pick status and
// person, chips whose counts match the list they open, and 1,000 returns in
// pages. The mock below filters, counts and pages like the server does. Every
// person, business and number here is made up.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;

const TODAY = '2027-01-04';
const THREE_WEEKS = '2027-01-25';
const ME = 3;
const PEOPLE = [
  { id: ME, name: 'Joel Ada', tax_role: 'employee' }, { id: 4, name: 'Tina Flores', tax_role: 'admin' },
  { id: 5, name: 'Ray Santos', tax_role: 'employee' }, { id: 6, name: 'June Perez', tax_role: 'employee' },
];
const stage = (id: number, name: string, key: string, color: string, extra: object = {}) => ({
  id, name, slug: key, description: null, color, position: id * 10, notify_client: false, is_active: true, requires_review_before_entry: false,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: key, ...extra,
});
const STAGES = [
  stage(1, 'Intake Received', 'intake_received', '#6B7280'), stage(2, 'Documents Pending', 'documents_pending', '#F59E0B'),
  stage(3, 'In Preparation', 'in_preparation', '#3B82F6'), stage(4, 'In Review', 'in_review', '#8B5CF6'),
  stage(5, 'Ready to Sign', 'ready_to_sign', '#10B981', { requires_review_before_entry: true }),
  stage(6, 'Filing', 'filing', '#06B6D4', { requires_review_before_entry: true, requires_signature_before_entry: true }),
  stage(7, 'Ready for Pickup', 'ready_for_pickup', '#22C55E', { requires_review_before_entry: true, requires_signature_before_entry: true, portal_action_kind: 'ready_for_pickup' }),
  stage(8, 'Complete', 'complete', '#64748B', { requires_review_before_entry: true, requires_signature_before_entry: true, is_terminal: true }),
];

interface Row {
  id: number; client_display_name: string; phone: string; tax_year: number; return_type: string; form_type: string; due_on: string | null;
  stage_id: number; person: number | null; reviewer: number | null; approved: boolean; signature_status: string; filed: boolean; owes: number; step: string;
}
const row = (id: number, name: string, stageId: number, step: string, extra: Partial<Row> = {}): Row => ({
  id, client_display_name: name, phone: `671-555-${String(id).padStart(4, '0')}`, tax_year: 2026, return_type: name.endsWith('LLC') ? 'business' : 'individual',
  form_type: name.endsWith('LLC') ? '1120S' : '1040', due_on: name.endsWith('LLC') ? '2027-03-15' : '2027-04-15', stage_id: stageId, person: ME, reviewer: null,
  approved: false, signature_status: 'not_needed', filed: false, owes: 0, step, ...extra,
});
const LONG_NAME = 'Maria Concepcion Guadalupe Villagomez-Quitugua de los Santos and Family';
const firstReturns = (): Row[] => [
  row(1, 'Bea Naputi', 2, 'Waiting for W-2', { tax_year: 2025, due_on: '2026-04-15', person: 4 }),
  row(2, 'Joseph Cruz', 3, 'Prepare the return', { tax_year: 2025, due_on: '2026-10-15' }),
  row(3, 'Kira Salas', 3, 'Sent back: fix it', { tax_year: 2025, due_on: '2026-10-15', person: 5 }),
  // Past its due date, but filed: never late.
  row(4, 'Mina Toves', 7, 'Ready for pickup. Mina owes $250', { tax_year: 2025, due_on: '2026-04-15', filed: true, owes: 25000, signature_status: 'signed', approved: true }),
  row(5, 'Guerrero Trading LLC', 2, 'Papers are all in, start it', { due_on: '2027-01-15', person: null }),
  row(6, LONG_NAME, 2, 'Waiting for W-2, 1099-INT, 1099-NEC, Photo ID', { due_on: '2027-01-20', person: 6 }),
  row(7, 'Arroyo Trading LLC', 4, 'Ready for your review', { person: 5, reviewer: ME }),
  row(8, 'Manibusan Cafe LLC', 4, 'With Tina for review', { person: 6, reviewer: 4 }),
  row(9, 'Jesus Landscaping LLC', 5, 'Jesus Landscaping needs to sign', { person: 5, approved: true, signature_status: 'requested' }),
  row(10, 'Salas Fitness LLC', 6, 'File it, then record it here', { person: null, approved: true, signature_status: 'signed' }),
  row(11, 'Duenas Market LLC', 1, 'Check what papers we have', { person: null }),
  row(12, 'Ana Mendiola', 1, 'Answer the letter', { return_type: 'notice', form_type: 'general', person: 4 }),
  row(13, 'Kai Lujan', 3, 'Prepare the return', {}),
  row(14, 'Nico Borja', 2, 'Waiting for Photo ID', { person: 5 }),
  row(15, 'Tomas Reyes', 2, 'Waiting for W-2', { person: 6, due_on: null }),
  row(16, 'Rosa Camacho', 8, 'Finished', { tax_year: 2025, due_on: '2026-04-15', filed: true, owes: 10000, signature_status: 'signed', approved: true }),
];

const stageOf = (item: Row) => STAGES.find((entry) => entry.id === item.stage_id) as typeof STAGES[number];
const open = (item: Row) => !stageOf(item).is_terminal;
const toFile = (item: Row) => open(item) && !item.filed && item.due_on !== null;
const late = (item: Row) => toFile(item) && (item.due_on as string) < TODAY;
const SETS: Record<string, (item: Row) => boolean> = {
  open, late, finished: (item) => !open(item), unpaid: (item) => item.owes > 0, mine: (item) => open(item) && item.person === ME,
  due_three_weeks: (item) => toFile(item) && (item.due_on as string) >= TODAY && (item.due_on as string) <= THREE_WEEKS,
  nobody: (item) => open(item) && item.person === null, to_review: (item) => item.stage_id === 4 && item.reviewer === ME && !item.approved,
};
const person = (id: number | null) => PEOPLE.find((entry) => entry.id === id) ?? null;
const payload = (item: Row) => ({
  ...item, tax_client_id: item.id, jurisdiction: 'guam', late: late(item), stage: stageOf(item), assigned_to: person(item.person), reviewed_by: person(item.reviewer),
  filed_at: item.filed ? '2026-04-10T00:00:00Z' : null, payment_status: item.owes ? 'unpaid' : 'not_set', balance_due_cents: item.owes,
  next_step: { key: 'example', waiting_on: 'us', text: item.step, detail: item.step },
});

async function mockApi(page: Page, rows: Row[] = firstReturns()) {
  const state = { rows, lists: [] as URLSearchParams[], moves: [] as unknown[] };
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/auth/me') {
      return json({
        user: { id: ME, email: 'joel@example.test', name: 'Joel Ada', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm', company_id: 7,
          company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {} },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Example Payroll', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: ME, grant_id: 4, tax_role: 'employee' });
    if (path === '/tax_practice/staff_members') return json({ staff_members: PEOPLE });
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: STAGES });
    if (path === '/tax_practice/returns') {
      const params = url.searchParams;
      state.lists.push(params);
      const q = (params.get('q') ?? '').toLowerCase();
      const found = state.rows.filter((item) => !q || item.client_display_name.toLowerCase().includes(q) || item.phone.includes(q))
        .filter((item) => !params.get('tax_year') || item.tax_year === Number(params.get('tax_year')));
      const work = [
        params.get('due') === 'late' && SETS.late, params.get('due') === 'three_weeks' && SETS.due_three_weeks, params.get('review') === 'me' && SETS.to_review,
        params.get('balance') === 'unpaid' && SETS.unpaid, params.get('assigned_to_id') === 'none' && ((item: Row) => item.person === null),
        params.get('assigned_to_id') === String(ME) && ((item: Row) => item.person === ME),
      ].filter((set): set is (item: Row) => boolean => Boolean(set));
      const worked = found.filter((item) => work.every((set) => set(item)));
      const asked = params.get('state') ?? 'all';
      const items = worked.filter((item) => asked === 'all' || (asked === 'open') === open(item))
        .filter((item) => !params.get('tax_workflow_stage_id') || item.stage_id === Number(params.get('tax_workflow_stage_id')))
        .sort((a, b) => Number(late(b)) - Number(late(a)) || (a.due_on ?? '9999').localeCompare(b.due_on ?? '9999') || a.id - b.id);
      const number = Number(params.get('page') ?? 1);
      const size = Number(params.get('per_page') ?? 50);
      return json({
        returns: items.slice((number - 1) * size, number * size).map(payload),
        meta: { page: number, per_page: size, total: items.length, counts: {
          ...Object.fromEntries(Object.entries(SETS).map(([key, set]) => [key, found.filter(set).length])),
          by_stage: STAGES.map((entry) => ({ stage_id: entry.id, count: worked.filter((item) => item.stage_id === entry.id).length })).filter((entry) => entry.count > 0),
        } },
      });
    }
    const match = path.match(/^\/tax_practice\/returns\/(\d+)(\/transition)?$/);
    const item = match && state.rows.find((entry) => entry.id === Number(match[1]));
    if (match && item) {
      const input = request.postDataJSON() as { tax_workflow_stage_id?: number; tax_return?: { assigned_to_id?: number | null; reviewed_by_id?: number | null } } | null;
      if (input) state.moves.push(input);
      if (match[2]) {
        const target = STAGES.find((entry) => entry.id === input?.tax_workflow_stage_id) as typeof STAGES[number];
        if (target.requires_review_before_entry && !item.approved) return json({ error: 'A reviewer needs to approve this first.', code: 'tax_review_required' }, 422);
        if (target.requires_signature_before_entry && !['signed', 'waived'].includes(item.signature_status)) return json({ error: 'Signature needed', code: 'signature_required_before_filing' }, 422);
        Object.assign(item, { stage_id: target.id, step: target.id === 3 ? 'Prepare the return' : item.step });
      } else if (request.method() === 'PATCH') {
        if (input?.tax_return && 'assigned_to_id' in input.tax_return) item.person = input.tax_return.assigned_to_id ?? null;
        if (input?.tax_return && 'reviewed_by_id' in input.tax_return) item.reviewer = input.tax_return.reviewed_by_id ?? null;
      }
      return json({ return: payload(item) });
    }
    if (path === '/tax_practice/clients/6') return json({ client: { id: 6, display_name: LONG_NAME } });
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return state;
}

// A move nobody was asked about tells the server not to email the client.
const NO_EMAIL = { skip_client_email: true, real_skip_reason: true };
const sidewaysScroll = (page: Page) => page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);

for (const viewport of VIEWPORTS) {
  const phone = viewport.width < 640;

  test.describe(`Returns list at ${viewport.width}px`, () => {
    test.use({ viewport: { width: viewport.width, height: viewport.height }, hasTouch: phone, isMobile: phone });

    const list = (page: Page) => (phone ? page.getByRole('list', { name: 'Returns' }) : page.getByRole('table', { name: 'Returns' }));
    const rowFor = (page: Page, name: string) => list(page).getByRole(phone ? 'listitem' : 'row').filter({ hasText: name });
    const chips = (page: Page) => page.getByRole('group', { name: 'Which returns to show' });
    const shown = (page: Page) => list(page).getByRole('link').count();

    test('reads each return’s next step, due date and who has it', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      await expect(rowFor(page, 'Bea Naputi')).toContainText('Waiting for W-2');
      await expect(rowFor(page, 'Bea Naputi')).toContainText('Late · Apr 15, 2026');
      await expect(rowFor(page, 'Bea Naputi')).toContainText('2025 1040');
      // Filed on time and owing: same old due date, never called late.
      await expect(rowFor(page, 'Mina Toves')).toContainText('Ready for pickup. Mina owes $250');
      await expect(rowFor(page, 'Mina Toves')).not.toContainText('Late');
      await expect(rowFor(page, 'Ana Mendiola')).toContainText('2026 Letter');
      await expect(page.getByLabel('Status for Mina Toves, 2025 1040').filter({ visible: true })).toHaveValue('7');
      await expect(page.getByLabel('Person assigned to Bea Naputi, 2025 1040').filter({ visible: true })).toHaveValue('4');
      // Late first, then by due date, with no due date last.
      await expect(list(page).getByRole('link').first()).toHaveText('Bea Naputi');
      await expect(list(page).getByRole('link').last()).toHaveText('Tomas Reyes');
      expect(await sidewaysScroll(page)).toBe(0);
      await rowFor(page, 'Bea Naputi').getByRole('link').click();
      await expect(page).toHaveURL(/\/tax\/returns\/1$/);
    });

    test('changes a return’s status and person in one pick each, and keeps the row in place', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns');
      await expect(rowFor(page, 'Nico Borja')).toBeVisible();
      const before = await list(page).getByRole('link').allTextContents();
      const status = page.getByLabel('Status for Nico Borja, 2026 1040').filter({ visible: true });
      await status.scrollIntoViewIfNeeded();
      const top = async () => Math.round((await status.boundingBox())?.y ?? -1);
      const place = await top();
      await status.selectOption('3');
      await expect(page.getByText('Nico Borja moved to In Preparation.')).toBeVisible();
      await expect(status).toHaveValue('3');
      await expect(rowFor(page, 'Nico Borja')).toContainText('Prepare the return');
      // The message doesn't push the list around.
      expect(await top()).toBe(place);
      const who = page.getByLabel('Person assigned to Nico Borja, 2026 1040').filter({ visible: true });
      await who.selectOption('6');
      await expect(page.getByText('Nico Borja assigned to June Perez.')).toBeVisible();
      await expect(who).toHaveValue('6');
      expect(await list(page).getByRole('link').allTextContents()).toEqual(before);
      expect(state.moves).toEqual([{ tax_workflow_stage_id: 3, ...NO_EMAIL }, { tax_return: { assigned_to_id: 6 } }]);
      await expect(chips(page).getByRole('button', { name: 'In Preparation 4' })).toBeAttached();
    });

    test('a refused move says why in plain words and changes nothing', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      const review = page.getByLabel('Status for Kai Lujan, 2026 1040').filter({ visible: true });
      // Far down the page on a phone, the message still shows where the person is looking.
      await review.scrollIntoViewIfNeeded();
      await review.selectOption('6');
      await expect(page.getByText('A reviewer needs to approve this first. Kai Lujan stayed in In Preparation.')).toBeVisible();
      await expect(review).toHaveValue('3');
      // The message is on screen, and so is the row it is about.
      await expect(page.getByText(/A reviewer needs to approve this first/)).toBeInViewport({ ratio: 1 });
      await expect(review).toBeInViewport();
      const sign = page.getByLabel('Status for Jesus Landscaping LLC, 2026 1120S').filter({ visible: true });
      await sign.selectOption('6');
      await expect(page.getByText(/needs the taxpayer’s signature marked Signed or Waived before moving to Filing/)).toBeVisible();
      await expect(sign).toHaveValue('5');
      expect(await sidewaysScroll(page)).toBe(0);
    });

    test('asks who should review before sending a return to review', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns');
      await page.getByLabel('Status for Kai Lujan, 2026 1040').filter({ visible: true }).selectOption('4');
      const dialog = page.getByRole('dialog', { name: 'Who should review this return?' });
      await dialog.getByLabel('Reviewer (optional)').selectOption('4');
      await dialog.getByRole('button', { name: 'Send to In Review' }).click();
      await expect(page.getByText('Sent Kai Lujan to In Review for Tina Flores.')).toBeVisible();
      expect(state.moves).toEqual([{ tax_workflow_stage_id: 4, ...NO_EMAIL }, { tax_return: { reviewed_by_id: 4 } }]);
    });

    test('every chip opens a list as long as its count, on one line that scrolls sideways', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      await expect(chips(page).getByRole('button', { name: 'All open 15' })).toHaveAttribute('aria-pressed', 'true');
      const names = await chips(page).locator('button[aria-pressed]').allInnerTexts();
      expect(names.map((name) => name.replace(/\s+/g, ' ').trim())).toEqual([
        'All open 15', 'Late 3', 'Due in 3 weeks 2', 'Mine 3', 'To review 1', 'Nobody has it 3', 'Owes us 2',
        'Intake Received 2', 'Documents Pending 5', 'In Preparation 3', 'In Review 2', 'Ready to Sign 1', 'Filing 1', 'Ready for Pickup 1', 'Complete 1',
      ]);
      const layout = await chips(page).evaluate((element) => ({
        lines: new Set(Array.from(element.children).map((child) => { const box = child.getBoundingClientRect(); return Math.round(box.top + box.height / 2); })).size,
        scrolls: element.scrollWidth > element.clientWidth,
      }));
      expect(layout).toEqual({ lines: 1, scrolls: true });

      for (const name of names.map((text) => text.replace(/\s+/g, ' ').trim())) {
        const all = chips(page).getByRole('button', { name: 'All open 15' });
        await all.click();
        await expect(all).toHaveAttribute('aria-pressed', 'true');
        const chip = chips(page).getByRole('button', { name, exact: true });
        await chip.click();
        await expect(chip).toHaveAttribute('aria-pressed', 'true');
        await expect.poll(() => shown(page), { message: name }).toBe(Number(name.match(/\d+$/)?.[0]));
        expect(await sidewaysScroll(page)).toBe(0);
      }
      // The link the last chip made is the same list after a reload, with its chip in view.
      await expect(page).toHaveURL(/stage=8/);
      await page.reload();
      await expect(chips(page).getByRole('button', { name: 'Complete 1' })).toBeInViewport();
      // A status narrows the work already picked.
      await page.goto('/tax/returns?assigned=none');
      await chips(page).getByRole('button', { name: 'Documents Pending 1' }).click();
      await expect.poll(() => shown(page)).toBe(1);
      await expect(rowFor(page, 'Guerrero Trading LLC')).toBeVisible();
    });

    test('finds a return by name, business or phone, and offers finished ones', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      const search = page.getByRole('searchbox', { name: 'Search returns' });
      await search.fill('671-555-0004');
      await expect.poll(() => shown(page)).toBe(1);
      await expect(rowFor(page, 'Mina Toves')).toBeVisible();
      await search.fill('fitness');
      await expect(rowFor(page, 'Salas Fitness LLC')).toBeVisible();
      await search.fill('camacho');
      await expect(page.getByRole('heading', { name: 'No open returns match' })).toBeVisible();
      await page.getByRole('button', { name: 'Show 1 finished' }).click();
      await expect(rowFor(page, 'Rosa Camacho')).toBeVisible();
      await expect(page).toHaveURL(/q=camacho&state=finished$/);
    });

    test('a very long client name stays inside its row', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      const item = rowFor(page, LONG_NAME);
      await expect(item).toBeVisible();
      expect(await sidewaysScroll(page)).toBe(0);
      const box = await item.boundingBox();
      expect(box && box.x + box.width).toBeLessThanOrEqual(viewport.width);
      if (!phone) expect(box?.height).toBeLessThanOrEqual(46);
    });

    test('pages through 1,000 returns', async ({ page }) => {
      const state = await mockApi(page, Array.from({ length: 1000 }, (_, index) => row(index + 1, `Sample Client ${String(index + 1).padStart(4, '0')}`, 1 + (index % 7), 'Prepare the return')));
      await page.goto('/tax/returns');
      await expect(page.getByText('1–50 of 1000')).toBeVisible();
      expect(await shown(page)).toBe(50);
      await expect(chips(page).getByRole('button', { name: 'All open 1000' })).toBeVisible();
      await page.getByRole('button', { name: 'Next page' }).click();
      await expect(page.getByText('51–100 of 1000')).toBeVisible();
      await expect(rowFor(page, 'Sample Client 0051')).toBeVisible();
      await page.goto('/tax/returns?page=20');
      await expect(page.getByText('951–1000 of 1000')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Next page' })).toBeDisabled();
      // One request a page: the counts come with the list.
      expect(state.lists.length).toBeLessThanOrEqual(6);
      expect(state.lists.every((params) => params.get('counts') === 'true' && params.get('per_page') === '50')).toBe(true);
    });

    if (phone) {
      test('everything you tap is at least 44px tall', async ({ page }) => {
        await mockApi(page);
        await page.goto('/tax/returns');
        await expect(rowFor(page, 'Bea Naputi')).toBeVisible();
        const small = await page.locator('main button, main a[href], main select, main input[type="search"], main label').evaluateAll((elements) => elements
          .filter((element) => (element as HTMLElement).offsetParent !== null && getComputedStyle(element).display !== 'inline')
          .filter((element) => (element as HTMLElement).offsetHeight < 44 || (element as HTMLElement).offsetWidth < 44)
          .map((element) => `${element.getAttribute('aria-label') ?? element.textContent} ${(element as HTMLElement).offsetWidth}x${(element as HTMLElement).offsetHeight}`));
        expect(small).toEqual([]);
      });
    } else {
      test('fits 14 returns on the first screen, one line each', async ({ page }) => {
        await mockApi(page);
        await page.goto('/tax/returns');
        await expect(rowFor(page, 'Bea Naputi')).toBeVisible();
        const fits = await list(page).locator('tbody tr').evaluateAll((rows) => rows.filter((element) => element.getBoundingClientRect().bottom <= window.innerHeight).length);
        expect(fits).toBeGreaterThanOrEqual(14);
        // The page's font comes from the internet and the stand-in is wider, so
        // what's cut off can only be checked once the real one is here.
        const font = await page.waitForFunction(() => [...document.fonts].some((face) => /Source Sans 3/.test(face.family) && face.status === 'loaded'), undefined, { timeout: 5_000 })
          .then(() => true, () => false);
        test.skip(!font, 'The page font did not load, so text widths can’t be checked');
        // The next step is why people open this page: the design's own examples fit.
        const cut = await list(page).locator('tbody tr').evaluateAll((rows) => rows
          .flatMap((element) => [element.children[3], ...Array.from(element.querySelectorAll('select'))] as HTMLElement[])
          .filter((element) => element.scrollWidth > element.clientWidth).map((element) => element.textContent));
        expect(cut).toEqual(['Waiting for W-2, 1099-INT, 1099-NEC, Photo ID']);
      });

      test('tabs through the row and keeps focus after changing the status', async ({ page }) => {
        await mockApi(page);
        await page.goto('/tax/returns');
        const link = rowFor(page, 'Nico Borja').getByRole('link');
        await link.focus();
        await page.keyboard.press('Tab');
        const status = page.getByLabel('Status for Nico Borja, 2026 1040').filter({ visible: true });
        await expect(status).toBeFocused();
        await status.selectOption({ label: 'In Preparation' });
        await expect(page.getByText('Nico Borja moved to In Preparation.')).toBeVisible();
        await expect(status).toBeEnabled();
        await expect(status).toBeFocused();
        await page.keyboard.press('Tab');
        await expect(page.getByLabel('Person assigned to Nico Borja, 2026 1040').filter({ visible: true })).toBeFocused();
      });
    }

    test('pictures', async ({ page }) => {
      test.skip(!process.env.E2E_EVIDENCE_DIR, 'Only when making pictures for a pull request');
      const shot = (name: string) => page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/list-${name}-${viewport.width}.png`, animations: 'disabled' });
      await mockApi(page);
      await page.goto('/tax/returns');
      await expect(rowFor(page, 'Bea Naputi')).toBeVisible();
      await page.evaluate(() => document.fonts.ready);
      await shot('returns');
      if (process.env.E2E_EVIDENCE_PHASE === 'before') return;
      await page.goto('/tax/returns?due=late');
      await expect.poll(() => shown(page)).toBe(3);
      await shot('late');
      await page.goto('/tax/returns');
      const refused = page.getByLabel('Status for Kai Lujan, 2026 1040').filter({ visible: true });
      await refused.scrollIntoViewIfNeeded();
      await refused.selectOption('6');
      await expect(page.getByText(/A reviewer needs to approve this first/)).toBeVisible();
      await shot('refused-move');
      await page.goto('/tax/returns?year=2025');
      await page.getByRole('button', { name: /More filters/ }).click();
      await shot('more-filters');
      await page.goto('/tax/returns?q=nobody-here');
      await expect(page.getByRole('heading', { name: 'No returns match' })).toBeVisible();
      await shot('empty');
    });
  });
}

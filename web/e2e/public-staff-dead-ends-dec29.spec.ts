import { expect, test, type Page, type Route } from '@playwright/test';

// Staff dead ends found in the Dec 29 blind tests. Every name, amount and
// company here is made up. CAPTURE_EVIDENCE=1 writes screenshots to
// EVIDENCE_DIR with CAPTURE_PREFIX (default after-).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? 'test-results/evidence';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const CAPTURE_ONLY = process.env.CAPTURE_ONLY?.split(',');
// "before-" runs against the old screens only to take pictures, so checks there are soft.
const check = PREFIX === 'before-' ? expect.soft : expect;
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 800 }];

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  if (CAPTURE_ONLY && !CAPTURE_ONLY.includes(`${width}-${name}`)) return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage, animations: 'disabled' });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const PEOPLE = ['Casey Example', 'Jordan Sample', 'Riley Placeholder', 'Morgan Test', 'Avery Demo', 'Quinn Fixture'];
const employees = PEOPLE.map((name, index) => {
  const [first_name, last_name] = name.split(' ');
  return { id: 70 + index, company_id: 1, first_name, last_name, employment_type: 'hourly', pay_rate: 12 + index, status: 'active', pay_frequency: 'biweekly' };
});
const draftRun = {
  id: 7, company_id: 1, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-01', status: 'draft',
  cycle: 'regular', run_purpose: 'regular', payroll_items: [],
};

type Extra = (path: string, route: Route) => Promise<boolean> | boolean;
async function baseRoutes(page: Page, extra?: Extra, user: Record<string, unknown> = {}, company: Record<string, unknown> = {}) {
  page.on('console', message => { if (message.type() === 'error') console.log(`console error: ${message.text()}`); });
  await page.route('**/api/v1/**', async route => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    if (extra && await extra(path, route)) return;
    if (path.endsWith('/client_inbox/pay_period_readiness')) return json(route, { data: [], meta: { lead_days: 5 } });
    if (path.endsWith('/cable_ticket')) return json(route, { error: 'Live updates unavailable in this fixture' }, 403);
    if (path.endsWith('/comparison')) return json(route, { error: 'No earlier payday in this fixture' }, 404);
    if (path.endsWith('/tax_year_readiness')) return json(route, { verified_years: [2026, 2027], warnings: [] });
    if (path.endsWith('/auth/me')) {
      const { entitlements, ...identity } = user;
      return json(route, { user: { id: 1, name: 'Review Admin', email: 'review@example.test', role: 'admin', organization_id: 1, company_id: 1,
        assigned_company_ids: [1], capabilities: ['payroll_operations'], ...identity }, entitlements });
    }
    if (path.endsWith('/companies')) {
      return json(route, { companies: [{ id: 1, organization_id: 1, name: 'First client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly', ...company }],
        can_manage_clients: true, can_switch_company: false, current_company_id: 1 });
    }
    if (/\/companies\/\d+$/.test(path)) return json(route, { company: { id: 1, name: 'First client' } });
    if (path === '/admin/pay_periods/7') return json(route, { pay_period: draftRun });
    if (path === '/admin/employees') return json(route, { data: employees, meta: { current_page: 1, total_pages: 1, total_count: employees.length, per_page: 100 } });
    if (path.endsWith('/checks')) return json(route, { checks: [], meta: { total: 0 } });
    if (path.endsWith('/non_employee_checks')) return json(route, { non_employee_checks: [] });
    if (path.endsWith('/supplemental_pay_periods')) return json(route, { supplemental_pay_periods: [] });
    if (path.endsWith('/timecards')) return json(route, []);
    if (path.endsWith('/payroll_field_inputs')) return json(route, { payroll_field_inputs: { fields: [], assignments: [] } });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 50 } });
  });
}

// Where the focused box is, and where the fixed name cell in its row ends.
async function focusedBoxClearOfNames(page: Page) {
  return page.evaluate(() => {
    const active = document.activeElement as HTMLElement;
    const box = active.getBoundingClientRect();
    const row = active.closest('tr');
    const names = row?.querySelector('[data-sticky-left]')?.getBoundingClientRect();
    const scroller = active.closest('table')?.parentElement?.getBoundingClientRect();
    const head = active.closest('table')?.querySelector('thead')?.getBoundingClientRect();
    return {
      tag: active.tagName,
      label: active.getAttribute('aria-label'),
      clearOfNames: Boolean(names) && box.left >= names!.right,
      insideRight: Boolean(scroller) && box.right <= scroller!.right,
      belowTitles: Boolean(head) && box.top >= head!.bottom,
    };
  });
}

// The cell actually drawn at the middle of a title is that title.
async function titleOnTop(page: Page, name: string) {
  return page.locator('thead th', { hasText: name }).first().evaluate(th => {
    const r = th.getBoundingClientRect();
    const hit = document.elementFromPoint(r.left + 24, r.top + r.height / 2);
    return Boolean(hit && th.contains(hit));
  });
}

test.describe('hours table at 1280', () => {
  test.beforeEach(async ({ page }) => { await page.setViewportSize({ width: 1280, height: 800 }); });

  test('a focused hours box is never under the fixed name column, and Employee stays on top', async ({ page }) => {
    await baseRoutes(page);
    await page.goto('/companies/1/pay-runs/7/work');
    const overtime = page.getByRole('textbox', { name: /Overtime/ }).first();
    await expect(overtime).toBeVisible();
    await overtime.click();
    await page.keyboard.press('Tab');
    check(await focusedBoxClearOfNames(page)).toMatchObject({ clearOfNames: true, insideRight: true, belowTitles: true });
    await page.keyboard.press('Shift+Tab');
    await expect(overtime).toBeFocused();
    check(await focusedBoxClearOfNames(page)).toMatchObject({ clearOfNames: true, insideRight: true, belowTitles: true });
    // The table has slid sideways; the Employee title is still the one drawn over the names.
    check(await titleOnTop(page, 'Employee')).toBe(true);
    await shot(page, 'hours-shift-tab', 1280);

    // Focus that comes from the page (after an error, or Enter pay) also lands in view.
    await page.locator('table').first().evaluate(table => { table.parentElement!.scrollLeft = table.parentElement!.scrollWidth; });
    await page.getByRole('textbox', { name: /Regular/ }).nth(2).evaluate(input => (input as HTMLInputElement).focus());
    await check.poll(() => focusedBoxClearOfNames(page)).toMatchObject({ clearOfNames: true, insideRight: true });
    // Scrolled down, the Employee title stays over its column and above the rows.
    await page.locator('table').first().evaluate(table => { table.parentElement!.scrollTop = 200; });
    await page.getByRole('textbox', { name: /Overtime/ }).nth(1).evaluate(input => (input as HTMLInputElement).focus());
    await check.poll(() => focusedBoxClearOfNames(page)).toMatchObject({ clearOfNames: true, belowTitles: true });
    check(await titleOnTop(page, 'Employee')).toBe(true);
  });
});

test('the hours table on a phone shows each person as a card', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await baseRoutes(page);
  await page.goto('/companies/1/pay-runs/7/work');
  await expect(page.getByText('Casey Example').first()).toBeVisible();
  await page.getByRole('textbox', { name: /Overtime/ }).first().focus();
  await shot(page, 'hours-shift-tab', 390);
});

// ── Items 2 and 3: approving sends to the client, and who records a client's yes ──
const items = PEOPLE.slice(0, 2).map((name, index) => ({
  id: 30 + index, employee_id: 70 + index, employee_name: name, company_id: 1, employment_type: 'hourly', pay_rate: 12,
  hours_worked: 80, overtime_hours: 0, gross_pay: 960, net_pay: 860, total_deductions: 100, withholding_tax: 50,
  check_status: null, effective_payment_delivery_method: 'paper_check',
}));
const review = { id: 91, revision: 2, status: 'pending', published_at: '2026-12-28T05:00:00Z', checksum_short: 'a1b2c3',
  acknowledgement: 'I approve this payroll.', generated_at: '2026-12-28T05:00:00Z' };
const runWith = (extra: Record<string, unknown>) => ({ ...draftRun, payroll_items: items, client_payroll_approval_required: true, ...extra });

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`sending to the client at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });

    test('the approve button says it also sends to the client', async ({ page }) => {
      await baseRoutes(page, path => path === '/admin/pay_periods/7' && false);
      await page.route('**/api/v1/admin/pay_periods/7', route => json(route, { pay_period: runWith({ status: 'calculated' }) }));
      await page.goto('/companies/1/pay-runs/7/work');
      const approve = page.getByRole('button', { name: 'Approve and send to client' }).first();
      await check(approve).toBeVisible({ timeout: 15_000 });
      // The whole label must fit in the header button, phone included.
      const fits = await approve.evaluate(el => el.scrollWidth <= el.clientWidth + 1
        && el.getBoundingClientRect().right <= window.innerWidth);
      check(fits).toBe(true);
      await shot(page, 'approve-and-send', width);
    });

    test('after approving, the status says whose approval is done, and a non-admin learns who can record a yes', async ({ page }) => {
      await baseRoutes(page, undefined, { role: 'accountant' });
      await page.route('**/api/v1/admin/pay_periods/7', route => json(route, { pay_period: runWith({ status: 'approved', payroll_review: review,
        can_override_client_approval: false, can_record_client_approval: false }) }));
      await page.goto('/companies/1/pay-runs/7/work');
      await check(page.getByLabel('Payroll status and attention')).toContainText(/Waiting for the client to approve.*Approved by your firm/);
      await check(page.getByText('Did the client say yes by phone or email? You can’t record it yourself. Ask your firm admin.')).toBeVisible();
      await check(page.getByRole('link', { name: 'See the client approval status' }).first()).toBeVisible();
      await shot(page, 'waiting-for-client-staff', width);
      await page.locator('#payroll-client-review').scrollIntoViewIfNeeded();
      await shot(page, 'waiting-for-client-staff-card', width);
    });

    test('a firm admin sees when to use each way of recording the client’s yes', async ({ page }) => {
      await baseRoutes(page);
      await page.route('**/api/v1/admin/pay_periods/7', route => json(route, { pay_period: runWith({ status: 'approved', payroll_review: review,
        can_override_client_approval: true, can_record_client_approval: true }) }));
      await page.goto('/companies/1/pay-runs/7/work');
      await page.locator('#payroll-client-review').scrollIntoViewIfNeeded();
      const card = page.locator('#payroll-client-review');
      const phoneApproval = card.getByText(/Use this when the client said yes by phone or in person/);
      await check(phoneApproval).toBeVisible();
      await check(card.getByText(/Use this when a client manager with a portal login said yes in writing/)).toBeVisible();
      if (PREFIX !== 'before-') await phoneApproval.scrollIntoViewIfNeeded();
      await shot(page, 'waiting-for-client-admin', width);
    });
  });
}

// ── Item 4: Inbox counts and list agree ──
const waitingOnClient = [
  { id: 'payroll_review:91', kind: 'payroll_review', company_id: 1, company_name: 'First client', title: 'Payroll Dec 21, 2026 – Jan 3, 2027', detail: "Sent for the client's approval", since: '2027-01-04T05:00:00Z', pay_period_id: 7 },
];
const handledRow = { id: 4, key: 'payroll_review:4', company_id: 1, company_name: 'First client', kind: 'payroll_review', title: 'Payroll changes requested · Dec 14–27, 2026',
  activity_at: '2026-12-27T05:00:00Z', unread: false, waiting: false, sender_name: 'Pat Client', pay_period_id: 7, state: 'changes_requested',
  state_label: 'Changes requested · Handled: the payroll was sent to the client again', handled_at: '2026-12-28T05:00:00Z' };
const unreadRow = { id: 9, key: 'message:9', company_id: 1, company_name: 'First client', kind: 'message', title: 'Question about the change',
  activity_at: '2026-12-28T06:00:00Z', unread: true, waiting: false, sender_name: 'Pat Client' };
const inboxRoutes: Extra = (path, route) => {
  const query = new URL(route.request().url()).searchParams;
  const status = query.get('status');
  if (path === '/admin/client_inbox/counts') {
    return json(route, { data: { unread_count: 1, unread_not_waiting: 1, waiting_count: 0, unread_messages: 1, unread_documents: 0, pending_changes: 0 },
      waiting_on_client: query.get('include_waiting_on_client') === 'true' ? waitingOnClient : undefined }).then(() => true);
  }
  if (path === '/admin/client_inbox') {
    const data = status === 'unread' ? [unreadRow] : status === 'handled' || status === 'all' ? [unreadRow, handledRow] : [];
    return json(route, { data, meta: { next_cursor: null, per_page: 25 } }).then(() => true);
  }
  return false;
};

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test(`the Inbox says where the unread item is and what waits on a client at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await baseRoutes(page, inboxRoutes);
    await page.goto('/app/client-inbox');
    await expect(page.getByText('You’re caught up. No messages, files or requests are waiting on staff.')).toBeVisible();
    await check(page.getByText('1 unread item is already handled, so “Waiting on staff” doesn’t list it.')).toBeVisible();
    const waiting = page.getByRole('button', { name: /Payroll Dec 21, 2026 – Jan 3, 2027/ });
    await check(waiting).toBeVisible();
    if (width === 1280 && PREFIX !== 'before-') await waiting.scrollIntoViewIfNeeded();
    await shot(page, 'inbox-waiting', width, true);
    await page.goto('/app/client-inbox?status=handled');
    await check(page.getByText(/Handled: the payroll was sent to the client again · Dec 28, 2026/)).toBeVisible();
    await shot(page, 'inbox-handled', width, true);
    if (PREFIX === 'before-') return;
    await page.goto('/app/client-inbox');
    await page.getByRole('button', { name: 'Show unread' }).click();
    await expect(page.getByText('Question about the change')).toBeVisible();
  });
}

// ── Item 5: Users & access row actions ──
const userRow = (id: number, name: string, extra: Record<string, unknown> = {}) => ({
  id, name, email: `${name.toLowerCase().replace(/[^a-z]+/g, '.')}@example.test`, role: 'accountant', active: true, invitation_pending: true,
  can_reset_two_step: true, can_recover_clerk_invitation: true, assigned_company_ids: [1], assigned_companies: [{ id: 1, name: 'First client' }],
  last_active_at: '2026-12-28T05:00:00Z', created_at: '2026-01-01', updated_at: '2026-01-01', ...extra,
});
const users = [userRow(11, 'Jordan Sample-Placeholder'), userRow(12, 'Riley Example'), userRow(13, 'Quinn Fixture', { role: 'manager' })];
const usersRoutes: Extra = (path, route) => {
  if (path === '/admin/users') return json(route, { data: users }).then(() => true);
  return false;
};

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test(`every row action on Users & access is readable and reachable at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await baseRoutes(page, usersRoutes, { role: 'org_admin', capabilities: ['payroll_operations', 'manage_users'] });
    await page.goto('/settings/users');
    await expect(page.getByText('Riley Example').filter({ visible: true }).first()).toBeVisible();
    // On a phone the rarer actions sit under each person's More; open them all to measure.
    for (const more of await page.getByLabel(/^More actions for /).filter({ visible: true }).all()) await more.click();
    const report = await page.evaluate(() => {
      const visible = (el: Element) => (el as HTMLElement).offsetParent !== null;
      const problems: string[] = [];
      const buttons = Array.from(document.querySelectorAll('main button')).filter(visible)
        .filter(button => /Reset two-step|Recover login|Activity|Edit|Resend|Deactivate|Delete|Client management/.test(button.textContent ?? button.getAttribute('aria-label') ?? ''));
      for (const button of buttons) {
        const r = button.getBoundingClientRect();
        // Clipped by any scrolling box it sits in, or by the window.
        for (let box = button.parentElement; box; box = box.parentElement) {
          const style = getComputedStyle(box);
          if (!/(auto|scroll|hidden)/.test(style.overflowX)) continue;
          const b = box.getBoundingClientRect();
          if (r.left < b.left - 1 || r.right > b.right + 1) problems.push(`${button.textContent?.trim()} cut off`);
        }
        if (r.right > window.innerWidth + 1) problems.push(`${button.textContent?.trim()} off screen`);
        if (!(button.textContent ?? '').trim()) problems.push(`${button.getAttribute('aria-label')} has no visible words`);
      }
      return { count: buttons.length, problems: Array.from(new Set(problems)) };
    });
    expect(report.count).toBeGreaterThan(8);
    check(report.problems).toEqual([]);
    if (width === 1280) {
      const person = page.getByRole('rowgroup', { name: 'Riley Example' });
      await check(person.getByRole('row').first()).toHaveCSS('border-bottom-width', '0px');
      await check(person.getByRole('row').nth(1)).toHaveCSS('border-top-width', '0px');
    }
    await shot(page, 'users-access', width, true);
    if (width === 1280 && PREFIX !== 'before-') {
      const person = page.getByRole('rowgroup', { name: 'Riley Example' });
      await person.getByRole('button', { name: 'Edit', exact: true }).click();
      await expect(page.getByRole('dialog', { name: 'Edit access for Riley Example' }).getByText('Payroll clients for')).toBeVisible();
      await page.keyboard.press('Escape');
      await expect(person.getByRole('row').nth(1)).toHaveCSS('border-bottom-width', '0px');
    }
  });
}

for (const viewport of VIEWPORTS) {
  const { width, height } = viewport;
  test(`access editor keeps Save in view through a long client list at ${width}px`, async ({ page }) => {
    const companies = Array.from({ length: 16 }, (_, index) => ({
      id: index + 1, organization_id: 1, name: `Demo client ${String(index + 1).padStart(2, '0')}`,
      active: true, payroll_environment: 'live', pay_frequency: 'biweekly',
    }));
    const viewer = userRow(11, 'Demo Portal Viewer', { role: 'client', client_access_level: 'viewer' });
    await page.setViewportSize(viewport);
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await baseRoutes(page, (path, route) => {
      if (path === '/companies') return json(route, { companies, current_company_id: 1 }).then(() => true);
      if (path === '/admin/users') return json(route, { data: [viewer] }).then(() => true);
      return false;
    }, { role: 'org_admin', capabilities: ['payroll_operations', 'manage_users'] });
    await page.goto('/settings/users');
    const edit = page.getByRole('group', { name: 'Actions for Demo Portal Viewer' }).getByRole('button', { name: 'Edit', exact: true });
    await edit.click();
    await expect(page.getByRole('checkbox', { name: /Demo client 16/ })).toBeAttached();
    await shot(page, 'users-edit', width);
    if (PREFIX === 'before-') return;

    const editor = page.getByRole('dialog', { name: 'Edit access for Demo Portal Viewer' });
    const save = editor.getByRole('button', { name: 'Save' });
    const cancel = editor.getByRole('button', { name: 'Cancel' });
    await expect(editor.getByLabel('Name', { exact: true })).toBeFocused();
    expect(await editor.evaluate(node => node.closest('table') === null)).toBe(true);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBe(0);
    // Measure with the same fonts before and after scrolling.
    await page.evaluate(async () => { await document.fonts.ready; });
    const initialSave = await save.boundingBox();
    await expect(save).toBeInViewport({ ratio: 1 });
    await expect(cancel).toBeInViewport({ ratio: 1 });
    expect(initialSave!.y + initialSave!.height).toBeLessThanOrEqual(height);

    const first = editor.getByRole('checkbox', { name: /Demo client 01/ });
    const last = editor.getByRole('checkbox', { name: /Demo client 16/ });
    expect((await first.boundingBox())?.x).toBe((await last.boundingBox())?.x);
    await last.scrollIntoViewIfNeeded();
    await last.check();
    await expect(last).toBeChecked();
    await expect(save).toBeInViewport({ ratio: 1 });
    await expect(cancel).toBeInViewport({ ratio: 1 });
    expect(await save.boundingBox()).toEqual(initialSave);

    await page.mouse.click(2, 2);
    await expect(last).toBeChecked();
    await page.keyboard.press('Escape');
    await expect(editor).toHaveCount(0);
    await expect(edit).toBeFocused();
    await edit.press('Enter');
    await expect(last).not.toBeChecked();
    await cancel.click();
    await expect(edit).toBeFocused();
  });
}

// ── Item 6: letting a client send files ──
const profileEntry = { storage: 'option', what: 'What it does.', example: 'Example.', effect: 'Effect.', requires: [] };
const profileVersion = { id: 1, version: 1, effective_on: '2026-12-01', ends_on: null, persisted: true, reason: null, offering: 'payroll_portals',
  hours_source: 'manual', intake_adapter: null, client_portal_enabled: true, employee_portal_enabled: false, options: { tips: { default: 'paid_in_check' } } };
const operatingProfile = {
  client_name: 'First client', as_of: '2026-12-29', lock_version: 1, effective: profileVersion, history: [profileVersion],
  catalog: [{ ...profileEntry, id: 'tips.default', label: 'Tips default', section: 'intake', type: 'enum', default: 'paid_in_check', allowed: ['paid_in_check', 'already_paid_out'] }],
  editable_keys: ['tips.default'], locked_keys: [], available_effective_dates: ['2026-12-14'], offering_presets: {}, connected_source_active: false,
  payroll_intake_source_types: ['cornerstone_workbook'],
};
const workbookOff = { client_portal_enabled: true, portal_payroll_files_enabled: false, payroll_intake_source_types: ['cornerstone_workbook'], payroll_intake_primary_portal_source: null,
  payroll_intake_adapters: [{ key: 'cornerstone_workbook', label: 'Cornerstone payroll workbook', source_label: 'Workbook', portal: { submittable: true } }] };
const profileRoutes: Extra = (path, route) => {
  if (path.endsWith('/operating_profile')) return json(route, operatingProfile).then(() => true);
  if (path.endsWith('/module_switches')) return json(route, { guam_today: '2026-12-29', practice_copy: false, modules: [] }).then(() => true);
  if (path === '/admin/payroll_submission_periods') return json(route, { data: [], meta: { derives_from_schedule: false } }).then(() => true);
  return false;
};

test('staff without Client management see who can turn on file sending', async ({ page }) => {
  await baseRoutes(page, profileRoutes, { role: 'accountant' }, { ...workbookOff, client_capabilities: ['payroll_operations'] });
  await page.goto('/companies/1/operating-profile');
  const card = page.locator('#client-can-do');
  await expect(card.getByText(/A firm admin, a manager, or someone with Client management access/)).toBeVisible();
  await expect(card.getByRole('link', { name: 'Turn on in Payroll file formats' })).toHaveCount(0);
  await page.goto('/companies/1/payroll-submissions');
  await expect(page.getByText(/A firm admin, a manager, or someone with Client management access/)).toBeVisible();
  await expect(page.getByRole('link', { name: /Turn on .*Send payroll files here/ })).toHaveCount(0);
});

test('a plan without the client portal keeps file sending off with a format selected', async ({ page }) => {
  await baseRoutes(page, profileRoutes, { role: 'org_admin', entitlements: { company_id: 1, organization_id: 1,
    organization_modules: [], enforcement_mode: 'enforced', company_modules: ['core.payroll'] } },
  { ...workbookOff, portal_payroll_files_enabled: true, payroll_intake_primary_portal_source: 'cornerstone_workbook' });
  await page.goto('/companies/1/operating-profile');
  const card = page.locator('#client-can-do');
  await expect(card.getByText('Off', { exact: true })).toBeVisible();
  await expect(card.getByText('The company’s plan doesn’t include the client portal.')).toBeVisible();
  await page.goto('/companies/1/payroll-submissions');
  await expect(page.getByText('The company’s plan doesn’t include the client portal.')).toBeVisible();
});

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`letting a client send files at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });

    test('How this client runs says near the top whether the client can send files, and what is missing', async ({ page }) => {
      await baseRoutes(page, profileRoutes, { role: 'org_admin' }, workbookOff);
      await page.goto('/companies/1/operating-profile');
      await expect(page.getByRole('heading', { name: 'How this client runs' })).toBeVisible();
      const card = page.locator('#client-can-do');
      await check(card.getByText('Send payroll files here')).toBeVisible();
      await check(card.getByText(/Choose which format the client sends \(Cornerstone payroll workbook\) as the Primary portal format\./)).toBeVisible();
      await check(card.getByRole('link', { name: 'Turn on in Payroll file formats' })).toHaveAttribute('href', '/settings/clients?edit=1#payroll-file-formats');
      await shot(page, 'operating-profile-files', width);
    });

    test('Pay period files links to the switch when it is off', async ({ page }) => {
      await baseRoutes(page, profileRoutes, { role: 'org_admin' }, workbookOff);
      await page.goto('/settings/payroll-submissions');
      await expect(page.getByRole('heading', { name: 'Pay period files' })).toBeVisible();
      const link = page.getByRole('link', { name: 'Turn on “Send payroll files here”' });
      await check(link).toBeVisible();
      await shot(page, 'pay-period-files-off', width);
      if (PREFIX === 'before-') return;
      await link.click();
      await expect(page).toHaveURL(/\/companies\/1\/operating-profile#client-can-do$/);
      await expect(page.locator('#client-can-do')).toBeInViewport();
    });

    test('page search jumps to the card even when the page and anchor are already open', async ({ page }) => {
      await baseRoutes(page, profileRoutes, { role: 'org_admin' }, workbookOff);
      await page.goto('/companies/1/operating-profile');
      await expect(page.getByRole('heading', { name: 'How this client runs' })).toBeVisible();
      const card = page.locator('#client-can-do');
      for (const query of ['send files', 'payroll files']) {
        await page.keyboard.press('Control+k');
        const search = page.getByRole('textbox', { name: 'Find a page or client' });
        await expect(search).toBeFocused();
        // The palette clears its box as it opens; type only once it has settled.
        await expect(search).toHaveValue('');
        await search.pressSequentially(query);
        await expect(search).toHaveValue(query);
        const result = page.getByRole('button', { name: /Let this client send payroll files/ });
        await check(result).toBeVisible();
        if (query === 'send files') await shot(page, 'search-send-files', width);
        if (PREFIX === 'before-') { await page.keyboard.press('Escape'); continue; }
        await result.click();
        await expect(page).toHaveURL(/#client-can-do$/);
        await expect(card).toBeInViewport();
        await expect(card).toBeFocused();
        await page.getByText('Tips default', { exact: true }).last().evaluate(el => el.scrollIntoView({ block: 'end' }));
      }
    });
  });
}

import { expect, test, type Page, type Route } from '@playwright/test';
import { retestBaseline, retestShot, retestViewport, retestWidths } from './helpers/retest-small-3-evidence';

// Piece 2b at 390 and 1280 px, every API call mocked with a made-up firm,
// restaurant and people. Replays round-1 jobs K1/K2: in approval-first mode a
// client manager asks for a raise with a start date, says someone left, and
// sees who has it next; staff see the request, what to check before
// approving, and "You can finish this on Jan 5".
//
// CAPTURE_EVIDENCE=1 writes screenshots to docs/evidence/client-people-requests/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/client-people-requests';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  // Let a dialog finish opening so the picture isn't half see-through.
  await page.evaluate(() => Promise.all(document.getAnimations()
    .filter((animation) => animation.effect?.getComputedTiming().iterations !== Infinity)
    .map((animation) => animation.finished.catch(() => undefined))));
  const demoLabel = name === 'staff-raise-jobs' ? await page.evaluateHandle(() => {
    const label = document.createElement('span');
    label.textContent = 'Demo data';
    label.style.cssText = 'position:fixed;right:8px;bottom:8px;z-index:10000;background:#172033;color:white;padding:3px 8px;border-radius:4px;font:12px system-ui;pointer-events:none';
    document.body.append(label);
    return label;
  }) : null;
  try {
    await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png` });
  } finally {
    await demoLabel?.evaluate(label => label.remove());
    await demoLabel?.dispose();
  }
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth
    && Array.from(document.querySelectorAll('main, [role="dialog"]')).every(element => element.scrollWidth <= element.clientWidth + 1))).toBe(true);
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', client_capabilities: [], client_management: true,
  employee_lifecycle_mode: 'approval_first', payroll_environment: 'live', test_workspace: false, practice_portal: false,
  workspace_can_write: true, workspace_write_permissions: null,
};

const worker = {
  id: 501, company_id: 97, first_name: 'Rowan', last_name: 'Fixture', employment_type: 'hourly', status: 'active',
  pay_rate: 15, pay_frequency: 'biweekly', payment_delivery_method: 'paper_check', department: { id: 3, name: 'Kitchen' },
  hire_date: '2026-01-05', termination_date: null,
};

async function mockClient(page: Page, state: { asked: unknown[]; waiting: unknown; history?: boolean; viewer?: boolean }): Promise<void> {
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, pay_stubs: [] }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: state.viewer ? 'viewer' : 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/employees/501', route => json(route, { data: {
    ...worker,
    people_requests: state.viewer ? undefined : { available: true, own_record: false, today: '2026-12-28', employee_lifecycle_mode: 'approval_first', waiting_request: state.waiting,
      main_rate: { label: 'Kitchen', other_rates: 1 }, not_started: false },
  } }));
  await page.route('**/api/v1/client/employee_change_requests/62', route => json(route, { data: appliedRaise }));
  await page.route(url => url.pathname === '/api/v1/client/employee_change_requests', route => {
    if (route.request().method() !== 'POST') {
      if (state.viewer) {
        const search = new URL(route.request().url()).searchParams;
        expect(search.get('status')).toBe('pending');
        expect(search.get('search')).toBe('Rowan Fixture');
        return json(route, { data: [
          { ...leaving, employee_id: 502, employee_name: 'Rowan Fixture' },
          { ...leaving, id: 81, employee_id: 501, employee_name: 'Rowan Fixture', requested_effective_on: '2026-12-25' },
        ], meta: { current_page: 1, total_pages: 1 } });
      }
      return json(route, state.history
        ? { data: [appliedRaise], meta: { current_page: 1, total_pages: 1, total_count: 1, profile_requests_enabled: false } }
        : { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0 } });
    }
    const body = route.request().postDataJSON();
    state.asked.push(body);
    state.waiting = { id: 60, kind: 'raise', from_employee_app: false, requested_by_name: 'Wren Example',
      created_at: '2026-12-28T02:00:00Z', requested_effective_on: body.requested_effective_on };
    return json(route, { data: { id: 60, status: 'pending', request_kind: 'update', people_request_kind: 'raise' },
      message: `${FIRM} now has Rowan's raise, starting Jan 11, 2027. They'll check it and put it on payroll. You'll see it on Rowan's page and in Change requests when it's done. There's nothing else you need to do.` }, 201);
  });
}

// A raise the client asked to start Dec 18 that staff put on payroll from Dec 29.
const appliedRaise = {
  id: 62, status: 'approved', request_kind: 'update', people_request_kind: 'raise', profile_address: false,
  employee_id: 501, employee_name: 'Rowan Fixture', requested_by_id: 41, requested_by_name: 'Wren Example',
  reviewed_by_name: 'Ari Example', request_notes: 'Asked for a raise starting Dec 18, 2026.', review_notes: null,
  created_at: '2026-12-28T01:00:00Z', reviewed_at: '2026-12-28T03:00:00Z', requested_effective_on: '2026-12-18',
  applied_effective_on: '2026-12-29', proposed_changes: { pay_rate: 18 }, original_values: { pay_rate: 15 },
};

const leaving = {
  id: 61, status: 'pending', request_kind: 'termination', people_request_kind: 'termination', profile_address: false,
  employee_id: 502, employee_name: 'Juniper Example', requested_by_id: 41, requested_by_name: 'Wren Example',
  request_notes: 'Moving to Saipan.', review_notes: null, created_at: '2026-12-28T02:00:00Z', reviewed_at: null,
  requested_effective_on: '2027-01-05', finish_on: '2027-01-05', can_review: true,
  proposed_changes: { last_day: '2027-01-05', reason_category: 'voluntary' }, original_values: { status: 'active' }, approval_warnings: [],
  approval_warnings_for: '2027-01-05',
};
const raise = {
  id: 60, status: 'pending', request_kind: 'update', people_request_kind: 'raise', profile_address: false,
  employee_id: 501, employee_name: 'Rowan Fixture', requested_by_id: 41, requested_by_name: 'Wren Example',
  request_notes: 'Asked for a raise starting Dec 18, 2026.', review_notes: null, created_at: '2026-12-28T01:00:00Z', reviewed_at: null,
  requested_effective_on: '2026-12-18', finish_on: null, can_review: true, proposed_compensation_effective_on: '2026-12-18',
  proposed_changes: { pay_rate: 18 }, original_values: { pay_rate: 15 }, approval_warnings_for: '2026-12-18',
  raise_plan: {
    revision: 'fixture-reviewed-jobs', main: { label: 'Hourly rate', from_cents: 1500, to_cents: 1800 },
    jobs: [
      { id: 4, label: 'Joint', from_cents: 1500, moves: true, selectable: true },
      { id: 5, label: 'Vacation', from_cents: 1500, moves: true, selectable: true },
      { id: 6, label: 'Delivery', from_cents: 2000, moves: false, selectable: true },
    ],
  },
  approval_warnings: [
    { code: 'finished_covers_part', key: 'finished_covers_part:7-committed:2026-12-18', message: 'The Dec 15–28, 2026 payroll is finished, so this raise can\'t start Dec 18, 2026. That payroll keeps the old pay. Approve it from Dec 29, 2026 instead (change Raise starts), and pay any back pay for Dec 18–28, 2026 as a separate line on the next payroll.' },
  ],
};

async function mockStaff(page: Page, state: { approvals: unknown[] }): Promise<void> {
  await page.route('**/api/v1/**', route => json(route, { data: [] }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 1, email: 'staff@tasa.example', name: 'Ari Example', role: 'manager', organization_id: 4, company_id: 97,
    assigned_company_ids: [97], capabilities: ['payroll_operations', 'manage_client_configuration'],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [{ ...company, client_capabilities: ['manage_client_configuration'] }], can_manage_clients: false,
    can_view_client_management: true, can_switch_company: false, current_company_id: 97,
  }));
  await page.route('**/api/v1/admin/employee_change_requests**', route => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/60/approve')) {
      state.approvals.push(route.request().postDataJSON());
      return json(route, { data: { ...raise, status: 'approved', reviewed_by_name: 'Ari Example', reviewed_at: '2026-12-28T03:00:00Z', message: "Rowan Fixture's raise is saved." } });
    }
    if (path.endsWith('/60')) {
      // Dec 29 is after the finished payroll, so nothing needs checking then.
      const typed = new URL(route.request().url()).searchParams.get('effective_on');
      return json(route, { data: typed ? { ...raise, approval_warnings: [], approval_warnings_for: typed } : raise });
    }
    if (path.endsWith('/61')) return json(route, { data: leaving });
    if (path.endsWith('/62')) return json(route, { data: { ...appliedRaise, can_review: false } });
    return json(route, { data: [leaving, raise, appliedRaise] });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`People requests at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('a client manager asks for a raise with a start date and sees who has it next', async ({ page }) => {
      const errors: string[] = [];
      page.on('pageerror', error => errors.push(error.message));
      const state = { asked: [] as unknown[], waiting: null as unknown };
      await mockClient(page, state);
      await page.goto('/companies/97/employees/501/overview');
      await expect(page.getByRole('heading', { name: 'Rowan Fixture' })).toBeVisible();
      if (!after) {
        await shot(page, 'client-person-page', viewport.width);
        return;
      }

      const card = page.getByText(`Ask ${FIRM} for a change`);
      await card.scrollIntoViewIfNeeded();
      await expect(page.getByRole('button', { name: 'Someone left' })).toBeVisible();
      await shot(page, 'client-person-page', viewport.width);
      await page.getByRole('button', { name: 'Ask for a raise' }).click();
      const dialog = page.getByRole('dialog', { name: 'Ask for a raise for Rowan Fixture' });
      await expect(dialog.getByText(`This goes to ${FIRM}. ${FIRM} has it next.`)).toBeVisible();
      await expect(dialog.getByText(`${FIRM} reviews jobs paid the same as Rowan's main rate and chooses which get the raise.`)).toBeVisible();
      const pay = dialog.getByLabel('New pay (per hour)');
      await pay.fill('18.50');
      // Phones get 16px fields so iOS doesn't zoom in when someone taps one.
      if (viewport.width < 640) expect(await pay.evaluate(element => getComputedStyle(element).fontSize)).toBe('16px');
      await dialog.getByLabel('New pay starts').fill('2027-01-11');
      await expect(dialog.getByText(`That's after today. ${FIRM} can approve it now, and the new pay starts on Jan 11, 2027.`)).toBeVisible();
      await expect(dialog.getByText(/What happens next:/)).toBeVisible();
      if (viewport.width < 640) await expect(dialog.getByRole('button', { name: `Send to ${FIRM}` })).toHaveCSS('min-height', '44px');
      await noSidewaysScroll(page);
      await shot(page, 'client-raise-form', viewport.width);
      await dialog.getByRole('button', { name: `Send to ${FIRM}` }).click();

      await expect(page.getByText(`${FIRM} now has Rowan's raise, starting Jan 11, 2027.`, { exact: false })).toBeVisible();
      await expect(page.getByText(`Wren Example asked ${FIRM} about a raise (for Jan 11, 2027) on Dec 28, 2026.`, { exact: false })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Ask for a raise' })).toHaveCount(0);
      expect(state.asked).toEqual([{ employee_id: 501, kind: 'raise', requested_effective_on: '2027-01-11', pay_rate: '18.50',
        expected_lifecycle_mode: 'approval_first' }]);
      await noSidewaysScroll(page);
      await shot(page, 'client-raise-sent', viewport.width);
      expect(errors).toEqual([]);
    });

    test("the client's history shows the date staff put a raise on payroll from", async ({ page }) => {
      const state = { asked: [] as unknown[], waiting: null as unknown, history: true };
      await mockClient(page, state);
      await page.goto('/companies/97/change-requests');
      test.skip(!after, 'main has no raise requests');
      if (viewport.width < 640) await page.getByRole('button', { name: 'View request' }).first().click();
      else await page.getByRole('row', { name: /Rowan Fixture/ }).first().click();
      await expect(page.getByText('Dec 29, 2026 (you asked for Dec 18, 2026)')).toBeVisible();
      await expect(page.getByText(/Done by Ari Example/)).toBeVisible();
      await page.getByText('Dec 29, 2026 (you asked for').scrollIntoViewIfNeeded();
      await noSidewaysScroll(page);
      await shot(page, 'client-raise-history', viewport.width);
    });

    test('a client manager says someone left, by keyboard', async ({ page }) => {
      const state = { asked: [] as unknown[], waiting: null as unknown };
      await mockClient(page, state);
      await page.goto('/companies/97/employees/501/overview');
      test.skip(!after, 'main has no form for this');
      const button = page.getByRole('button', { name: 'Someone left' });
      await button.focus();
      await page.keyboard.press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Rowan Fixture left' });
      await expect(dialog.getByLabel('Last day on payroll')).toHaveValue('2026-12-28');
      await dialog.getByLabel('Why did they leave? (optional)').selectOption({ label: 'Quit' });
      await expect(dialog.getByText(`${FIRM} takes Rowan off payroll after that day`, { exact: false })).toBeVisible();
      await shot(page, 'client-someone-left-form', viewport.width);
      await page.keyboard.press('Escape');
      await expect(button).toBeFocused();
    });

    test('staff see what to check before approving, and when a leaving can be finished', async ({ page }) => {
      const errors: string[] = [];
      page.on('pageerror', error => errors.push(error.message));
      const state = { approvals: [] as unknown[] };
      await mockStaff(page, state);
      await page.goto('/companies/97/client-change-requests');
      await expect(page.getByRole('heading', { name: 'Change requests' })).toBeVisible();
      if (!after) {
        await shot(page, 'staff-leaving', viewport.width);
        await page.getByRole(viewport.width < 640 ? 'button' : 'row', { name: /Rowan Fixture/ }).first().click();
        await expect(page.getByText('Raise starting Dec 18, 2026', { exact: true })).toBeVisible();
        await page.getByLabel(/Raise starts/).fill('2026-12-29');
        await expect(page.getByText(/That payroll keeps the old pay/)).toBeHidden();
        await page.getByText('Request #60').evaluate(element => element.scrollIntoView({ block: 'start' }));
        await shot(page, 'staff-raise-jobs', viewport.width);
        return;
      }

      await expect(page.getByText('Last day on payroll: Jan 5, 2027 · Why: Quit')).toBeVisible();
      await expect(page.getByText('You can finish this on Jan 5, 2027. It stays in your Inbox until then.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Approve', exact: true })).toBeDisabled();
      await page.getByText('You can finish this on').scrollIntoViewIfNeeded();
      await noSidewaysScroll(page);
      await shot(page, 'staff-leaving', viewport.width);

      await page.getByRole(viewport.width < 640 ? 'button' : 'row', { name: /Rowan Fixture/ }).first().click();
      await expect(page.getByText('Raise starting Dec 18, 2026', { exact: true })).toBeVisible();
      await expect(page.getByText('Before you approve')).toBeVisible();
      await expect(page.getByText(/That payroll keeps the old pay/)).toBeVisible();
      await expect(page.getByText('The client asked for Dec 18, 2026.')).toBeVisible();
      await page.getByText('Before you approve').scrollIntoViewIfNeeded();
      await noSidewaysScroll(page);
      await shot(page, 'staff-raise-warnings', viewport.width);
      // A new Raise starts date gets its own warnings before Approve is allowed.
      await page.getByLabel(/Raise starts/).fill('2026-12-29');
      await expect(page.getByText(/That payroll keeps the old pay/)).toBeHidden();
      await expect(page.getByRole('button', { name: 'Approve', exact: true })).toBeEnabled();
      const jobs = page.getByRole('group', { name: 'Job rates' });
      await expect(jobs.getByText('Hourly rate $15.00 → $18.00')).toBeVisible();
      await expect(jobs.getByRole('checkbox', { name: 'Joint $15.00 → $18.00' })).toBeChecked();
      await expect(jobs.getByRole('checkbox', { name: 'Vacation $15.00 → $18.00' })).toBeChecked();
      await expect(jobs.getByRole('checkbox', { name: 'Stays the same: Delivery $20.00' })).not.toBeChecked();
      await page.getByText('Request #60').evaluate(element => element.scrollIntoView({ block: 'start' }));
      await noSidewaysScroll(page);
      if (process.env.CAPTURE_EVIDENCE === '1') {
        const approve = page.getByRole('button', { name: 'Approve', exact: true });
        const measurements = await approve.evaluate(element => ({
          overflow: document.documentElement.scrollWidth - window.innerWidth,
          approveTop: Math.round(element.getBoundingClientRect().top),
          height: window.innerHeight,
        }));
        const navToggles = await page.getByRole('button', { name: /^Open navigation/ }).count();
        console.log(`Raise review at ${viewport.width}px`, { ...measurements, navToggles });
      }
      await shot(page, 'staff-raise-jobs', viewport.width);
      await jobs.getByRole('checkbox', { name: 'Vacation $15.00 → $18.00' }).focus();
      await page.keyboard.press('Space');
      await expect(jobs.getByRole('checkbox', { name: 'Stays the same: Vacation $15.00' })).not.toBeChecked();
      await page.getByRole('button', { name: 'Approve', exact: true }).click();
      await expect(page.getByText("Rowan Fixture's raise is saved.")).toBeVisible();
      expect(state.approvals).toEqual([{ effective_on: '2026-12-29', review_notes: '', seen_warnings: [],
        raise_plan_revision: 'fixture-reviewed-jobs', raise_job_ids: [4] }]);

      // An approved raise shows the date it really started.
      await page.getByRole(viewport.width < 640 ? 'button' : 'row', { name: /Rowan Fixture/ }).last().click();
      await expect(page.getByText('Raise started Dec 29, 2026 (asked for Dec 18, 2026)')).toBeVisible();
      await page.getByRole('button', { name: 'Dismiss notification' }).click();
      await page.getByText('Request #62').evaluate(element => element.scrollIntoView({ block: 'start' }));
      await noSidewaysScroll(page);
      await shot(page, 'staff-raise-approved', viewport.width);
      expect(errors).toEqual([]);
    });
  });
}


for (const width of retestWidths) {
  for (const viewer of [false, true]) {
    test(`retest 3: a pending last day is visible to a client ${viewer ? 'viewer' : 'manager'} at ${width}px`, async ({ page }) => {
      await retestViewport(page, width);
      await mockClient(page, { asked: [], viewer, waiting: {
        id: 81, kind: 'termination', from_employee_app: false, requested_by_name: 'Wren Example',
        created_at: '2026-12-28T02:00:00Z', requested_effective_on: '2026-12-25',
      } });
      await page.goto('/companies/97/employees/501/overview');
      const status = page.getByText('Active', { exact: true }).first();
      await expect(status).toBeVisible();
      const lastDay = page.getByText(`Last day Dec 25, 2026 sent. ${FIRM} will take them off payroll after that day.`);
      if (!retestBaseline) {
        await expect(lastDay).toBeVisible();
        await expect(page.getByRole('button', { name: 'Someone left', exact: true })).toHaveCount(0);
      }
      await retestShot(page, retestBaseline ? status : lastDay, viewer ? 'last-day-viewer' : 'last-day-manager', width);
    });
  }
}


const pendingLastDay = { ...leaving, id: 81, employee_id: 501, employee_name: 'Rowan Fixture', requested_effective_on: '2026-12-25' };
const lastDayNotice = `Last day Dec 25, 2026 sent. ${FIRM} will take them off payroll after that day.`;

async function pagedLastDays(page: Page, rowsOnPage: (pageNumber: number) => unknown[], employeeStatus = 'active'): Promise<void> {
  await mockClient(page, { asked: [], waiting: null, viewer: true });
  await page.route('**/api/v1/client/employees/501', route => json(route, { data: { ...worker, status: employeeStatus } }));
  // Strict Mode can restart the first read in development. Track which pages were requested.
  const reads = new Set<number>();
  await page.route(url => url.pathname === '/api/v1/client/employee_change_requests', route => {
    const query = new URL(route.request().url()).searchParams;
    expect(query.get('status')).toBe('pending');
    const pageNumber = Number(query.get('page'));
    reads.add(pageNumber);
    return json(route, { data: rowsOnPage(pageNumber), meta: { current_page: pageNumber, total_pages: 7 } });
  });
  return reads;
}

test('round 2: a viewer sees a pending last day for an inactive employee on page three', async ({ page }) => {
  const reads = await pagedLastDays(page, number => number < 3 ? [{ ...pendingLastDay, employee_id: 502 }] : [pendingLastDay], 'inactive');
  await page.goto('/companies/97/employees/501/overview');
  await expect(page.getByText('Inactive', { exact: true })).toBeVisible();
  await expect(page.getByText(lastDayNotice, { exact: true })).toBeVisible();
  expect([...reads]).toEqual([1, 2, 3]);
});

test('round 2: ignores cancelled and declined requests and stops at an empty page', async ({ page }) => {
  const reads = await pagedLastDays(page, number => number === 1 ? [
    { ...pendingLastDay, status: 'cancelled' }, { ...pendingLastDay, id: 82, status: 'rejected' },
  ] : number === 2 ? [] : [pendingLastDay]);
  await page.goto('/companies/97/employees/501/overview');
  await expect(page.getByText('Active', { exact: true }).first()).toBeVisible();
  await expect.poll(() => reads.has(2)).toBe(true);
  await page.waitForLoadState('networkidle');
  expect([...reads]).toEqual([1, 2]);
  await expect(page.getByText(/^Last day .* sent/)).toHaveCount(0);
});

test('round 2: caps the profile lookup even when all the pages have namesakes', async ({ page }) => {
  const reads = await pagedLastDays(page, number => number <= 5 ? [{ ...pendingLastDay, employee_id: 502 }] : [pendingLastDay]);
  await page.goto('/companies/97/employees/501/overview');
  await expect.poll(() => reads.has(5)).toBe(true);
  await page.waitForLoadState('networkidle');
  expect([...reads]).toEqual([1, 2, 3, 4, 5]);
  await expect(page.getByText(/^Last day .* sent/)).toHaveCount(0);
});

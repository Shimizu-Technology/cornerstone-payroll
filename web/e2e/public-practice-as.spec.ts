import { expect, test, type Page, type Route } from '@playwright/test';
import { mkdirSync } from 'node:fs';

// "Practice as" on phones and desktops, every API call mocked: the picker, the
// bar over each site, Stop, and what a finished session says. The server's own
// rules are in api/spec/requests/practice_session*_spec.rb.
const employeeBase = `http://127.0.0.1:${process.env.E2E_EMPLOYEE_WEB_PORT || '4175'}`;
const tenant = 'tenantHost=harbor-finch.shimizu-technology.com';
const pass = `practice_${'p'.repeat(43)}`;
const company = 'Harbor Finch Kitchen';
const shots = process.env.PRACTICE_SHOTS;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local staff and employee builds');

const json = (route: Route, body: unknown, status = 200) =>
  route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
const apiPath = (route: Route) => new URL(route.request().url()).pathname.replace('/api/v1', '');
const person = (id: string, type: string, name: string, extra = {}) => ({ id, type, name, detail: null, available: true, reason: null, ...extra });
const me = (role: string, name: string, companyId: number) => ({
  user: { id: role === 'client' ? 2 : 1, email: 'someone@example.test', name, role, company_id: companyId, organization_id: 1, home_company_id: companyId, assigned_company_ids: [companyId] },
});
const details = (name: string, staffUrl: string | null) => ({
  name, company_id: 14, company_name: company, expires_at: new Date(Date.now() + 8 * 3_600_000).toISOString(), staff_url: staffUrl,
});

async function shot(page: Page, name: string) {
  if (!shots) return;
  mkdirSync(shots, { recursive: true });
  await page.screenshot({ path: `${shots}/${name}-${page.viewportSize()!.width}.png` });
}

/** The bar says who, stays on screen, covers nothing, and its button is big enough to tap. */
async function checkBar(page: Page, name: string) {
  const bar = page.getByRole('region', { name: 'Practicing' });
  await expect(bar).toContainText(`Practicing as ${name} (${company}). Nothing here is real.`);
  const stop = bar.getByRole('button', { name: 'Stop practicing' });
  const phone = page.viewportSize()!.width < 600;
  expect((await stop.boundingBox())!.height).toBeGreaterThanOrEqual(phone ? 44 : 40);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  const top = page.locator('[data-app-top-bar]:visible, .emp-top').first();
  if (await top.count()) {
    await page.evaluate(() => window.scrollTo({ top: document.scrollingElement!.scrollHeight, behavior: 'instant' }));
    await expect(stop).toBeInViewport();
    const box = (await bar.boundingBox())!;
    expect((await top.boundingBox())!.y).toBeGreaterThan(box.y + box.height - 1);
    await page.evaluate(() => window.scrollTo({ top: 0, behavior: 'instant' }));
  }
  return stop;
}

interface Practice { over: boolean; stopped: boolean; stopFails: number }

/** The staff site: a super admin's own requests carry no pass, a practice tab's carry the pass and nothing else. */
async function mockStaff(page: Page, state: Practice) {
  await page.context().route('**/api/v1/**', (route) => {
    const request = route.request();
    const path = apiPath(route);
    const practicing = request.headers().authorization !== undefined;
    if (practicing) expect(request.headers().authorization).toBe(`Bearer ${pass}`);
    if (practicing && state.over) return json(route, { error: 'This practice session has ended.', code: 'practice_session_ended' }, 401);
    if (path === '/auth/practice_session/targets') {
      expect(request.headers()['x-company-id']).toBe('14');
      const q = (new URL(request.url()).searchParams.get('q') ?? '').toLowerCase();
      const match = (list: ReturnType<typeof person>[]) => list.filter((entry) => entry.name.toLowerCase().includes(q));
      return json(route, {
        company: { id: 14, name: company }, employee_app_note: null,
        managers: match([person('2', 'client', 'Marisol Example', { detail: 'Manager' }), person('3', 'client', 'Oren Example-Whitcombe', { detail: 'View only' })]),
        employees: match([person('31', 'employee', 'Tomas Example'), person('32', 'employee', 'Ines Example', { available: false, reason: 'No login yet' })]),
        contractors: match([person('41', 'employee', 'Sam Example')]),
      });
    }
    if (path === '/auth/practice_session') {
      if (request.method() === 'POST') {
        const body = request.postDataJSON() as { target_type: string; target_id: string };
        const worker = body.target_type === 'employee';
        return json(route, { ...details(worker ? 'Tomas Example' : 'Marisol Example', null), pass, employee_url: worker ? employeeBase : null }, 201);
      }
      if (request.method() === 'DELETE') {
        if (state.stopFails-- > 0) return json(route, {}, 503);
        state.stopped = true;
        return route.fulfill({ status: 204 });
      }
      return json(route, details('Marisol Example', null));
    }
    if (path === '/auth/me') return json(route, practicing ? me('client', 'Marisol Example', 14) : me('super_admin', 'Avery Admin', 75));
    if (path === '/companies') {
      const demo = { id: 14, name: company, organization_id: 1, active: true, demo: true, workspace_can_write: true };
      const own = { id: 75, name: 'Juniper Fixture Company', organization_id: 1, active: true, workspace_can_write: true };
      return json(route, { companies: practicing ? [demo] : [own, demo], can_manage_clients: !practicing, can_switch_company: !practicing, current_company_id: practicing ? 14 : 75 });
    }
    if (path === '/admin/demo_access') return json(route, { data: { companies: [{ id: 14, name: company, organization_name: 'Cornerstone' }] } });
    if (path === '/admin/demo_access/14') {
      return json(route, { data: { company: { id: 14, name: company }, only_listed_addresses: false, switch_updated_at: null, server_entry_count: 0, server_entries: [], app_entries: [] } });
    }
    if (path === '/client/pay_periods') return json(route, { pay_periods: [], meta: { current_page: 1, per_page: 100, total_count: 0, total_pages: 0, statuses: {}, sources: {}, years: [] } });
    if (path === '/client/reports/dashboard') return json(route, { stats: {} });
    if (path === '/client/documents') return json(route, { data: [], meta: { total_count: 0 } });
    return json(route, {});
  });
}

async function mockEmployee(page: Page, state: Practice, staffSite: string | null = 'http://127.0.0.1:9') {
  const link = { id: '21', company_name: company, subdomain_slug: 'harbor-finch', status: 'active', demo: true };
  await page.route('**/api/v1/**', (route) => {
    const request = route.request();
    const path = apiPath(route);
    if (path === '/public/tenant_branding') return json(route, { name: company });
    if (path.startsWith('/public/')) return json(route, {});
    expect(request.headers().authorization).toBe(`Bearer ${pass}`);
    if (state.over) return json(route, { error: 'This practice session has ended.', code: 'practice_session_ended' }, 401);
    if (path === '/auth/practice_session') {
      if (request.method() !== 'DELETE') return json(route, details('Tomas Example', staffSite));
      state.stopped = true;
      return route.fulfill({ status: 204 });
    }
    if (path === '/employee/links') return json(route, { links: [link] });
    if (path === '/employee/context') return json(route, { first_name: 'Tomas', status: 'active', demo: true, features: { stubs: true } });
    if (path === '/employee/statements') return json(route, { statements: [], years: [], next_page: null });
    if (path === '/employee/workspaces') return json(route, { employee_app: true, staff_console_url: 'http://127.0.0.1:9/app', time_only_grants: [] });
    return json(route, {});
  });
}

const start = (): Practice => ({ over: false, stopped: false, stopFails: 0 });

for (const width of [390, 1280]) {
  test.describe(`practice as at ${width}px`, () => {
    test.use({ viewport: { width, height: 844 } });

    test('one click opens a manager in a new tab, and Stop ends it and comes back', async ({ page }) => {
      const state = { ...start(), stopFails: 1 };
      await page.addInitScript(() => localStorage.setItem('activeCompanyId', '75'));
      await mockStaff(page, state);
      await page.goto('/settings/demo-access#practice-as');
      await expect(page.getByLabel('Find a person')).toBeFocused();
      const employees = page.getByRole('list', { name: 'Employees' });
      await expect(employees).toContainText('No login yet');
      await expect(page.getByRole('button', { name: /Ines Example/ })).toHaveCount(0);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      await shot(page, 'picker');
      await page.getByLabel('Find a person').fill('mari');
      await expect(employees).toHaveCount(0);

      const popup = page.waitForEvent('popup');
      await page.getByRole('button', { name: /Marisol Example/ }).click();
      const tab = await popup;
      await tab.setViewportSize({ width, height: 844 });
      await expect(tab.getByRole('heading', { name: 'Dashboard', exact: true, level: 1 })).toBeVisible();
      expect(tab.url()).toMatch(/\/app$/);
      const stop = await checkBar(tab, 'Marisol Example');
      await shot(tab, 'manager');

      await tab.goto('/app/account-security');
      await expect(tab.getByText(/sign-in settings are closed/)).toBeVisible();
      await tab.goto('/login');
      await expect(tab.getByRole('heading', { name: 'Dashboard', exact: true, level: 1 })).toBeVisible();

      await stop.click();
      await expect(tab.getByRole('alert').filter({ hasText: 'Couldn’t stop practicing.' })).toBeVisible();
      await stop.click();
      // Back as themselves: the admin page answers only the super admin's own sign-in here.
      await expect(tab.getByRole('heading', { name: 'Demo access', level: 1 })).toBeVisible();
      await expect(tab.getByRole('region', { name: 'Practicing' })).toHaveCount(0);
      expect(state.stopped).toBe(true);
      expect(await tab.evaluate(() => [sessionStorage.getItem('payroll-practice-pass'), localStorage.getItem('activeCompanyId')])).toEqual([null, '75']);
      await expect(page.getByRole('heading', { name: 'Demo access', level: 1 })).toBeVisible();
    });

    test('a manager’s session that ends says so, and never turns into the super admin', async ({ page }) => {
      const state = start();
      await mockStaff(page, state);
      await page.goto(`/app#practice=${pass}`);
      await checkBar(page, 'Marisol Example');
      if (width < 1024) await page.getByRole('button', { name: 'Open navigation' }).click();
      const documents = page.getByRole('link', { name: 'Documents', exact: true }).first();
      // The menu has stopped moving and Home has finished loading, so the next request is the one that's refused.
      await documents.click({ trial: true });
      await page.waitForLoadState('networkidle');
      state.over = true;
      await documents.click();
      await expect(page.getByText('This practice session has ended.')).toBeVisible();
      await shot(page, 'ended');
      await page.reload();
      await expect(page.getByText('This practice session has ended.')).toBeVisible();
      await expect(page.getByText('Avery Admin')).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Back to Demo access' })).toBeVisible();
    });

    test('an employee’s app works under the bar, without their sign-in settings', async ({ page }) => {
      const state = start();
      await mockEmployee(page, state);
      await page.goto(`${employeeBase}/?${tenant}#practice=${pass}`);
      await expect(page.getByText('Tomas', { exact: false }).first()).toBeVisible();
      await expect(page.locator('.emp-header')).toBeVisible();
      await checkBar(page, 'Tomas Example');
      expect(page.url()).not.toContain(pass);
      await shot(page, 'employee');
      if (width < 600) {
        await page.getByRole('button', { name: /^Account/ }).click();
        // The staff site would open signed in as whoever uses this browser.
        await expect(page.getByRole('link', { name: 'Staff console' })).toHaveCount(0);
        await page.getByRole('link', { name: 'Sign-in & security' }).click();
        await expect(page.getByText(/sign-in settings are closed/)).toBeVisible();
        await checkBar(page, 'Tomas Example');
        await page.getByRole('link', { name: 'Done' }).click();
      }
      // Home finishes loading first, so the next request is the one that's refused.
      await expect(page.getByRole('link', { name: 'Pay', exact: true }).first()).toBeVisible();
      await page.waitForLoadState('networkidle');
      state.over = true;
      await page.getByRole('link', { name: 'Pay', exact: true }).first().click();
      await expect(page.getByText('This practice session has ended.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Back to Demo access' })).toBeVisible();
      await expect(page.getByTestId('dev-preview-sign-in')).toHaveCount(0);
      await shot(page, 'employee-ended');
    });

    test('Stop in the employee app with no staff site to return to ends the tab', async ({ page }) => {
      const state = start();
      await mockEmployee(page, state, null);
      await page.goto(`${employeeBase}/?${tenant}#practice=${pass}`);
      await (await checkBar(page, 'Tomas Example')).click();
      await expect(page.getByText('This practice session has ended.')).toBeVisible();
      await expect(page.getByText('You can close this tab.')).toBeVisible();
      expect(state.stopped).toBe(true);
      expect(await page.evaluate(() => window.sessionStorage.length)).toBe(0);
      await shot(page, 'employee-stopped');
    });
  });
}

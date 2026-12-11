import { expect, test, type Page } from '@playwright/test';

// What a staff session asks the API for: the client list goes out beside
// /auth/me, and moving between pages keeps the one live connection.

const ANSWER_DELAY_MS = 150;

type SeenRequest = { path: string; query: string; at: number; answeredAt?: number };

async function fixture(page: Page): Promise<{ requests: SeenRequest[]; sockets: () => number }> {
  const requests: SeenRequest[] = [];
  let sockets = 0;
  await page.routeWebSocket(/\/cable\?ticket=/, (socket) => {
    sockets += 1;
    socket.send(JSON.stringify({ type: 'welcome' }));
    socket.onMessage((payload) => {
      const message = JSON.parse(payload.toString());
      if (message.command === 'subscribe') socket.send(JSON.stringify({ type: 'confirm_subscription', identifier: message.identifier }));
    });
  });
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');
    const entry: { path: string; query: string; at: number; answeredAt?: number } = { path, query: url.search, at: Date.now() };
    requests.push(entry);
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50, statuses: {}, sources: {}, years: [] } };
    if (path === '/auth/me') {
      body = { user: { id: 1, role: 'admin', capabilities: ['payroll_operations'], email: 'review@example.test', name: 'Reviewer', organization_id: 1, company_id: 1, assigned_company_ids: [1] } };
    } else if (path === '/companies') {
      body = {
        companies: [{ id: 1, organization_id: 1, name: 'First client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly' }],
        can_manage_clients: true, can_switch_company: false, current_company_id: 1,
      };
    } else if (path === '/cable_ticket') {
      body = { ticket: 'synthetic-ticket', expires_in: 60 };
    } else if (path === '/admin/client_inbox/counts') {
      body = { data: { unread_count: 0, waiting_count: 0, unread_messages: 0, unread_documents: 0, pending_changes: 0 } };
    } else if (path.endsWith('/availability')) {
      body = { available: false };
    } else if (path === '/admin/tax_year_readiness') {
      body = { verified_years: [2026], warnings: [] };
    }
    // Every answer takes a fixed time, so requests that wait on each other show up as separate rounds.
    await new Promise((resolve) => setTimeout(resolve, ANSWER_DELAY_MS));
    entry.answeredAt = Date.now();
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
  return { requests, sockets: () => sockets };
}

test('a full load asks for the client list beside /auth/me, not after it', async ({ page }) => {
  const { requests } = await fixture(page);
  await page.goto('/app');
  await expect(page.getByRole('navigation', { name: 'Main menu' })).toBeVisible();

  // (This dev server runs React's Strict Mode, which starts each mount effect twice.)
  const me = requests.filter((request) => request.path === '/auth/me');
  const companies = requests.filter((request) => request.path === '/companies');
  expect(me.length).toBeGreaterThan(0);
  expect(companies.length).toBeGreaterThan(0);
  // One round, not two: the list goes out before /auth/me has answered.
  expect(companies[0].at).toBeLessThan(me[0].answeredAt!);
});

test('moving between pages keeps one live connection and asks for no new ticket or badge counts', async ({ page }) => {
  const { requests, sockets } = await fixture(page);
  await page.goto('/app');
  const menu = page.getByRole('navigation', { name: 'Main menu' });
  await expect(menu).toBeVisible();
  // Home and the sidebar share one count feed: one ticket, one connection.
  await expect.poll(sockets).toBe(1);
  await expect.poll(() => requests.filter((request) => request.path === '/cable_ticket').length).toBe(1);
  // Let the connected-refresh read land before counting page changes.
  const badgeCounts = (list: SeenRequest[]): SeenRequest[] => list.filter((request) => request.path === '/admin/client_inbox/counts' && request.query === '');
  await expect.poll(() => badgeCounts(requests).length).toBe(2);
  await page.waitForTimeout(ANSWER_DELAY_MS * 2);
  const before = requests.length;

  for (const [link, heading] of [[/^Inbox/, 'Inbox'], [/^Pay periods/, 'Pay periods'], [/^Client overview/, 'Client overview']] as const) {
    await menu.getByRole('link', { name: link }).first().click();
    await expect(page.getByRole('heading', { name: heading }).first()).toBeVisible();
  }
  await page.waitForTimeout(ANSWER_DELAY_MS * 2);

  expect(badgeCounts(requests.slice(before))).toEqual([]);
  const afterLoad = requests.slice(before).map((request) => request.path);
  expect(afterLoad.filter((path) => path === '/cable_ticket')).toEqual([]);
  expect(afterLoad.filter((path) => path === '/auth/me' || path === '/companies')).toEqual([]);
  // The Inbox's "Withheld money" link uses the layout's answer.
  expect(afterLoad.filter((path) => path === '/admin/remittance_queue/availability')).toEqual([]);
  expect(sockets()).toBe(1);
});

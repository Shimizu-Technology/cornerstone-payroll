import { expect, test, type Page } from '@playwright/test';

// The payroll menu reads top to bottom by scope: work across all clients, then the
// selected client inside a framed "Working on" block, then the firm's own setup.
type Role = 'org_admin' | 'manager' | 'client';

// Mirrors StaffRolePolicy::CAPABILITY_ROLES for these roles.
const CAPABILITIES: Record<Role, string[]> = {
  org_admin: [
    'payroll_operations', 'manage_payroll_fields', 'use_printer_profiles', 'manage_own_aire_account_link',
    'view_client_profitability', 'manage_employee_app_switch', 'manage_organization_modules', 'manage_release_notes',
    'manage_client_administration',
  ],
  manager: ['payroll_operations', 'manage_payroll_fields', 'use_printer_profiles', 'manage_own_aire_account_link', 'manage_client_administration'],
  client: [],
};

const CLIENTS = ['Harbor Finch Kitchen', 'Coral Path Bakery', 'Latte Stone Coffee', 'Reef Line Charters', 'Sunset Point Grill', 'Banyan Hardware'];

async function mockApi(page: Page, role: Role, firstCompany: Record<string, unknown> = {}, clientCompanyCount = 1) {
  const isClient = role === 'client';
  const companies = CLIENTS.map((name, index) => ({
    id: 14 + index,
    organization_id: 1,
    organization_name: 'Cornerstone Demo Firm',
    name,
    active: true,
    demo: false,
    pay_frequency: 'biweekly',
    active_employees: 6 + index,
    total_employees: 6 + index,
    payroll_environment: 'live',
    client_capabilities: isClient ? [] : ['manage_client_configuration', 'manage_client_administration'],
    ...(index === 0 ? firstCompany : {}),
  }));
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = {
        user: {
          id: 1,
          email: 'demo@example.test',
          name: 'Demo User',
          role,
          organization_id: 1,
          company_id: 14,
          client_access_level: isClient ? (clientCompanyCount > 1 ? 'viewer' : 'manager') : null,
          capabilities: CAPABILITIES[role],
          assigned_company_ids: companies.map((company) => company.id),
        },
      };
    } else if (path.endsWith('/companies')) {
      body = {
        companies: isClient ? companies.slice(0, clientCompanyCount) : companies,
        current_company_id: 14,
        can_manage_clients: !isClient,
        can_switch_company: !isClient || clientCompanyCount > 1,
      };
    } else if (path.endsWith('/client/reports/dashboard')) {
      body = { stats: { active_employees: 6, total_employees: 6, recent_payrolls: [] } };
    } else if (path.endsWith('/client/documents')) {
      body = { data: [], meta: { total_count: 0 } };
    } else if (path.endsWith('/client/pay_periods')) {
      body = { pay_periods: [], open_period: null };
    } else if (path.endsWith('/client/dashboard_summary')) {
      body = { data: { enabled: false } };
    } else if (path.endsWith('/remittance_queue/availability')) {
      body = { available: false };
    }
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

const groupHeadings = async (page: Page): Promise<Array<string | null>> => {
  const nav = page.getByRole('navigation', { name: 'Main menu' });
  await expect(nav.getByRole('link', { name: /^(Inbox|Dashboard)$/ })).toBeVisible();
  return nav.locator('[data-nav-group]').evaluateAll((groups) => groups.map((group) => group.getAttribute('aria-label')));
};

test.describe('Payroll menu on a computer', () => {
  test('an org admin sees all-clients work, the framed client, and folded firm groups', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'org_admin');
    await page.goto('/app');

    const nav = page.getByRole('navigation', { name: 'Main menu' });
    await expect(nav.getByRole('link', { name: 'Inbox' })).toBeVisible();
    expect(await groupHeadings(page)).toEqual([
      'All clients', 'Payroll', 'Client portal', 'People', 'Time & shifts', "This client's setup", 'Your firm (all clients)', 'Firm finances (all clients)',
    ]);
    const frame = nav.getByRole('region', { name: 'Working on Harbor Finch Kitchen' });
    await expect(frame.getByRole('link', { name: 'Client overview' })).toHaveAttribute('aria-current', 'page');
    await expect(page.getByRole('heading', { name: 'Client overview', level: 1 })).toBeVisible();

    // Setup and firm groups fold with a count; daily work never does.
    const firm = nav.getByRole('button', { name: /^Your firm \(all clients\)/ });
    await expect(firm).toHaveAttribute('aria-expanded', 'false');
    await expect(nav.getByRole('link', { name: 'Users & access' })).toHaveCount(0);
    await firm.click();
    await expect(nav.getByRole('link', { name: 'Users & access' })).toBeVisible();
    await page.reload();
    await expect(nav.getByRole('button', { name: /^Your firm \(all clients\)/ })).toHaveAttribute('aria-expanded', 'true');

    // Rows are comfortable to read and click.
    const box = await nav.getByRole('link', { name: 'Pay periods' }).boundingBox();
    expect(box?.height).toBeGreaterThanOrEqual(42);

    // The switcher has its own client search.
    await frame.getByRole('button', { name: /Harbor Finch Kitchen/ }).click();
    await page.getByRole('searchbox', { name: 'Search clients' }).fill('latte');
    await expect(page.getByRole('button', { name: 'Coral Path Bakery' })).toHaveCount(0);
    await page.getByRole('button', { name: 'Latte Stone Coffee' }).click();
    await expect(nav.getByRole('region', { name: 'Working on Latte Stone Coffee' })).toBeVisible();

    // Check printing setup sits with the client's payroll pages, where people print checks.
    await expect(nav.getByRole('link', { name: /^Check printing setup/ })).toHaveAttribute('href', '/check-settings');

    // Personal pages live in the account menu.
    await page.getByRole('button', { name: 'Open account menu' }).click();
    for (const name of ['Account & security', 'Notifications', 'My time-clock login']) {
      await expect(page.getByTestId('account-menu').getByRole('link', { name })).toBeVisible();
    }
  });

  test('Find a page or client opens search that knows old names and everyday words', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'org_admin');
    await page.goto('/app');

    await page.getByRole('button', { name: 'Find a page or client…' }).click();
    const dialog = page.getByRole('dialog', { name: 'Find a page or client' });
    const input = dialog.getByRole('textbox', { name: 'Find a page or client' });
    await expect(input).toHaveAttribute('placeholder', 'Type a page, a client, or a word like “printer”');
    await input.fill('printer');
    await expect(dialog.getByRole('button', { name: /^Check printing setup/ })).toBeVisible();
    await input.fill('Standing Changes');
    await expect(dialog.getByRole('button', { name: /^Recurring pay changes/ })).toContainText('Used to be called “Standing Changes”');
    await input.fill('reminder');
    await dialog.getByRole('button', { name: /^Payroll reminders/ }).click();
    await expect(page).toHaveURL(/\/payroll-reminders$/);
    await expect(page.getByRole('heading', { name: 'Payroll reminders', level: 1 })).toBeVisible();
    // This client's setup opens by itself on one of its own pages.
    await expect(page.getByRole('button', { name: /^This client's setup/ })).toHaveAttribute('aria-expanded', 'true');
  });

  test('Hide menu leaves an icon rail with a clear Show menu button', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'manager');
    await page.goto('/app');
    await page.getByRole('button', { name: 'Hide menu' }).click();
    await expect(page.getByRole('button', { name: 'Show menu' })).toBeVisible();
    await page.getByRole('button', { name: 'Show menu' }).click();
    await expect(page.getByRole('button', { name: 'Hide menu' })).toBeVisible();
  });

  test('a processor sees only the firm pages their role allows', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'manager');
    await page.goto('/app');
    expect(await groupHeadings(page)).toEqual(['All clients', 'Payroll', 'Client portal', 'People', "This client's setup", 'Your firm (all clients)']);
    await page.getByRole('button', { name: /^Your firm \(all clients\)/ }).click();
    const firm = page.getByRole('group', { name: 'Your firm (all clients)' });
    await expect(firm.getByRole('link')).toHaveText(['Client list', 'Rules skipped, and who allowed it']);
  });

  test('a client manager keeps a short menu with nothing firm-wide', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'client');
    await page.goto('/app');
    await expect(page.getByRole('link', { name: 'Dashboard' })).toBeVisible();
    expect(await groupHeadings(page)).toEqual(['Payroll', 'Files & messages', 'People', 'Settings']);
    await expect(page.locator('[data-nav-fold]')).toHaveCount(0);
  });
});

for (const width of [390, 1280]) {
  test(`a client viewer can find pages and choose between two companies at ${width}px`, async ({ page }) => {
    const prefix = process.env.CAPTURE_PREFIX ?? 'after-';
    await page.setViewportSize({ width, height: width === 390 ? 844 : 800 });
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await mockApi(page, 'client', {}, 2);
    await page.goto('/app');
    const openMenu = page.getByRole('button', { name: 'Open navigation', exact: true });
    await expect(page.getByText('No payroll needs your approval right now.')).toBeVisible();
    if (width === 390) {
      if (prefix !== 'before-') await expect(page.getByRole('button', { name: 'Find a page', exact: true })).toBeVisible();
      await openMenu.click();
    }

    const nav = page.getByRole('navigation', { name: 'Main menu' });
    const trigger = nav.getByRole('button', { name: /^Your compan.*Harbor Finch Kitchen/ });
    await expect(trigger).toBeVisible();
    const screenshot = async (state: 'closed' | 'open') => {
      if (process.env.CAPTURE_EVIDENCE === '1') {
        const dir = process.env.EVIDENCE_DIR ?? 'test-results/evidence';
        await page.screenshot({ path: `${dir}/${prefix}${width}-company-switcher-${state}.png`, animations: 'disabled' });
      }
    };
    await screenshot('closed');
    await trigger.press('Enter');
    await expect(nav.getByRole('button', { name: 'Coral Path Bakery', exact: true })).toBeVisible();
    await screenshot('open');
    if (prefix === 'before-') return;

    await expect(trigger).toContainText('Your companies (2)');
    await expect(trigger.getByText('Switch', { exact: true })).toBeVisible();
    const list = nav.getByRole('group', { name: 'Your companies' });
    await expect(list.getByText('Your clients', { exact: true })).toHaveCount(0);
    await expect(list.getByRole('searchbox')).toHaveCount(0);
    await expect(list.getByRole('button', { name: 'Harbor Finch Kitchen', exact: true })).toBeFocused();
    await expect(list.getByRole('button', { name: 'Coral Path Bakery', exact: true })).toBeInViewport({ ratio: 1 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBe(0);

    await page.keyboard.press('Escape');
    await expect(list).toHaveCount(0);
    await expect(trigger).toBeFocused();
    const find = page.getByRole('button', { name: 'Find a page…', exact: true });
    await find.click();
    const dialog = page.getByRole('dialog', { name: 'Find a page', exact: true });
    await expect(dialog.getByRole('textbox', { name: 'Find a page', exact: true })).toHaveAttribute('placeholder', 'Find a page…');
    await expect(page.getByRole('button', { name: /Find a page or client/ })).toHaveCount(0);
    await page.keyboard.press('Escape');
    if (width === 390) await expect(openMenu).toBeVisible();
  });
}

test.describe('Time & shifts for a client without time tracking', () => {
  // A restaurant that sends hours in a file: no phone clock, no AIRE connection.
  const noTimeTracking = { demo: true, timekeeping_used: false, aire_source_active: false };

  test('staff see no Time & shifts section on a computer', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'org_admin', noTimeTracking);
    await page.goto('/app');
    expect(await groupHeadings(page)).toEqual([
      'All clients', 'Payroll', 'Client portal', 'People', "This client's setup", 'Your firm (all clients)', 'Firm finances (all clients)',
    ]);
    const nav = page.getByRole('navigation', { name: 'Main menu' });
    await nav.getByRole('button', { name: /^This client's setup/ }).click();
    await expect(nav.getByRole('link', { name: 'Time-clock connections' })).toBeVisible();
    await expect(nav.getByRole('link', { name: 'Time-clock kiosks' })).toHaveCount(0);
    await expect(nav.getByRole('link', { name: 'Site location rules' })).toHaveCount(0);
  });

  test('staff see the timekeeping pages once the phone clock has been on', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await mockApi(page, 'org_admin', { ...noTimeTracking, timekeeping_used: true });
    await page.goto('/app');
    const time = page.getByRole('navigation', { name: 'Main menu' }).locator('[data-nav-group][aria-label="Time & shifts"]');
    await expect(time.getByRole('link', { name: 'Time-clock kiosks' })).toBeVisible();
    await expect(time.getByRole('link', { name: 'Review time history' })).toHaveCount(0);
  });

  test('the 390px drawer has no Time & shifts section either', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await mockApi(page, 'org_admin', noTimeTracking);
    await page.goto('/app');
    await page.getByRole('button', { name: 'Open navigation' }).click();
    const drawer = page.getByRole('dialog', { name: 'Navigation' });
    await expect(drawer.getByRole('region', { name: 'Working on Harbor Finch Kitchen' })).toBeVisible();
    await expect(drawer.locator('[data-nav-group][aria-label="Time & shifts"]')).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
  });
});

test.describe('Payroll menu on a 390px phone', () => {
  test('the top bar names the scope and offers Find', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await mockApi(page, 'org_admin');
    await page.goto('/app/client-inbox');

    const topBar = page.locator('[data-app-top-bar]');
    await expect(topBar.getByTestId('phone-header-scope')).toHaveText('All clientsInbox');
    await expect(topBar.getByText('Harbor Finch Kitchen')).toHaveCount(0);

    await page.goto('/app/account-security');
    await expect(topBar.getByTestId('phone-header-scope')).toHaveText('Just youAccount & security');

    await page.goto('/companies/14/employees');
    await expect(topBar.getByTestId('phone-header-scope')).toContainText('Working on');
    await expect(topBar.getByTestId('phone-header-scope')).toContainText('Harbor Finch Kitchen');

    // Tapping the client name opens client search directly.
    await topBar.getByRole('button', { name: /Working on Harbor Finch Kitchen/ }).click();
    await expect(page.getByRole('dialog', { name: 'Switch client' })).toBeVisible();
    await page.keyboard.press('Escape');

    await topBar.getByRole('button', { name: 'Find a page or client' }).click();
    await expect(page.getByRole('dialog', { name: 'Find a page or client' })).toBeVisible();
    await page.keyboard.press('Escape');

    // Nothing scrolls sideways at phone width.
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
  });

  test('the account menu stays on screen and scrolls on a short landscape phone', async ({ page }) => {
    await page.setViewportSize({ width: 568, height: 320 });
    await mockApi(page, 'org_admin');
    await page.goto('/app');
    await page.getByRole('button', { name: 'Open navigation' }).click();
    const drawer = page.getByRole('dialog', { name: 'Navigation' });
    await drawer.getByRole('button', { name: 'Open account menu' }).click();
    const menu = drawer.getByTestId('account-menu');
    await expect(menu).toBeVisible();
    const box = await menu.boundingBox();
    expect(box?.y).toBeGreaterThanOrEqual(0);
    // The top entry can be scrolled into view and opened.
    const top = menu.getByRole('link', { name: 'Account & security' });
    await top.scrollIntoViewIfNeeded();
    await top.click();
    await expect(page).toHaveURL(/\/app\/account-security$/);
  });

  test('the drawer keeps the same order with the client framed', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await mockApi(page, 'manager');
    await page.goto('/app');
    await page.getByRole('button', { name: 'Open navigation' }).click();
    const drawer = page.getByRole('dialog', { name: 'Navigation' });
    await expect(drawer.getByRole('button', { name: 'Find a page or client…' })).toBeVisible();
    await expect(drawer.getByRole('region', { name: 'Working on Harbor Finch Kitchen' })).toBeVisible();
    await expect(drawer.getByRole('button', { name: 'Hide menu' })).toHaveCount(0);
    await drawer.getByRole('link', { name: 'Inbox' }).click();
    await expect(page).toHaveURL(/\/app\/client-inbox$/);
  });
});

// "More below" sits flush at the menu's bottom edge, and a link keyboard focus
// moves to is never under it: the staff and client menus on a laptop, the
// phone drawer, and 200% zoom on a laptop (a 640x400 window: the drawer).
test.describe('More below on the menu', () => {
  const tagBox = (nav: ReturnType<Page['getByRole']>) => nav.evaluate((box) => {
    const tag = box.querySelector('[data-menu-more-below]');
    const navRect = box.getBoundingClientRect();
    return tag ? { navBottom: navRect.bottom, top: tag.getBoundingClientRect().top, bottom: tag.getBoundingClientRect().bottom } : null;
  });

  async function checkMenu(page: Page, nav: ReturnType<Page['getByRole']>, { tag = true }: { tag?: boolean } = {}) {
    await expect(nav.getByRole('link').first()).toBeVisible();
    if (tag) {
      await expect(nav.locator('[data-menu-more-below]')).toBeVisible();
      const start = await tagBox(nav);
      expect(Math.abs(start!.bottom - start!.navBottom)).toBeLessThanOrEqual(1);
    } else {
      // Too short a box for a tag that wouldn't cover the focused link.
      await expect(nav.locator('[data-menu-more-below]')).toHaveCount(0);
    }

    await nav.getByRole('link').first().focus();
    let checked = 0;
    for (let step = 0; step < 80; step += 1) {
      const state = await nav.evaluate(async (box) => {
        // Focus scrolls the menu; at its end the tag goes a frame later. Read what's left once that's drawn.
        for (let frame = 0; frame < 3; frame += 1) await new Promise((resolve) => { requestAnimationFrame(resolve); });
        const focused = document.activeElement;
        if (!focused || !box.contains(focused)) return { inside: false } as const;
        const tag = box.querySelector('[data-menu-more-below]');
        const rect = focused.getBoundingClientRect();
        const tagRect = tag?.getBoundingClientRect() ?? null;
        const navRect = box.getBoundingClientRect();
        return { inside: true, name: focused.textContent, top: rect.top, bottom: rect.bottom, tagTop: tagRect?.top ?? null,
          tagBottom: tagRect?.bottom ?? null, navTop: navRect.top, navBottom: navRect.bottom } as const;
      });
      if (!state.inside) break;
      // Focus always lands on something wholly in view (scrolling lands on whole pixels, so within 1px).
      expect(state.top, `${state.name} is above the menu box`).toBeGreaterThanOrEqual(state.navTop - 1);
      expect(state.bottom, `${state.name} is below the menu box`).toBeLessThanOrEqual(state.navBottom + 1);
      if (state.tagTop !== null) {
        expect(state.bottom, `${state.name} is under More below`).toBeLessThanOrEqual(state.tagTop + 0.5);
        expect(Math.abs(state.tagBottom! - state.navBottom)).toBeLessThanOrEqual(1);
        checked += 1;
      }
      await page.keyboard.press('Tab');
    }
    if (tag) expect(checked).toBeGreaterThan(3);
  }

  test('staff menu on a 1280x800 laptop', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 800 });
    await mockApi(page, 'org_admin');
    await page.goto('/app');
    await checkMenu(page, page.getByRole('navigation', { name: 'Main menu' }));
  });

  test('goes away when a taller window shows the whole menu', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 600 });
    await mockApi(page, 'client');
    await page.goto('/app');
    const nav = page.getByRole('navigation', { name: 'Main menu' });
    const tag = nav.locator('[data-menu-more-below]');
    await expect(tag).toBeVisible();
    // The menu's real height, and a window with just 20px to spare.
    const missing = await nav.evaluate((box) => {
      box.querySelector('[data-menu-more-below]')!.parentElement!.style.display = 'none';
      const extra = box.scrollHeight - box.clientHeight;
      box.querySelector<HTMLElement>('[data-menu-more-below]')!.parentElement!.style.display = '';
      return extra;
    });
    await page.setViewportSize({ width: 1280, height: 600 + missing + 20 });
    await expect(tag).toHaveCount(0);
    expect(await nav.evaluate((box) => box.scrollHeight <= box.clientHeight)).toBe(true);
  });

  test('client menu on a short laptop window', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 600 });
    await mockApi(page, 'client');
    await page.goto('/app');
    await checkMenu(page, page.getByRole('navigation', { name: 'Main menu' }));
  });

  for (const [label, width, height, tag] of [['phone drawer', 390, 600, true], ['200% zoom on a laptop', 640, 400, false], ['200% zoom on a 1920x1080 screen', 960, 540, true]] as const) {
    test(`staff ${label}`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await mockApi(page, 'org_admin');
      await page.goto('/app');
      await page.getByRole('button', { name: 'Open navigation' }).click();
      const drawer = page.getByRole('dialog', { name: 'Navigation' });
      await checkMenu(page, drawer.getByRole('navigation', { name: 'Main menu' }), { tag });
    });
  }
});

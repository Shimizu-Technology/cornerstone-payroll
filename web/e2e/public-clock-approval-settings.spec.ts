import { expect, test, type Page } from '@playwright/test';

// Clock approval settings at 390px and 1280px: the GPS accuracy allowance on
// Site location rules, and the list of what always waits for a person on
// Clock rules. Every call is mocked with fictional data. Set
// E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

const TRANSPARENT_TILE_PNG = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
  'base64',
);

const clockRules = {
  early_clock_in_minutes: 5,
  schedule_required: false,
  daily_alert_minutes: null,
  weekly_alert_minutes: null,
  auto_approve_ordinary_shifts: true,
  auto_approve_max_minutes: 720,
  auto_approve_clock_out_grace_minutes: 5,
  lock_version: 1,
  saved: true,
  updated_at: '2026-12-22T07:00:00+10:00',
  updated_by_name: 'Rosa Admin',
  limits: {
    max_early_clock_in_minutes: 120,
    max_daily_alert_minutes: 1440,
    max_weekly_alert_minutes: 10080,
    max_auto_approve_minutes: 1440,
    default_auto_approve_minutes: 480,
    max_clock_out_grace_minutes: 30,
  },
};

async function mockRoutes(page: Page): Promise<{ policyBodies: unknown[] }> {
  const policyBodies: unknown[] = [];
  let allowance = 100;
  await page.route('https://tile.openstreetmap.org/**', (route) => route.fulfill({ contentType: 'image/png', body: TRANSPARENT_TILE_PNG }));
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const pathname = new URL(request.url()).pathname;
    const policy = () => ({
      enforcement: 'require', unavailable_action: 'block', accuracy_allowance_meters: allowance,
      description: 'Phone clock-ins at a pinned site must be inside its radius.', updated_at: null, updated_by_name: null,
    });
    let body: unknown = { data: [] };
    if (pathname.endsWith('/auth/me')) {
      body = {
        user: {
          id: 1, email: 'owner@example.test', name: 'Review Owner', role: 'super_admin', organization_id: 1, company_id: 14,
          capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration', 'manage_client_administration'],
        },
      };
    } else if (pathname.endsWith('/companies')) {
      body = {
        companies: [{
          id: 14, name: 'Harbor Finch Kitchen', active: true, demo: true, pay_frequency: 'biweekly', active_employees: 6,
          total_employees: 6, payroll_environment: 'live', client_capabilities: ['manage_client_configuration', 'manage_client_administration'],
        }],
        current_company_id: 14,
        can_switch_company: false,
      };
    } else if (pathname.endsWith('/admin/timekeeping_location_rules/policy') && request.method() === 'PUT') {
      const sent = request.postDataJSON() as { accuracy_allowance_meters?: number };
      policyBodies.push(sent);
      if (typeof sent.accuracy_allowance_meters === 'number') allowance = sent.accuracy_allowance_meters;
      body = { policy: policy() };
    } else if (pathname.endsWith('/admin/timekeeping_location_rules')) {
      body = {
        company_id: 14,
        can_manage: true,
        place_search_provider: 'nominatim',
        place_search_available: true,
        radius_bounds: { min_meters: 25, max_meters: 3000 },
        accuracy_allowance_bounds: { min_meters: 0, max_meters: 250, default_meters: 100 },
        policy: policy(),
        worker_notice: 'Your employer checks your location once, when you clock in on your phone.',
        sites: [{
          id: 31, name: 'Harbor Yard', code: 'HY', status: 'active',
          pin: { latitude: 13.4757, longitude: 144.7489, radius_meters: 75, label: 'Hagåtña, Guam', set_at: '2026-12-06T07:00:00Z', set_by_name: 'Rosa Admin' },
        }],
      };
    } else if (pathname.endsWith('/admin/timekeeping_clock_rules')) {
      body = clockRules;
    }
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
  return { policyBodies };
}

// The whole page from the top. At desktop widths the app scrolls inside <main>,
// which a fullPage capture can't see past, so the viewport grows to fit it first.
async function captureWholePage(page: Page, path: string): Promise<void> {
  const viewport = page.viewportSize()!;
  const height = await page.evaluate(() => {
    window.scrollTo(0, 0);
    const mains = Array.from(document.querySelectorAll('main'));
    mains.forEach((main) => main.scrollTo(0, 0));
    return Math.max(document.documentElement.scrollHeight, ...mains.map((main) => main.getBoundingClientRect().top + main.scrollHeight));
  });
  await page.setViewportSize({ width: viewport.width, height: Math.max(viewport.height, Math.ceil(height)) });
  await page.screenshot({ path, fullPage: true });
  await page.setViewportSize(viewport);
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const { scrollWidth, innerWidth } = await page.evaluate(() => ({ scrollWidth: document.documentElement.scrollWidth, innerWidth: window.innerWidth }));
  expect(scrollWidth).toBeLessThanOrEqual(innerWidth);
}

for (const vp of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`clock approval settings at ${vp.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(vp);
    });

    test('sets the GPS accuracy allowance up to 250 m', async ({ page }) => {
      const { policyBodies } = await mockRoutes(page);
      await page.goto('/companies/14/timekeeping-location-rules');
      const field = page.getByLabel('GPS accuracy allowance (meters)');
      await expect(field).toHaveValue('100');
      const box = await field.boundingBox();
      // Touch-sized on a phone; the shared input is the desktop height at 1280.
      expect(box?.height ?? 0).toBeGreaterThanOrEqual(vp.width <= 390 ? 44 : 36);
      await expectNoSidewaysScroll(page);

      await field.fill('300');
      await expect(page.getByRole('button', { name: 'Save policy' })).toBeDisabled();
      await field.fill('250');
      await page.getByRole('button', { name: 'Save policy' }).click();
      await expect(page.getByText('Policy saved.')).toBeVisible();
      expect(policyBodies.at(-1)).toEqual({ enforcement: 'require', unavailable_action: 'block', accuracy_allowance_meters: 250 });
      await expect(field).toHaveValue('250');
      if (screenshotDir) {
        await captureWholePage(page, `${screenshotDir}/${vp.width}-location-accuracy-allowance.png`);
      }
    });

    test('lists what always waits for a person on Clock rules', async ({ page }) => {
      await mockRoutes(page);
      await page.goto('/companies/14/timekeeping-clock-rules');
      const list = page.getByTestId('clock-rules-always-review');
      await expect(list).toContainText('Overtime, daily or weekly.');
      await expect(list).toContainText('Hours entered by hand: Log completed work and Record work.');
      await expect(list).toContainText('own change to their hours');
      await expect(list).toContainText('runs into another pay period, or overlaps another shift');
      const grace = page.getByLabel('Clock-out grace for auto-approval (minutes)');
      await expect(grace).toHaveValue('5');
      const graceBox = await grace.boundingBox();
      expect(graceBox?.width ?? 0).toBeGreaterThan(60);
      await expectNoSidewaysScroll(page);
      if (screenshotDir) {
        await captureWholePage(page, `${screenshotDir}/${vp.width}-clock-rules-always-review.png`);
      }
    });
  });
}

import { expect, test, type Page } from '@playwright/test';

// After a deploy, an open tab asks for page chunks that no longer exist. In the
// dev server the Reports page is its own module, so blocking it stands in for that.
const reportsModule = /\/src\/pages\/Reports\.tsx(?:\?|$)/;

async function mockStaffApi(page: Page): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = {};
    if (path.endsWith('/auth/me')) body = { user: { id: 1, role: 'admin', name: 'Review Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Synthetic Review Company', active: true }], can_switch_company: false, current_company_id: 1 };
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

// Records what the page showed as it unloaded, so the test can see the screen
// that was up when the reload began, not only the page after it.
async function recordScreensAtUnload(page: Page): Promise<() => Promise<string[]>> {
  await page.addInitScript(() => {
    window.addEventListener('beforeunload', () => {
      const screens = JSON.parse(sessionStorage.getItem('e2e-screens-at-unload') ?? '[]');
      sessionStorage.setItem('e2e-screens-at-unload', JSON.stringify([...screens, document.body.innerText]));
    });
  });
  return async () => page.evaluate(() => JSON.parse(sessionStorage.getItem('e2e-screens-at-unload') ?? '[]'));
}

function countPageLoads(page: Page): () => number {
  let loads = 0;
  page.on('request', (request) => {
    if (request.isNavigationRequest() && request.frame() === page.mainFrame()) loads += 1;
  });
  return () => loads;
}

test('a page chunk from an earlier deploy reloads into the current build instead of the error screen', async ({ page }) => {
  await mockStaffApi(page);
  let blocked = 0;
  await page.route(reportsModule, async (route) => {
    if (blocked === 0) {
      blocked += 1;
      return route.abort();
    }
    return route.continue();
  });
  const loads = countPageLoads(page);
  const screensAtUnload = await recordScreensAtUnload(page);

  await page.goto('/reports');

  await expect(page.getByRole('heading', { name: 'Report library' })).toBeVisible();
  expect(blocked).toBe(1);
  expect(loads()).toBe(2);
  const [beforeReload] = await screensAtUnload();
  expect(beforeReload).toContain('Updating to the latest version…');
  expect(beforeReload).not.toContain('Something went wrong');
  await expect(page.getByText('Something went wrong')).toHaveCount(0);
});

test('a chunk that stays broken after one reload shows the error screen instead of reloading again', async ({ page }) => {
  await mockStaffApi(page);
  let blocked = 0;
  await page.route(reportsModule, async (route) => {
    blocked += 1;
    return route.abort();
  });
  const loads = countPageLoads(page);
  const screensAtUnload = await recordScreensAtUnload(page);

  await page.goto('/reports');

  await expect(page.getByRole('heading', { name: 'Something went wrong' })).toBeVisible();
  expect(blocked).toBe(2);
  expect(loads()).toBe(2);
  const screens = await screensAtUnload();
  expect(screens).toHaveLength(1);
  expect(screens[0]).toContain('Updating to the latest version…');
});

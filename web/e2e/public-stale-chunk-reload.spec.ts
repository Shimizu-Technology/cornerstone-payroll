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

  await page.goto('/reports');

  await expect(page.getByRole('heading', { name: 'Report library' })).toBeVisible();
  expect(blocked).toBe(1);
  expect(loads()).toBe(2);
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

  await page.goto('/reports');

  await expect(page.getByRole('heading', { name: 'Something went wrong' })).toBeVisible();
  expect(blocked).toBe(2);
  expect(loads()).toBe(2);
});

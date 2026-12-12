import { expect, test, type Page } from '@playwright/test';

const TRANSPARENT_TILE_PNG = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
  'base64',
);

async function mockLocationRulesRoutes(page: Page) {
  await page.route('https://tile.openstreetmap.org/**', async (route) => {
    await route.fulfill({ contentType: 'image/png', body: TRANSPARENT_TILE_PNG });
  });

  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const pathname = url.pathname;
    let body: unknown = { data: [] };

    if (pathname.endsWith('/auth/me')) {
      body = {
        user: {
          id: 1,
          email: 'owner@example.test',
          name: 'Review Owner',
          role: 'super_admin',
          organization_id: 1,
          company_id: 14,
          capabilities: [
            'payroll_operations',
            'manage_organization',
            'manage_client_configuration',
            'manage_client_administration',
          ],
        },
      };
    } else if (pathname.endsWith('/companies')) {
      body = {
        companies: [
          {
            id: 14,
            name: 'Harbor Finch Kitchen',
            active: true,
            demo: true,
            pay_frequency: 'biweekly',
            active_employees: 6,
            total_employees: 6,
            payroll_environment: 'live',
            client_capabilities: ['manage_client_configuration', 'manage_client_administration'],
          },
        ],
        current_company_id: 14,
        can_switch_company: false,
      };
    } else if (pathname.endsWith('/admin/timekeeping_location_rules')) {
      body = {
        company_id: 14,
        can_manage: true,
        place_search_provider: 'nominatim',
        place_search_available: true,
        radius_bounds: { min_meters: 25, max_meters: 3000 },
        policy: {
          enforcement: 'flag',
          unavailable_action: 'flag',
          description: 'Flag for review.',
          updated_at: null,
          updated_by_name: null,
        },
        worker_notice: 'Your employer checks your location once, when you clock in on your phone.',
        sites: [
          {
            id: 31,
            name: 'Harbor Yard',
            code: 'HY',
            status: 'active',
            pin: {
              latitude: 13.4757,
              longitude: 144.7489,
              radius_meters: 150,
              label: 'Hagåtña, Guam',
              set_at: '2026-12-06T07:00:00Z',
              set_by_name: 'Rosa Admin',
            },
          },
          {
            id: 32,
            name: 'Annex',
            code: 'AX',
            status: 'active',
            pin: null,
          },
        ],
      };
    }

    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

for (const vp of [{ width: 390, height: 844 }, { width: 320, height: 568 }]) {
  test(`Site location rules preview, editor, and expanded map fill viewport with zero horizontal overflow at ${vp.width}x${vp.height}`, async ({ page }) => {
    await page.setViewportSize(vp);
    await mockLocationRulesRoutes(page);

    await page.goto('/companies/14/timekeeping-location-rules');
    await expect(page.getByRole('heading', { level: 1, name: /^Site location rules$/ })).toBeVisible();

    // Pinned site renders an inline map preview; unpinned site does not.
    const harborRow = page.locator('li', { hasText: 'Harbor Yard' }).first();
    const annexRow = page.locator('li', { hasText: 'Annex' }).first();
    await expect(harborRow.getByRole('img', { name: 'Map preview for Harbor Yard' })).toBeVisible();
    await expect(annexRow.getByRole('img')).toHaveCount(0);

    const listOverflow = await page.evaluate(() => ({
      scrollWidth: document.documentElement.scrollWidth,
      innerWidth: window.innerWidth,
    }));
    expect(listOverflow.scrollWidth, `list overflow at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(listOverflow.innerWidth);

    // Open the pin editor for the pinned site.
    await harborRow.getByRole('button', { name: 'Change pin' }).click();
    const inlineMap = harborRow.getByLabel('OpenStreetMap pin picker');
    await expect(inlineMap).toBeVisible();
    await expect(harborRow.getByRole('button', { name: /Enter coordinates \(advanced\)/i })).toHaveAttribute('aria-expanded', 'false');

    const editorOverflow = await page.evaluate(() => ({
      scrollWidth: document.documentElement.scrollWidth,
      innerWidth: window.innerWidth,
    }));
    expect(editorOverflow.scrollWidth, `editor overflow at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(editorOverflow.innerWidth);

    const inlineBox = await inlineMap.boundingBox();
    expect(inlineBox, 'inline map box').not.toBeNull();

    // Open the expanded map modal.
    await harborRow.getByRole('button', { name: /Expand map/i }).click();
    const dialog = page.getByRole('dialog');
    await expect(dialog).toBeVisible();

    const expandedMap = dialog.getByLabel('Expanded OpenStreetMap pin picker');
    await expect(expandedMap).toBeVisible();
    const expandedBox = await expandedMap.boundingBox();
    expect(expandedBox, 'expanded map box').not.toBeNull();

    // Expanded map must sit visibly above the fold and be meaningfully larger than the inline map.
    const expandedTop = expandedBox!.y;
    const expandedBottom = expandedBox!.y + expandedBox!.height;
    expect(expandedTop, `expanded top at ${vp.width}x${vp.height}`).toBeGreaterThanOrEqual(0);
    expect(expandedTop, `expanded starts above fold at ${vp.width}x${vp.height}`).toBeLessThan(vp.height * 0.45);
    expect(expandedBottom, `expanded fits viewport at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(vp.height);
    expect(
      expandedBox!.height,
      `expanded height (${Math.round(expandedBox!.height)}px) vs inline (${Math.round(inlineBox!.height)}px) at ${vp.width}x${vp.height}`,
    ).toBeGreaterThan(inlineBox!.height + 80);

    const modalOverflow = await page.evaluate(() => {
      const dlg = document.querySelector<HTMLElement>('[role="dialog"]');
      return {
        docScrollWidth: document.documentElement.scrollWidth,
        innerWidth: window.innerWidth,
        dlgScrollWidth: dlg ? dlg.scrollWidth : 0,
        dlgClientWidth: dlg ? dlg.clientWidth : 0,
      };
    });
    expect(modalOverflow.docScrollWidth, `modal doc overflow at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(modalOverflow.innerWidth);
    expect(modalOverflow.dlgScrollWidth, `modal dialog overflow at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(modalOverflow.dlgClientWidth);

    // Expanding Search & distance overlay inside the modal must not cause horizontal overflow.
    const controlsToggle = dialog.getByRole('button', { name: /Search & distance/i });
    await expect(controlsToggle).toHaveAttribute('aria-expanded', 'false');
    await controlsToggle.click();
    await expect(controlsToggle).toHaveAttribute('aria-expanded', 'true');
    await expect(dialog.getByRole('textbox', { name: 'Search address or place' })).toBeVisible();
    await expect(dialog.getByRole('textbox', { name: 'Distance', exact: true })).toBeVisible();

    const controlsOverflow = await page.evaluate(() => {
      const dlg = document.querySelector<HTMLElement>('[role="dialog"]');
      return {
        docScrollWidth: document.documentElement.scrollWidth,
        innerWidth: window.innerWidth,
        dlgScrollWidth: dlg ? dlg.scrollWidth : 0,
        dlgClientWidth: dlg ? dlg.clientWidth : 0,
      };
    });
    expect(controlsOverflow.docScrollWidth, `controls doc overflow at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(controlsOverflow.innerWidth);
    expect(controlsOverflow.dlgScrollWidth, `controls dialog overflow at ${vp.width}x${vp.height}`).toBeLessThanOrEqual(controlsOverflow.dlgClientWidth);

    await dialog.getByRole('button', { name: 'Cancel' }).click();
    await expect(dialog).toBeHidden();
  });
}

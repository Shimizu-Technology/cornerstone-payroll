import { expect, test, type Locator, type Page } from '@playwright/test';
import { employeeBaseUrl, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// iPhone Safari cut long pages off above its toolbar: the app shell was a
// fixed 100dvh box that scrolled <main>, so the document never scrolled and the
// shell could end short of the painted area. Below lg the document scrolls now.
// Emulation can't draw Safari's toolbar, so these assert the structure that
// lets it work: the document is the scroller and the last control is reachable.

const users = Array.from({ length: 14 }, (_, index) => ({
  id: index + 2,
  email: `demo.person${index + 1}@example.test`,
  name: `Demo Person ${String.fromCharCode(65 + index)}`,
  role: index % 3 ? 'accountant' : 'admin',
  organization_id: 1,
  active: true,
  created_at: '2026-09-01T00:00:00Z',
}));

// A made-up existing employee, so the edit page also shows its documents and notes cards.
const employee = {
  id: 31, company_id: 1, first_name: 'Demo', last_name: 'Worker', full_name: 'Demo Worker',
  employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly', filing_status: 'single',
  allowances: 0, additional_withholding: 0, w4_dependent_credit: 0, w4_form_version: 2025, w4_step2_multiple_jobs: false,
  w4_step4a_other_income: 0, w4_step4b_deductions: 0, hire_date: '2026-01-05', retirement_rate: 0, roth_retirement_rate: 0,
};

async function mockStaff(page: Page): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'owner@example.test', name: 'Demo Owner', role: 'super_admin', organization_id: 1, company_id: 1 } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 3, total_employees: 10, payroll_environment: 'live', client_capabilities: ['manage_client_configuration', 'manage_employee_status'] }], current_company_id: 1, can_switch_company: false };
    else if (path.endsWith('/admin/users')) body = { data: users };
    else if (path.endsWith('/employees/31')) body = { data: employee };
    else if (path.endsWith('/admin/payroll_fields')) body = { payroll_fields: [] };
    else if (path.endsWith('payroll_fields')) body = { employee_payroll_fields: [] };
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

async function expectDocumentScrolls(page: Page, main: Locator): Promise<void> {
  expect(await page.evaluate(() => document.scrollingElement!.scrollHeight > window.innerHeight)).toBe(true);
  expect(['auto', 'scroll']).not.toContain(await main.evaluate((node) => getComputedStyle(node).overflowY));
}

/**
 * Scrolls the document to the end, then checks the last control in `scope` is on screen and on top.
 * Controls inside `exclude` (a fixed action bar) don't count: the bar is what must not cover the page.
 */
async function expectLastControlReachable(page: Page, scope: Locator, exclude = ''): Promise<void> {
  await page.evaluate(() => window.scrollTo({ top: document.scrollingElement!.scrollHeight, behavior: 'instant' }));
  await expect.poll(() => page.evaluate(() => window.scrollY)).toBeGreaterThan(0);
  const result = await scope.evaluate((root, excluded) => {
    const controls = [...root.querySelectorAll<HTMLElement>('a[href], button:not([disabled]), input:not([type=hidden]), select, textarea')]
      .filter((node) => node.getClientRects().length > 0 && getComputedStyle(node).visibility !== 'hidden')
      .filter((node) => !excluded || !node.closest(excluded));
    const last = controls.at(-1)!;
    const box = last.getBoundingClientRect();
    const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    return {
      label: last.textContent?.trim() || last.getAttribute('aria-label') || last.id,
      onScreen: box.top >= 0 && box.bottom <= window.innerHeight,
      onTop: Boolean(hit && (hit === last || last.contains(hit))),
    };
  }, exclude);
  expect(result, `last control "${result.label}"`).toMatchObject({ onScreen: true, onTop: true });
}

/** At the end of the page, no content (only the padding that clears it) ends under the fixed save bar. */
async function expectNothingUnderSaveBar(page: Page): Promise<void> {
  const overlap = await page.evaluate(() => {
    const bar = document.querySelector('[aria-label="Employee form actions"]')!;
    const content = [...document.querySelectorAll<HTMLElement>('main *')]
      .filter((node) => !bar.contains(node) && !node.contains(bar) && !node.closest('[aria-hidden="true"]') && node.getClientRects().length > 0 && getComputedStyle(node).position !== 'fixed');
    return Math.max(...content.map((node) => node.getBoundingClientRect().bottom)) - bar.getBoundingClientRect().top;
  });
  expect(overlap).toBeLessThanOrEqual(0);
}

test.describe('app shell on an iPhone', () => {
  test('User Management scrolls the document to its last card', async ({ page }) => {
    await mockStaff(page);
    await page.goto('/settings/users');
    await expect(page.getByText('demo.person14@example.test').filter({ visible: true })).toBeVisible();
    const main = page.locator('main');
    await expectDocumentScrolls(page, main);
    await expectLastControlReachable(page, main);
    // The mobile top bar stays pinned while the document scrolls.
    const menu = page.getByRole('button', { name: 'Open navigation' });
    await expect(menu).toBeInViewport();
    expect((await menu.boundingBox())!.y).toBeLessThan(40);

    // scrollIntoView lands below the top bar, not under it.
    expect(await page.evaluate(() => {
      const target = [...document.querySelectorAll('main h3, main p')].find((node) => node.textContent?.includes('demo.person7@example.test'))!;
      target.scrollIntoView({ block: 'start' });
      return target.getBoundingClientRect().top - document.querySelector('[data-app-top-bar]')!.getBoundingClientRect().bottom;
    })).toBeGreaterThan(-1); // sub-pixel layout

    // The page holds still behind the navigation drawer, and scrolls again once it closes.
    await menu.click();
    await expect(page.getByRole('dialog', { name: 'Navigation' })).toBeVisible();
    expect(await page.evaluate(() => getComputedStyle(document.documentElement).overflowY)).toBe('hidden');
    await page.getByRole('button', { name: 'Close navigation' }).click();
    await expect(page.getByRole('dialog', { name: 'Navigation' })).toBeHidden();
    await expect.poll(() => page.evaluate(() => getComputedStyle(document.documentElement).overflowY)).not.toBe('hidden');

    // The command palette holds the page through the same stylesheet lock. No inline style is left
    // behind to restore in the wrong order when overlapping modals close together.
    await page.keyboard.press('Control+k');
    await expect(page.getByRole('dialog').filter({ has: page.getByRole('combobox').or(page.getByRole('textbox')) }).first()).toBeVisible();
    expect(await page.evaluate(() => getComputedStyle(document.documentElement).overflowY)).toBe('hidden');
    await page.keyboard.press('Escape');
    await expect(page.getByRole('dialog')).toHaveCount(0);
    await expect.poll(() => page.evaluate(() => getComputedStyle(document.documentElement).overflowY)).not.toBe('hidden');
    expect(await page.evaluate(() => document.documentElement.style.overflow)).toBe('');
  });

  test('the employee form keeps its last field above the fixed save bar', async ({ page }) => {
    await mockStaff(page);
    await page.goto('/companies/1/employees/new');
    const actions = page.getByRole('region', { name: 'Employee form actions' });
    await expect(actions).toBeVisible();
    await expectDocumentScrolls(page, page.locator('main'));
    await expectLastControlReachable(page, page.locator('#employee-form'));
    await expectNothingUnderSaveBar(page);
    const save = actions.getByRole('button', { name: /Create (Employee|Contractor)/ });
    expect(await save.evaluate((node) => {
      const box = node.getBoundingClientRect();
      const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
      return box.bottom <= window.innerHeight && Boolean(hit && node.contains(hit));
    })).toBe(true);
  });

  test('editing an employee keeps the documents and notes cards above the fixed save bar', async ({ page }) => {
    await mockStaff(page);
    await page.goto('/companies/1/employees/31/edit');
    await expect(page.getByRole('region', { name: 'Employee form actions' })).toBeVisible();
    await expect(page.locator('#employee-documents')).toBeVisible();
    await expectDocumentScrolls(page, page.locator('main'));
    await expectLastControlReachable(page, page.locator('main'), '[aria-label="Employee form actions"]');
    await expectNothingUnderSaveBar(page);
  });

  test('the employee app scrolls the document above its tab bar', async ({ page }) => {
    test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
    await signIn(page);
    await mockEmployeeApi(page);
    await page.goto(`${employeeBaseUrl}/my-info?${tenantQuery}`);
    await expect(page.getByRole('heading', { level: 1, name: 'My info' })).toBeVisible();
    const main = page.locator('#emp-main');
    await expectDocumentScrolls(page, main);
    await expectLastControlReachable(page, main);
    await expect(page.getByRole('navigation', { name: 'Main' })).toBeInViewport();
    // The header stays pinned while the document scrolls, and anchor jumps land below it.
    expect((await page.locator('.emp-header').boundingBox())!.y).toBe(0);
    expect(await page.evaluate(() => {
      const target = document.querySelector('#emp-main h2')!;
      target.scrollIntoView({ block: 'start' });
      return target.getBoundingClientRect().top - document.querySelector('.emp-top')!.getBoundingClientRect().bottom;
    })).toBeGreaterThan(-1); // sub-pixel layout
  });

  test('desktop keeps the sidebar and scrolls <main>', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 800 });
    await mockStaff(page);
    await page.goto('/settings/users');
    await expect(page.getByText('demo.person14@example.test').filter({ visible: true })).toBeVisible();
    expect(await page.evaluate(() => document.scrollingElement!.scrollHeight <= window.innerHeight)).toBe(true);
    expect(await page.locator('main').evaluate((node) => getComputedStyle(node).overflowY)).toBe('auto');
    expect(await page.locator('main').evaluate((node) => node.scrollHeight > node.clientHeight)).toBe(true);
    await expect(page.getByRole('button', { name: 'Open navigation' })).toBeHidden();
  });
});

import AxeBuilder from '@axe-core/playwright';
import { existsSync, readFileSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import { branding, context, detailFor, employeeBaseUrl, json, mockEmployeeApi, signIn, statements2026, tenantQuery, type EmployeeMock } from './employee-fixtures';
import { taxFormPdf } from './fixtures/synthetic-pdf';

// A worker reads a W-2GU or 1099-NEC in the app, finds a number to call from Help, and one total of
// the year's taxes on the stub. Every call is mocked with fictional data. Set E2E_SCREENSHOT_DIR to
// save screenshots, and E2E_FORMS_DIR to a folder with w2.pdf and 1099.pdf to show those instead.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const formsDir = process.env.E2E_FORMS_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string): Promise<void> {
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${page.viewportSize()?.width}-${name}.png` });
}

const W2 = { id: 12, tax_year: 2026, kind: 'w2gu', status: 'posted', corrected: false };
const NEC = { ...W2, id: 14, kind: 'form_1099_nec' };

async function openTaxForms(page: Page, form: typeof W2, body?: string): Promise<{ pdfRequests: () => string[] }> {
  await signIn(page);
  const log = await mockEmployeeApi(page, {
    taxForms: [form],
    context: { ...context, ...(form.kind === 'form_1099_nec' ? { worker_type: '1099' } : {}) },
  });
  const file = formsDir ? `${formsDir}/${form.kind === 'w2gu' ? 'w2' : '1099'}.pdf` : '';
  const pdf = existsSync(file) ? readFileSync(file) : taxFormPdf(form.kind === 'w2gu' ? 'W-2GU' : '1099-NEC');
  const asked: string[] = [];
  await page.route(`**/api/v1/employee/tax_forms/${form.id}/pdf`, (route) => {
    asked.push(route.request().headers().authorization ?? '');
    return route.fulfill({ status: 200, contentType: 'application/pdf', headers: { 'Cache-Control': 'no-store' }, body: body ?? pdf });
  });
  await page.goto(`/taxes?${tenantQuery}`);
  await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
  expect(log.requests.some(({ path }) => path.endsWith('/pdf'))).toBe(false);
  return { pdfRequests: () => asked };
}

for (const width of [390, 1280]) {
  test.describe(`reading a tax form at ${width}`, () => {
    test.use({ viewport: { width, height: width === 390 ? 844 : 900 }, isMobile: width === 390, hasTouch: width === 390 });

    for (const { form, name } of [{ form: W2, name: 'W-2GU' }, { form: NEC, name: '1099-NEC' }]) {
      test(`the ${name} opens in the app big enough to read, zooms, and closes`, async ({ page }) => {
        const scripts: string[] = [];
        page.on('request', (request) => { if (/pdfjs|pdf\.mjs|pdf\.worker/.test(request.url())) scripts.push(request.url()); });
        const { pdfRequests } = await openTaxForms(page, form);
        await snap(page, `${name}-card`);
        // pdf.js loads only when a form is opened.
        expect(scripts).toEqual([]);

        const view = page.getByRole('button', { name: `View ${name} (shows amounts)` });
        await view.click();
        const dialog = page.getByRole('dialog', { name: `2026 ${name}` });
        const canvas = dialog.getByRole('img', { name: 'Page 1' });
        await expect(canvas).toBeVisible({ timeout: 15_000 });
        expect(scripts.length).toBeGreaterThan(0);
        expect(pdfRequests()).toHaveLength(1);
        expect(pdfRequests()[0]).toMatch(/^Bearer /);
        expect(await page.content()).not.toContain('/tax_forms/');

        const scroller = dialog.getByTestId('pdf-scroller');
        const spot = () => scroller.evaluate((el) => {
          const page1 = el.querySelector('canvas')!;
          return { left: el.scrollLeft, top: el.scrollTop, box: el.clientWidth, page: page1.clientWidth, pixels: page1.width };
        });
        // 9-point amounts come out at 10px or more, from the first copy.
        const start = await spot();
        expect((9 * start.page) / 612).toBeGreaterThanOrEqual(9.9);
        expect(start.top).toBe(0);
        if (width === 390) {
          expect(start.box).toBe(390);
          // The amount boxes are on screen without moving anything: 1 and 2 on a W-2GU, 1a and 4 on a 1099-NEC (points across).
          const [from, to] = form.kind === 'w2gu' ? [331, 574] : [298, 495];
          expect(start.left).toBeLessThanOrEqual((from * start.page) / 612);
          expect(start.left + start.box).toBeGreaterThanOrEqual((to * start.page) / 612);
        }
        await expect.poll(async () => (await spot()).pixels).toBeGreaterThanOrEqual(start.page * 1.9);
        await snap(page, `${name}-open`);

        const zoomIn = dialog.getByRole('button', { name: 'Zoom in' });
        if (width === 390) expect((await zoomIn.boundingBox())!.height).toBeGreaterThanOrEqual(44);
        await zoomIn.click();
        const bigger = await spot();
        expect(bigger.page).toBeGreaterThan(start.page * 1.2);
        // Drawn again for the new size, so the print stays sharp.
        await expect.poll(async () => (await spot()).pixels).toBeGreaterThan(start.pixels * 1.2);
        await snap(page, `${name}-zoomed`);
        const zoomOut = dialog.getByRole('button', { name: 'Zoom out' });
        for (let i = 0; i < 4; i += 1) if (await zoomOut.getAttribute('aria-disabled') !== 'true') await zoomOut.click();
        const whole = await spot();
        expect(Math.abs(whole.page - whole.box)).toBeLessThanOrEqual(1);
        expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
        await snap(page, `${name}-whole-page`);

        const { violations } = await new AxeBuilder({ page }).include('[role="dialog"]').analyze();
        expect(violations.map(({ id, nodes }) => `${id}: ${nodes[0]?.html}`)).toEqual([]);

        const download = page.waitForEvent('download');
        await dialog.getByRole('button', { name: 'Download' }).click();
        expect((await download).suggestedFilename()).toBe(`${name.toLowerCase()}-2026.pdf`);

        // By keyboard: arrow keys move the page, Escape closes, and focus returns to View.
        await zoomIn.focus();
        await page.keyboard.press('Enter');
        await page.keyboard.press('Enter');
        await scroller.focus();
        await scroller.evaluate((el) => { el.scrollTop = 0; });
        await page.keyboard.press('ArrowDown');
        await expect.poll(async () => (await spot()).top).toBeGreaterThan(0);
        await page.keyboard.press('Escape');
        await expect(dialog).toHaveCount(0);
        await expect(view).toBeFocused();
      });
    }

    test('a form that can\'t be drawn says so and still offers Download', async ({ page }) => {
      await openTaxForms(page, W2, 'not a PDF');
      await page.getByRole('button', { name: /^View W-2GU/ }).click();
      const dialog = page.getByRole('dialog', { name: '2026 W-2GU' });
      await expect(dialog.getByRole('alert')).toHaveText('We couldn’t show this PDF here. Choose Download to open it on your phone or computer.');
      await expect(dialog.getByRole('button', { name: 'Download' })).toBeEnabled();
      await snap(page, 'form-cannot-open');
      await dialog.getByRole('button', { name: 'Close' }).click();
      await expect(dialog).toHaveCount(0);
    });
  });
}

test.describe('someone to call, and one tax total', () => {
  test.use({ viewport: { width: 390, height: 844 } });

  async function openHelp(page: Page, mock: EmployeeMock): Promise<void> {
    await signIn(page);
    await mockEmployeeApi(page, mock);
    await page.goto(`/help?${tenantQuery}`);
    await expect(page.getByRole('heading', { level: 1, name: 'Help' })).toBeVisible();
    await snap(page, `help-top${mock.helpContacts ? '-no-contacts' : ''}${mock.branding ? '-no-phone' : ''}`);
    await page.getByText('My bank account changed').click();
  }

  test('an answer that names someone has a button to call them', async ({ page }) => {
    await openHelp(page, {});
    const call = page.getByTestId('call-who');
    await expect(call).toHaveText('Call Rina Calvo, (671) 555-0110');
    await expect(call).toHaveAttribute('href', 'tel:6715550110');
    expect((await call.boundingBox())!.height).toBeGreaterThanOrEqual(44);
    await call.scrollIntoViewIfNeeded();
    await snap(page, 'help-answer-contact');
  });

  test('with no contacts set, it calls the company', async ({ page }) => {
    await openHelp(page, { helpContacts: [] });
    await expect(page.getByTestId('call-who')).toHaveAttribute('href', 'tel:6715550100');
    await expect(page.getByTestId('call-who')).toHaveText('Call Coral Kitchen, (671) 555-0100');
    await page.getByTestId('call-who').scrollIntoViewIfNeeded();
    await snap(page, 'help-answer-company');
  });

  test('with no phone anywhere, the words stay as they were', async ({ page }) => {
    await openHelp(page, { helpContacts: [], branding: { ...branding, main_phone: null } });
    await expect(page.locator('[data-question="bank"]')).toContainText('Ask your manager at Coral Kitchen how to update');
    await expect(page.locator('a[href^="tel:"]')).toHaveCount(0);
    await page.locator('[data-question="bank"]').scrollIntoViewIfNeeded();
    await snap(page, 'help-answer-no-phone');
  });

  for (const { name, taxes, shown } of [
    { name: 'total', taxes: '3050.00', shown: '$3,050.00' },
    { name: 'dash', taxes: null, shown: '—' },
  ]) {
    test(`the stub shows the year's taxes as one ${name}`, async ({ page }) => {
      await signIn(page);
      await mockEmployeeApi(page);
      await page.addInitScript(() => localStorage.setItem('employee-app:hide-amounts', 'false'));
      const stub = detailFor(statements2026[0]);
      await page.route(`**/api/v1/employee/statements/${statements2026[0].id}`, (route) => json(route, {
        ...stub, ytd: { ...stub.ytd, taxes }, taxes: stub.taxes.map((line, index) => (taxes === null && index === 2 ? { ...line, ytd: null } : line)),
      }));
      await page.goto(`/pay/${statements2026[0].id}?${tenantQuery}`);
      const total = page.getByTestId('ytd-taxes');
      await expect(total).toHaveText(`Total taxes taken out this year${shown}`);
      await page.getByText('This year, line by line').click();
      await total.scrollIntoViewIfNeeded();
      await snap(page, `stub-tax-${name}`);
    });
  }
});

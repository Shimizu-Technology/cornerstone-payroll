import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page, type Request } from '@playwright/test';

// p3.07 (#988): the curated public Website templates and their Contact,
// Interest, and Business Tax Inquiry forms, on a phone and a desktop. Every
// API call is mocked; page loads must make none.

const FORM_ENDPOINT = '**/api/v1/public/website_forms';
const SENSITIVE_REMINDER = "Please don't include Social Security numbers, EINs, or bank account numbers.";
const TEMPLATES = {
  accounting_tax_firm: ['', '/about', '/services', '/resources', '/contact', '/intake/business'],
  employer_business: ['', '/about', '/services', '/resources', '/contact'],
} as const;

function apiCalls(page: Page): Request[] {
  const calls: Request[] = [];
  page.on('request', (request) => {
    if (new URL(request.url()).pathname.startsWith('/api/')) calls.push(request);
  });
  return calls;
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

async function expectAccessibleMain(page: Page): Promise<void> {
  const result = await new AxeBuilder({ page }).include('main')
    .withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa']).analyze();
  expect(result.violations.map(({ id, nodes }) => ({ id, targets: nodes.map((node) => node.target) }))).toEqual([]);
}

async function expectTouchTarget(page: Page, name: string | RegExp): Promise<void> {
  const box = await page.getByRole('button', { name }).boundingBox();
  expect(box?.height ?? 0).toBeGreaterThanOrEqual(44);
}

for (const width of [390, 1280]) {
  test.describe(`public Website templates at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: 900 });
    });

    for (const [template, paths] of Object.entries(TEMPLATES)) {
      test(`${template} pages render from site data with no API calls, no sideways scroll, and no axe violations`, async ({ page }) => {
        const calls = apiCalls(page);
        for (const subPath of paths) {
          await page.goto(`/website-preview/${template}${subPath}`);
          await expect(page.getByRole('heading', { level: 1 })).toHaveCount(1);
          await expect(page.getByText("We couldn't find that page")).toHaveCount(0);
          await expectNoSidewaysScroll(page);
          await expectAccessibleMain(page);
        }
        expect(calls.map((request) => request.url())).toEqual([]);
      });
    }

    test('navigates between pages from the site menu', async ({ page }) => {
      await page.goto('/website-preview/employer_business');
      const aboutLink = page.getByRole('navigation', { name: 'Main' }).getByRole('link', { name: 'About', exact: true });
      if (width < 768) {
        await expect(aboutLink).toHaveCount(0);
        await expectTouchTarget(page, 'Open menu');
        await page.getByRole('button', { name: 'Open menu' }).click();
      }
      const box = await aboutLink.boundingBox();
      expect(box?.height ?? 0).toBeGreaterThanOrEqual(44);
      await aboutLink.click();
      await expect(page).toHaveURL(/\/website-preview\/employer_business\/about$/);
      await expect(page.getByRole('heading', { level: 1, name: 'About' })).toBeVisible();
      await expectNoSidewaysScroll(page);
    });

    test('sends a contact message and confirms it right away', async ({ page }) => {
      let body: Record<string, unknown> | undefined;
      await page.route(FORM_ENDPOINT, async (route) => {
        body = route.request().postDataJSON();
        expect(route.request().headers()['authorization']).toBeUndefined();
        await route.fulfill({ status: 201, json: { status: 'received', reference: 'ref-1', sensitive_data_removed: false } });
      });
      await page.goto('/website-preview/accounting_tax_firm/contact');
      await expect(page.getByText(SENSITIVE_REMINDER)).toBeVisible();

      await page.getByRole('textbox', { name: /Your name/ }).fill('Dana Synthetic');
      await page.getByRole('textbox', { name: /^Email/ }).fill('dana@example.test');
      await page.getByRole('textbox', { name: /How can we help/ }).fill('Can you help with my quarterly filing?');
      await expectTouchTarget(page, 'Send message');
      await page.getByRole('button', { name: 'Send message' }).click();

      await expect(page.getByRole('heading', { name: 'Thanks, we got your message' })).toBeVisible();
      expect(body).toMatchObject({ form_kind: 'contact', name: 'Dana Synthetic', email: 'dana@example.test', source_path: '/contact' });
      expect(body).not.toHaveProperty('website_url');
      await expectNoSidewaysScroll(page);
    });

    test('sends an interest request from the employer services page', async ({ page }) => {
      let body: Record<string, unknown> | undefined;
      await page.route(FORM_ENDPOINT, async (route) => {
        body = route.request().postDataJSON();
        await route.fulfill({ status: 201, json: { status: 'received', reference: 'ref-2', sensitive_data_removed: false } });
      });
      await page.goto('/website-preview/employer_business/services');
      await expect(page.getByText(SENSITIVE_REMINDER)).toHaveCount(0);

      await page.getByRole('textbox', { name: /Your name/ }).fill('Lee Synthetic');
      await page.getByRole('textbox', { name: /^Email/ }).fill('lee@example.test');
      await page.getByRole('textbox', { name: /Business or event name/ }).fill('Lee Café');
      await page.getByRole('button', { name: 'Send my interest' }).click();

      await expect(page.getByRole('heading', { name: 'Thanks, we got your message' })).toBeVisible();
      expect(body).toMatchObject({ form_kind: 'interest', business_name: 'Lee Café', source_path: '/services' });
    });

    test('sends a business tax inquiry and says when sensitive numbers were removed', async ({ page }) => {
      let body: Record<string, unknown> | undefined;
      await page.route(FORM_ENDPOINT, async (route) => {
        body = route.request().postDataJSON();
        await route.fulfill({ status: 201, json: { status: 'received', reference: 'ref-3', sensitive_data_removed: true } });
      });
      await page.goto('/website-preview/accounting_tax_firm/intake/business');
      await expect(page.getByRole('heading', { level: 1, name: 'Business tax inquiry' })).toBeVisible();
      await expect(page.getByText(SENSITIVE_REMINDER)).toBeVisible();

      await page.getByRole('textbox', { name: /Your name/ }).fill('Kai Synthetic');
      await page.getByRole('textbox', { name: /^Email/ }).fill('kai@example.test');
      await page.getByRole('textbox', { name: /Business name/ }).fill('Kai Charters LLC');
      await page.getByRole('combobox', { name: /Business type/ }).selectOption('llc');
      await page.getByRole('checkbox', { name: 'Business tax return' }).check();
      await page.getByText('Phone', { exact: true }).click();
      await page.getByRole('textbox', { name: /Anything else/ }).fill('Our EIN is 98-7654321.');
      await expectNoSidewaysScroll(page);
      await page.getByRole('button', { name: 'Send inquiry' }).click();

      await expect(page.getByRole('status')).toContainText('removed what looked like a Social Security, tax ID, or bank number');
      expect(body).toMatchObject({
        form_kind: 'business_tax_inquiry', business_name: 'Kai Charters LLC', entity_type: 'llc',
        services: ['business_tax_return'], preferred_contact: 'phone', source_path: '/intake/business',
      });
    });

    test('keeps answers and shows the office phone and email when the form API is unreachable', async ({ page }) => {
      await page.route(FORM_ENDPOINT, (route) => route.abort('connectionrefused'));
      await page.goto('/website-preview/employer_business/contact');

      await page.getByRole('textbox', { name: /Your name/ }).fill('Dana Synthetic');
      await page.getByRole('textbox', { name: /^Email/ }).fill('dana@example.test');
      await page.getByRole('textbox', { name: /How can we help/ }).fill('Do you cater weddings?');
      await page.getByRole('button', { name: 'Send message' }).click();

      const fallback = page.getByRole('alert');
      await expect(fallback).toContainText("We couldn't send your message right now.");
      await expect(fallback.getByRole('link', { name: 'Call (671) 555-0187' })).toHaveAttribute('href', 'tel:6715550187');
      await expect(fallback.getByRole('link', { name: 'Email hello@reef-and-rye.example.test' })).toHaveAttribute('href', 'mailto:hello@reef-and-rye.example.test');
      await expect(page.getByRole('textbox', { name: /How can we help/ })).toHaveValue('Do you cater weddings?');
      await expectNoSidewaysScroll(page);
      await expectAccessibleMain(page);
    });

    test('offers both templates from an unknown preview key with a neutral title and no API calls', async ({ page }) => {
      const calls = apiCalls(page);
      await page.goto('/website-preview/not_a_template');
      await expect(page.getByRole('heading', { level: 1, name: 'No website template here' })).toBeVisible();
      await expect(page).toHaveTitle('Website template preview');
      await expectNoSidewaysScroll(page);
      await page.getByRole('link', { name: 'Small Business Employer' }).click();
      await expect(page).toHaveURL(/\/website-preview\/employer_business$/);
      await expect(page.getByRole('heading', { level: 1, name: 'Baked fresh before sunrise' })).toBeVisible();
      expect(calls.map((request) => request.url())).toEqual([]);
    });

    test('asks for a shorter message on 413 and keeps the answers', async ({ page }) => {
      await page.route(FORM_ENDPOINT, (route) => route.fulfill({ status: 413, json: { code: 'website_form_too_large' } }));
      await page.goto('/website-preview/accounting_tax_firm/contact');

      await page.getByRole('textbox', { name: /Your name/ }).fill('Dana Synthetic');
      await page.getByRole('textbox', { name: /^Email/ }).fill('dana@example.test');
      await page.getByRole('textbox', { name: /How can we help/ }).fill('A very long question');
      await page.getByRole('button', { name: 'Send message' }).click();

      await expect(page.getByText('Your message is too long to send. Shorten it and try again.')).toBeVisible();
      await expect(page.getByRole('textbox', { name: /How can we help/ })).toBeFocused();
      await expect(page.getByRole('textbox', { name: /How can we help/ })).toHaveValue('A very long question');
    });

    test('shows the same fallback when the API answers 503', async ({ page }) => {
      await page.route(FORM_ENDPOINT, (route) => route.fulfill({ status: 503, json: { code: 'website_forms_unavailable' } }));
      await page.goto('/website-preview/accounting_tax_firm/contact');

      await page.getByRole('textbox', { name: /Your name/ }).fill('Dana Synthetic');
      await page.getByRole('textbox', { name: /^Email/ }).fill('dana@example.test');
      await page.getByRole('textbox', { name: /How can we help/ }).fill('Hello');
      await page.getByRole('button', { name: 'Send message' }).click();

      await expect(page.getByRole('alert').getByRole('link', { name: 'Call (671) 555-0142' })).toBeVisible();
    });
  });
}

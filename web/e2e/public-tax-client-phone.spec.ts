import { expect, test, type Locator, type Page, type Route } from '@playwright/test';
import type { TaxPortalBill, TaxPortalDocument, TaxPortalReturn } from '../src/services/tax-portal';
import { askedReturn, BILL_BELOW, clientFile, clientReturn, NOTHING_TO_DO, paperRequest, quietReturn, steps } from '../src/test-support/tax-client-return';

// What a tax client sees on their phone (p2.86), at 390px and 1280px: the link
// from an email, what we need, sending it, and seeing that it is in; nothing to
// do; two returns; a bill; a refused file; a slow connection; long names; very
// large text; and the keyboard alone. The API is mocked, and every person,
// firm, file and amount is made up. E2E_SCREENSHOT_DIR saves pictures.

const HOST = 'sample-firm.portal.example.test';
/** "Now", so "by Mar 10" never turns into a date in another year. */
const NOW = new Date('2027-02-20T02:00:00Z');
const EMAIL_LINK = `/returns/71?profile=11&portalHost=${HOST}`;
const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 900 }, mobile: false },
] as const;
const W2 = paperRequest({ note: 'From your job. Your employer mails it in January.', needed_by: '2027-03-10' });
const PHOTO = { name: 'photo-of-w2.jpg', mimeType: 'image/jpeg', buffer: Buffer.from('made-up picture') };
const BILL: TaxPortalBill = {
  status: 'due', fee_cents: 15_000, paid_cents: 0, credit_cents: 0, overpaid_cents: 0, balance_cents: 15_000, due_on: '2027-03-31',
  how_to_pay: 'Pay by cash or check at our office, Monday to Friday, 8am to 5pm.',
};

type Refusal = { status: number; body: { error: string; code: string } };

class ClientSide {
  firmName = 'Island Breeze Tax';
  documents: TaxPortalDocument[] = [];
  refuse: Refusal | null = null;
  /** Holds an upload until the test lets it go. */
  slow: Promise<void> | null = null;
  uploads = 0;
  /** What was typed in "Add a note" with the last file. */
  note: string | null = null;
  /** The server hasn't been updated yet: it answers without the words these pages show. */
  outdated = false;
  returns: TaxPortalReturn[];

  constructor(...returns: TaxPortalReturn[]) {
    this.returns = returns;
  }

  async open(page: Page, path = EMAIL_LINK): Promise<void> {
    await page.clock.setFixedTime(NOW);
    await page.route('**/api/v1/**', (route) => this.answer(route));
    await page.goto(path);
  }

  private async answer(route: Route): Promise<void> {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    const link = {
      id: 11, organization_id: 1, organization_name: this.firmName, portal_host_label: 'sample-firm', portal_url: `https://${HOST}`, tax_client_id: 111,
      relationship: 'self', authorization_basis: 'self', notification_preference: 'email', accepted_at: '2027-01-02T00:00:00Z',
    };
    const user = { id: 5, email: 'avery.sample@example.test', name: 'Avery Sample', role: 'tax_client' };
    if (path === '/public/tax_portal_branding') return json({ name: this.firmName, portal_host_label: 'sample-firm' });
    if (path === '/auth/me') return json({ user, roles: { tax_client: true, tax_client_links_count: 1 }, tax_portal_workspaces: [] });
    if (path === '/tax_portal/context') return json({ user, organization: { id: 1, name: this.firmName, portal_host_label: 'sample-firm', portal_url: `https://${HOST}` }, active_link: link, links: [link] });
    if (this.outdated && path.startsWith('/tax_portal/returns')) {
      const old = { id: 71, tax_year: 2026, form_type: '1040', stage: { name: 'Documents', action: 'documents_needed' }, document_requests: [] };
      return json(path === '/tax_portal/returns' ? { returns: [old] } : { return: old, documents: [] });
    }
    if (path === '/tax_portal/returns') return json({ returns: this.returns });
    const match = /^\/tax_portal\/returns\/(\d+)(\/documents)?$/.exec(path);
    const shown = this.returns.find((item) => item.id === Number(match?.[1]));
    if (!match || !shown) return json({ error: 'Not found' }, 404);
    if (!match[2]) return json({ return: { ...shown, other_returns_count: this.returns.length - 1 } });
    if (request.method() === 'GET') return json({ documents: this.documents, meta: { truncated: false } });
    this.uploads += 1;
    this.note = /name="description"\r\n\r\n([^\r]*)/.exec(request.postDataBuffer()?.toString('utf8') ?? '')?.[1] ?? null;
    await this.slow;
    if (this.refuse) return json(this.refuse.body, this.refuse.status);
    return json(this.receive(shown), 201);
  }

  /** The file answers the first paper still needed. */
  private receive(shown: TaxPortalReturn): unknown {
    const document = clientFile({ id: 800 + this.uploads, filename: PHOTO.name, content_type: 'image/jpeg', upload_source: 'portal', uploaded_by_you: true, created_at: NOW.toISOString() });
    this.documents = [document, ...this.documents];
    const paper = shown.document_requests.find((request) => request.status === 'needed');
    if (!paper) return { document };
    const received = { ...paper, status: 'received' as const, received_at: NOW.toISOString(), document_id: document.id };
    const requests = shown.document_requests.map((request) => (request.id === paper.id ? received : request));
    this.returns = this.returns.map((item) => (item.id === shown.id ? askedReturn(requests, { bill: shown.bill }) : item));
    return { document, document_request: { outcome: 'received', request: received } };
  }
}

async function noSidewaysScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll, `page is ${widths.scroll}px wide in a ${widths.inner}px window`).toBeLessThanOrEqual(widths.inner);
}

/** Everything that can be pressed is at least 44px tall, on a phone. */
async function bigEnoughToTap(page: Page): Promise<void> {
  const small = await page.locator('main').locator('a, button, summary, select').evaluateAll((items) => items
    .filter((item) => item.getClientRects().length > 0 && item.getBoundingClientRect().height < 43.5)
    .map((item) => `${item.textContent} ${item.getBoundingClientRect().height}`));
  expect(small).toEqual([]);
}

async function picture(page: Page, name: string): Promise<void> {
  const dir = process.env.E2E_SCREENSHOT_DIR;
  if (dir) await page.screenshot({ path: `${dir}/after-${page.viewportSize()?.width}-${name}.png`, fullPage: true, animations: 'disabled' });
}

async function pick(page: Page, button: Locator, press: () => Promise<void> = () => button.click()): Promise<void> {
  const chooser = page.waitForEvent('filechooser');
  await press();
  await (await chooser).setFiles(PHOTO);
}

const headline = (page: Page, name: string) => page.getByRole('heading', { level: 1, name, exact: true });

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`A tax client at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    test('opens the email’s link, sees the one paper we need, sends it and sees it is in', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]));
      await client.open(page);
      await expect(headline(page, 'We need one paper from you')).toBeVisible();
      await expect(page.getByText('We need it by Mar 10', { exact: true })).toBeVisible();
      await expect(page.getByText('From your job. Your employer mails it in January.')).toBeVisible();
      await expect(page.getByRole('list', { name: 'Where your return is' }).locator('[aria-current="step"]')).toContainText('Papers');
      const send = page.getByRole('button', { name: 'Send W-2' });
      // What to do is on the first screen, without scrolling.
      await expect(send).toBeInViewport({ ratio: 1 });
      await noSidewaysScroll(page);
      if (mobile) await bigEnoughToTap(page);
      await picture(page, 'one-paper');

      // Two taps and the phone's own picker.
      await pick(page, send);
      await expect(page.getByText(PHOTO.name)).toBeVisible();
      await expect(page.getByText('Add a note')).toBeVisible();
      await expect(page.getByLabel('Note for our office')).toBeHidden();
      if (mobile) await bigEnoughToTap(page);
      await picture(page, 'ready-to-send');
      await page.getByRole('button', { name: 'Send it' }).click();
      await expect(headline(page, 'We have your papers')).toBeVisible();
      await expect(page.getByText('Thanks, we got “W-2”. If there’s a problem with the file, it will say so here.')).toBeVisible();
      await expect(page.getByText(`We’re looking them over. ${NOTHING_TO_DO}`)).toBeVisible();
      await expect(page.getByRole('list', { name: 'Your papers' }).getByText(PHOTO.name)).toBeVisible();
      expect(client.uploads).toBe(1);
      expect(client.note).toBeNull();
      await noSidewaysScroll(page);
      await picture(page, 'sent');
    });

    test('can add a note to a paper we asked for', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]));
      await client.open(page);
      await pick(page, page.getByRole('button', { name: 'Send W-2' }));
      await page.getByText('Add a note').click();
      await page.getByLabel('Note for our office').fill('This is from my second job');
      await noSidewaysScroll(page);
      if (mobile) await bigEnoughToTap(page);
      await picture(page, 'note');
      await page.getByRole('button', { name: 'Send it' }).click();
      await expect(headline(page, 'We have your papers')).toBeVisible();
      expect(client.note).toBe('This is from my second job');
    });

    test('while the server is being updated, is told to try again instead of shown a blank page', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]));
      client.outdated = true;
      await client.open(page);
      await expect(page.getByText('This return couldn’t be loaded. Check your internet connection and try again.')).toBeVisible();
      client.outdated = false;
      await page.getByRole('button', { name: 'Try again' }).click();
      await expect(headline(page, 'We need one paper from you')).toBeVisible();
      client.outdated = true;
      await page.goto(`/returns?all=1&profile=11&portalHost=${HOST}`);
      await expect(page.getByText('Your returns couldn’t be loaded. Check your internet connection and try again.')).toBeVisible();
    });

    test('sees when a signature wasn’t needed', async ({ page }) => {
      await new ClientSide(quietReturn({
        headline: 'We’re finishing your return', steps: steps('signed').map((step) => (step.key === 'signing' ? { ...step, state: 'not_needed' as const } : step)),
      })).open(page);
      await expect(page.getByRole('list', { name: 'Where your return is' }).getByText('Not needed')).toBeVisible();
      await noSidewaysScroll(page);
      await picture(page, 'no-signature');
    });

    test('sees plainly that there is nothing to do', async ({ page }) => {
      await new ClientSide(quietReturn()).open(page);
      await expect(headline(page, 'We’re preparing your return')).toBeVisible();
      await expect(page.getByText(NOTHING_TO_DO)).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Your bill' })).toHaveCount(0);
      await expect(page.getByText(/\$|owe/)).toHaveCount(0);
      await expect(page.getByText(/portal|stage|tax preparer/i)).toHaveCount(0);
      await noSidewaysScroll(page);
      if (mobile) await bigEnoughToTap(page);
      await picture(page, 'nothing-needed');
    });

    test('with two returns, sees first the one that needs something', async ({ page }) => {
      const client = new ClientSide(
        quietReturn(), askedReturn([W2], { id: 72, title: '2025 corrected tax return' }),
        quietReturn({ id: 73, title: '2024 tax return', headline: 'Your 2024 return is finished', finished: true, steps: steps('done') }),
      );
      await client.open(page, `/returns?profile=11&portalHost=${HOST}`);
      const open = page.getByRole('list', { name: 'Returns we’re working on' }).getByRole('link');
      await expect(open).toHaveText([/2025 corrected tax return\s*We need one paper from you/, /2026 tax return\s*We’re preparing your return/]);
      await expect(page.getByText('Your 2024 return is finished')).toBeHidden();
      await page.getByText('Finished (1)').click();
      await expect(page.getByText('Your 2024 return is finished')).toBeVisible();
      await noSidewaysScroll(page);
      if (mobile) await bigEnoughToTap(page);
      await picture(page, 'two-returns');
      await open.first().click();
      await expect(headline(page, 'We need one paper from you')).toBeVisible();
      await page.getByRole('link', { name: 'Your other returns' }).click();
      await expect(open).toHaveCount(2);
    });

    test('with one return still open, goes straight to it and can still reach the others', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]), quietReturn({ id: 73, title: '2024 tax return', headline: 'Your 2024 return is finished', finished: true }));
      await client.open(page, `/returns?profile=11&portalHost=${HOST}`);
      await expect(page).toHaveURL(/\/returns\/71\?profile=11/);
      await expect(page.getByRole('button', { name: 'Send W-2' })).toBeVisible();
      await page.getByRole('link', { name: 'Your other returns' }).click();
      await expect(page.getByText('Finished (1)')).toBeVisible();
    });

    test('sees what they owe us once the office shows it', async ({ page }) => {
      await new ClientSide(quietReturn({ bill: BILL, line: BILL_BELOW, action_needed: true })).open(page);
      await expect(page.getByText(BILL_BELOW)).toBeVisible();
      const bill = page.getByRole('region', { name: 'Your bill' });
      await expect(bill.getByText('$150.00', { exact: true })).toBeVisible();
      await expect(bill.getByText('This is our fee for preparing your return. It isn’t your tax. Please pay by Mar 31.')).toBeVisible();
      await expect(bill.getByText(/Pay by cash or check at our office/)).toBeVisible();
      await noSidewaysScroll(page);
      await picture(page, 'bill');
    });

    test('is told what to do about a file we can’t take, and tries again', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]));
      client.refuse = { status: 422, body: { error: 'That kind of file can’t be used', code: 'tax_document_file_invalid' } };
      await client.open(page);
      await pick(page, page.getByRole('button', { name: 'Send W-2' }));
      await page.getByRole('button', { name: 'Send it' }).click();
      await expect(page.getByText('That kind of file can’t be used. Nothing was sent. Choose a PDF or take a photo.')).toBeVisible();
      await expect(headline(page, 'We need one paper from you')).toBeVisible();
      await picture(page, 'refused-file');
      client.refuse = null;
      await pick(page, page.getByRole('button', { name: 'Send W-2' }));
      await expect(page.getByText(/That kind of file/)).toHaveCount(0);
      await page.getByRole('button', { name: 'Send it' }).click();
      await expect(headline(page, 'We have your papers')).toBeVisible();
    });

    test('on a slow connection, is told to wait and can’t send twice', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]));
      let finish: () => void = () => undefined;
      client.slow = new Promise((resolve) => { finish = resolve; });
      await client.open(page);
      await pick(page, page.getByRole('button', { name: 'Send W-2' }));
      await page.getByRole('button', { name: 'Send it' }).click();
      await expect(page.getByText('Sending your file. Keep this page open until it’s done.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Sending…' })).toBeDisabled();
      await expect(page.getByRole('button', { name: 'Choose a different one' })).toBeDisabled();
      await picture(page, 'sending');
      finish();
      await expect(headline(page, 'We have your papers')).toBeVisible();
      expect(client.uploads).toBe(1);
    });

    test('fits long names, and text at twice the size', async ({ page }) => {
      const long = paperRequest({
        label: 'Statement of benefits from the Retirement and Survivors Insurance Program for 2026',
        note: `The one with the barcode at the bottom, sent to your old address.\nReference ${'1234567890'.repeat(5)}`, needed_by: '2027-03-10',
      });
      const client = new ClientSide(askedReturn([long], { bill: BILL }));
      client.firmName = 'Island Breeze Bookkeeping, Payroll and Income Tax Services of the Northern Villages';
      client.documents = [clientFile({ filename: `${'scan-of-my-rental-income-letter-'.repeat(4)}.pdf` })];
      await client.open(page);
      await expect(page.getByRole('button', { name: `Send ${long.label}` })).toBeVisible();
      await expect(page.getByRole('button', { name: /^Download scan-of/ })).toBeVisible();
      await noSidewaysScroll(page);
      await picture(page, 'long-names');

      await page.evaluate(() => { document.documentElement.style.fontSize = '200%'; });
      await noSidewaysScroll(page);
      await picture(page, 'text-200');
      const cut = await page.locator('main').locator('h1, h2, p, button, a, li').evaluateAll((items) => items
        .filter((item) => item.getClientRects().length > 0 && !item.classList.contains('sr-only') && item.scrollWidth > item.clientWidth + 1 && getComputedStyle(item).display !== 'inline')
        .map((item) => item.textContent?.slice(0, 60)));
      expect(cut).toEqual([]);
    });

    test('can do all of it from the keyboard', async ({ page }) => {
      const client = new ClientSide(askedReturn([W2]));
      await client.open(page);
      const send = page.getByRole('button', { name: 'Send W-2' });
      await expect(send).toBeVisible();
      for (let presses = 0; presses < 25 && !(await send.evaluate((button) => button === document.activeElement)); presses += 1) await page.keyboard.press('Tab');
      await expect(send).toBeFocused();
      await pick(page, send, () => page.keyboard.press('Enter'));
      const confirm = page.getByRole('button', { name: 'Send it' });
      await expect(confirm).toBeFocused();
      await page.keyboard.press('Enter');
      // What happened takes the focus the button had, so it is read out.
      await expect(page.locator(':focus')).toContainText('Thanks, we got “W-2”');
      await page.keyboard.press('Tab');
      await expect(page.locator(':focus')).toHaveRole('button');
    });

    test('with no paper named, says what it is as it is sent', async ({ page }) => {
      const client = new ClientSide(clientReturn());
      await client.open(page);
      await expect(headline(page, 'We need papers from you')).toBeVisible();
      await pick(page, page.getByRole('button', { name: 'Send a paper' }));
      await expect(page.getByLabel('What is it?')).toBeFocused();
      await page.getByLabel('What is it?').selectOption({ label: 'W-2' });
      if (mobile) await bigEnoughToTap(page);
      await page.getByRole('button', { name: 'Send it' }).click();
      await expect(page.getByText(/^Thanks, we got “photo-of-w2\.jpg”/)).toBeVisible();
    });
  });
}

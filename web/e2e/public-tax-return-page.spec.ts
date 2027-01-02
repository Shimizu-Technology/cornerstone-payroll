import { expect, test, type Locator, type Page } from '@playwright/test';
import { ReturnDesk, STAGES, unfold } from './helpers/tax-return-page-mock';

// The one page for a return (Tax slice 5), on a phone and on a laptop: a whole
// return and a whole letter done from the next-step box alone, the review and
// signature rules, every old address, and nothing typed lost. Every person,
// file and amount is made up. E2E_EVIDENCE_DIR saves pictures.

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'laptop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;
const PDF = { mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 sample') };

const box = (page: Page): Locator => page.getByRole('region', { name: 'Next step' });
const step = (page: Page, text: string) => expect(box(page).getByRole('heading', { level: 2 })).toHaveText(text);
const press = (page: Page, name: string) => box(page).getByRole('button', { name, exact: true }).click();
const dialogButton = (page: Page, name: string) => page.getByRole('dialog').getByRole('button', { name, exact: true }).click();

async function noSideScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll).toBeLessThanOrEqual(widths.inner);
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`A return on one page, ${name}`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile, reducedMotion: 'reduce' });

    const shot = async (page: Page, title: string, fullPage = true) => {
      if (!process.env.E2E_EVIDENCE_DIR) return;
      if (fullPage) await page.evaluate(() => { window.scrollTo(0, 0); document.getElementById('main-content')?.scrollTo(0, 0); });
      await page.waitForTimeout(300);
      // On a laptop the page's own area scrolls, not the document, so a tall window shows all of it.
      if (fullPage && !mobile) {
        await page.setViewportSize({ width: viewport.width, height: 1500 });
        await page.waitForTimeout(700);
      }
      await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/${title}-${viewport.width}.png`, fullPage, animations: 'disabled' });
      if (fullPage && !mobile) await page.setViewportSize(viewport);
    };

    test('goes from just in to closed with the next-step box alone', async ({ page }) => {
      const desk = new ReturnDesk();
      await desk.open(page);
      await step(page, 'Check what papers we have');
      await shot(page, 'new-return');

      await press(page, 'Ask for papers');
      const ask = page.getByRole('dialog', { name: 'Ask for papers' });
      await ask.getByRole('button', { name: 'W-2', exact: true }).click();
      await ask.getByRole('button', { name: 'Ask the client' }).click();
      await step(page, 'Waiting for W-2');

      await press(page, 'It’s here');
      const came = page.getByRole('dialog');
      await came.getByRole('radio', { name: /paper/i }).check();
      await came.getByRole('button', { name: 'Mark received' }).click();
      await step(page, 'Papers are all in, start it');
      await press(page, 'Start preparing');
      await step(page, 'Prepare the return');

      await box(page).getByLabel('Who reviews it').selectOption({ label: 'Tina Flores' });
      await press(page, 'Send for review');
      await step(page, 'With Tina for review');
      await expect(page.getByText('Sent to In Review for Tina Flores.')).toBeVisible();

      // Tina opens the same page and approves; the client's email is said beside the button.
      desk.me = 'tina';
      await page.reload();
      await step(page, 'Ready for your review');
      await press(page, 'Approve');
      await expect(page.getByRole('dialog').getByRole('checkbox', { name: 'Email the client' })).toBeChecked();
      await dialogButton(page, 'Approve and move to Ready to Sign');
      await step(page, 'Tomas needs to sign');

      await press(page, 'Add the signed form');
      const add = page.getByRole('dialog', { name: 'Add the signed form' });
      await add.getByLabel('Choose the file').setInputFiles({ name: 'form-8879-signed.pdf', ...PDF });
      await add.getByRole('button', { name: 'Save and move to Filing' }).click();
      await step(page, 'File it, then record it here');

      await press(page, 'Record the filing');
      await page.getByRole('dialog').getByLabel('Guam DRT confirmation number').fill('DRT-SAMPLE-1');
      await dialogButton(page, 'Save and mark ready for pickup');
      await step(page, 'Ready for pickup. Tomas owes $225');
      await shot(page, 'ready-for-pickup');

      await press(page, 'Take payment and close');
      await expect(page.getByRole('dialog').getByLabel('Amount received ($)')).toHaveValue('225.00');
      await dialogButton(page, 'Take payment and close');
      await step(page, 'Finished');
      await expect(page.getByText('Step 8 of 8: Complete')).toBeAttached();
      await noSideScroll(page);
      await shot(page, 'finished');
      expect([desk.stage.name, desk.filing, desk.signature, desk.paid]).toEqual(['Complete', 'filed_drt', 'signed', 22_500]);
    });

    test('a reviewer sends it back with a note, and the preparer sees why', async ({ page }) => {
      const desk = new ReturnDesk({ me: 'tina', stageId: 4, reviewer: 'tina' });
      await desk.open(page);
      await step(page, 'Ready for your review');
      await shot(page, 'review', false);
      await press(page, 'Send back');
      await dialogButton(page, 'Send back');
      await expect(page.getByText('Write what needs fixing.')).toBeVisible();
      await page.getByLabel('What needs fixing?').fill('The W-2 wages don’t match');
      await dialogButton(page, 'Send back');
      await expect(page.getByText('Sent back to In Preparation.')).toBeVisible();
      await expect(box(page).getByText('Tina Flores sent it back: The W-2 wages don’t match.')).toBeVisible();
    });

    test('a preparer who can’t approve sees who has it and can change that, and nothing else', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 4, reviewer: 'tina' });
      await desk.open(page);
      await step(page, 'With Tina for review');
      await expect(box(page).getByText('Tina Flores will approve it or send it back.')).toBeVisible();
      await expect(box(page).getByRole('button')).toHaveCount(0);
      await box(page).getByLabel('Who reviews it').selectOption({ label: 'Ray Santos' });
      await step(page, 'With Ray for review');
    });

    test('a return nobody prepared sends staff to the picker that says who has it', async ({ page }) => {
      const desk = new ReturnDesk({ me: 'tina', stageId: 4, preparer: null });
      await desk.open(page);
      await press(page, 'Choose who prepared it');
      const picker = page.getByRole('combobox', { name: /^Person assigned to/ });
      await expect(picker).toBeFocused();
      await picker.selectOption({ label: 'Joel Ada' });
      await step(page, 'Ready for your review');
    });

    test('a filing without a review or a signature is refused in the server’s words, with the way to fix it', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 3 });
      await desk.open(page);
      const card = page.getByRole('region', { name: 'Review, signature, filing' });
      await card.getByRole('button', { name: 'Change signature or filing' }).click();
      const form = page.getByRole('dialog');
      await form.getByLabel('Filing', { exact: true }).selectOption('filed_drt');
      await form.getByLabel('Guam DRT confirmation number').fill('DRT-SAMPLE-2');
      await form.getByRole('button', { name: 'Save filing details' }).click();
      await expect(form.getByText('This return needs to be reviewed and approved first. Nothing was saved.')).toBeVisible();
      await expect(form.getByRole('button', { name: 'Send for review' })).toBeVisible();

      desk.approvedBy = 'Tina Flores';
      await form.getByRole('button', { name: 'Save filing details' }).click();
      await expect(form.getByText(/needs a signed or waived signature before it can be filed.*Nothing was saved\./)).toBeVisible();
      await shot(page, 'filing-refused', false);
      await form.getByRole('button', { name: 'Mark as signed' }).click();
      await form.getByRole('button', { name: 'Save filing details' }).click();
      await step(page, 'Ready for pickup. Tomas owes $225');
      expect(desk.drt).toBe('DRT-SAMPLE-2');
    });

    test('a move to Filing without a signature says why and offers the signed form', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 5, approvedBy: 'Tina Flores', signature: 'requested' });
      await desk.open(page);
      await page.getByRole('combobox', { name: /^Status for/ }).selectOption({ label: 'Filing' });
      await expect(page.getByText(/needs a signed or waived signature.*It stayed where it was\./)).toBeVisible();
      await page.getByRole('button', { name: 'Mark as signed' }).click();
      await expect(page.getByText('Moved to Filing. It’s marked signed.')).toBeVisible();
      expect([desk.stage.name, desk.signature]).toEqual(['Filing', 'signed']);
    });

    test('a letter goes from logged to closed, with no review and no signature', async ({ page }) => {
      const desk = new ReturnDesk({ letter: true, due: null, fee: 0 });
      await desk.open(page);
      await step(page, 'Answer the letter');
      await shot(page, 'letter');
      await page.getByLabel('Answer by').fill('2027-03-01');
      await page.getByRole('button', { name: 'Save date' }).click();
      await expect(page.getByText('Answer by Mar 1, 2027. Saved.')).toBeVisible();
      await expect(page.getByText(/signature|reviewer/i)).toHaveCount(0);
      await press(page, 'Mark as answered');
      const form = page.getByRole('dialog');
      await expect(form.getByLabel('Taxpayer’s signature')).toHaveCount(0);
      await form.getByRole('button', { name: 'Save the answer' }).click();
      await step(page, 'Answer recorded. Close it when you’re done');
      await expect(box(page).getByText('null')).toHaveCount(0);
      await press(page, 'Close it');
      await step(page, 'Finished');
      expect([desk.stage.name, desk.signature]).toEqual(['Complete', 'waived']);
    });

    test('every old address opens the page at its part, in view and with the focus there', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 7, approvedBy: 'Tina Flores', signature: 'signed', filing: 'filed_drt', filedAt: '2027-02-14T01:00:00Z' });
      for (let index = 1; index <= 8; index += 1) desk.addFile(`paper-${index}.pdf`, 'w2');
      for (const [part, heading] of [['fees', 'Our fee'], ['documents', 'Papers'], ['income', 'Income sources'], ['consents', 'Signed permissions'], ['history', 'History']]) {
        await desk.open(page, `/tax/returns/71/${part}`);
        const target = page.getByRole('heading', { name: heading, exact: true });
        await expect(target).toBeFocused();
        await page.waitForTimeout(400);
        await expect(target).toBeInViewport();
        // Not under the bar that stays at the top of a phone. The cards above may still be settling.
        await expect.poll(() => target.evaluate((element) => {
          const at = element.getBoundingClientRect();
          const front = document.elementFromPoint(at.left + 4, at.top + at.height / 2);
          return !(front && (element.contains(front) || front.contains(element)));
        }), { message: `${part} is covered` }).toBe(false);
      }
      await desk.open(page, '/tax/returns/71/documents?ask=1');
      await expect(page.getByRole('dialog', { name: 'Ask for papers' })).toBeVisible();
      await desk.open(page, '/tax/returns/71?edit=1');
      await expect(page.getByRole('dialog', { name: /Edit/ })).toBeVisible();
      await desk.open(page, '/tax/returns/71?edit=due-date');
      await expect(page.getByRole('dialog', { name: /Edit/ })).toBeVisible();
    });

    test('a firm that turned off In Review can still approve, from the stage returns are prepared in', async ({ page }) => {
      const desk = new ReturnDesk({
        stageId: 3, approveAt: 3, me: 'tina', stages: STAGES.map((item) => (item.id === 4 ? { ...item, is_active: false, is_review_stage: false } : item)),
      });
      await desk.open(page);
      await step(page, 'Prepare the return');
      await expect(box(page).getByRole('button', { name: 'Send back' })).toBeVisible();
      await expect(box(page).getByLabel('Who reviews it')).toBeVisible();
      await noSideScroll(page);
      await shot(page, 'no-review-stage');
      await press(page, 'Approve');
      await dialogButton(page, 'Approve and move to Ready to Sign');
      await step(page, 'Tomas needs to sign');
    });

    test('a firm’s own review stage takes the place of In Review', async ({ page }) => {
      const desk = new ReturnDesk({
        stageId: 3, approveAt: 4,
        stages: STAGES.map((item) => (item.id === 4 ? { ...item, name: 'Partner check', slug: 'partner_check', platform_default_key: null as unknown as string } : item)),
      });
      await desk.open(page);
      await box(page).getByLabel('Who reviews it').selectOption({ label: 'Tina Flores' });
      await press(page, 'Send for review');
      await expect(page.getByText('Sent to Partner check for Tina Flores.')).toBeVisible();
      await step(page, 'With Tina for review');
    });

    test('a late card never leaves the part it was opened at, and never takes the page back from the reader', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 5, approvedBy: 'Tina Flores', paid: 20_000, slow: { '/tax_practice/returns/71/payments': 1500 } });
      for (let index = 1; index <= 12; index += 1) desk.addFile(`paper-${index}.pdf`, 'w2');
      for (let index = 1; index <= 8; index += 1) {
        desk.payments.push({ id: 900 + index, amount_cents: 2500, received_on: '2027-02-01', payment_method: 'cash', reference: null, note: null, recorded_at: '2027-02-01T02:00:00Z', recorded_by: 'Joel Ada', removed_at: null, removed_by: null, removal_reason: null });
      }
      const top = () => page.getByRole('heading', { name: 'Signed permissions', exact: true }).evaluate((element) => Math.round(element.getBoundingClientRect().top));
      const payments = page.getByRole('list', { name: 'Payments' });
      await desk.open(page, '/tax/returns/71/consents');
      await expect(page.getByRole('heading', { name: 'Signed permissions', exact: true })).toBeFocused();
      await page.getByRole('button', { name: 'Show payments' }).evaluate((element: HTMLElement) => element.click()).catch(() => undefined);
      await expect(payments).toBeAttached();
      await page.waitForTimeout(300);
      expect(await top()).toBeGreaterThanOrEqual(0);
      expect(await top()).toBeLessThan(viewport.height / 2);

      // The same, but the reader scrolls on before the payments are in.
      await desk.open(page, '/tax/returns/71/consents');
      await expect(page.getByRole('heading', { name: 'Signed permissions', exact: true })).toBeFocused();
      await page.getByRole('button', { name: 'Show payments' }).evaluate((element: HTMLElement) => element.click()).catch(() => undefined);
      const scroll = (to: number) => page.evaluate((place) => { const main = document.getElementById('main-content'); (main && getComputedStyle(main).overflowY === 'auto' ? main : document.scrollingElement)?.scrollTo(0, place); }, to);
      await scroll(0);
      await expect(payments).toBeAttached();
      await page.waitForTimeout(300);
      await expect(page.getByRole('heading', { level: 1 })).toBeInViewport();
    });

    test('what is just under the screen is not read until it is on it', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 3 });
      for (let index = 1; index <= 3; index += 1) desk.addFile(`paper-${index}.pdf`, 'w2');
      await desk.open(page);
      if (mobile) {
        // Folded on a phone, so it is not on the screen, however far down the page somebody goes, until they open it.
        await page.getByRole('heading', { name: 'What Tomas can see' }).scrollIntoViewIfNeeded();
        await page.waitForTimeout(800);
        expect(desk.requests.filter((item) => item.includes('client_emails'))).toEqual([]);
        await unfold(page, 'What Tomas can see');
        await page.getByText('Show this return to the client').scrollIntoViewIfNeeded();
        await page.getByRole('region', { name: 'What Tomas can see' }).evaluate((card) => card.scrollIntoView({ block: 'start' }));
        await expect.poll(() => desk.requests.some((item) => item.includes('client_emails'))).toBe(true);
        return;
      }
      const waiting = page.getByRole('button', { name: 'Show client emails' });
      await expect(waiting).toBeAttached();
      await page.waitForTimeout(500);
      // Its top 60 pixels under the edge of the screen: near, but nobody has seen it.
      await waiting.evaluate((element) => {
        const main = document.getElementById('main-content');
        const scroller = main && getComputedStyle(main).overflowY === 'auto' ? main : document.scrollingElement;
        scroller?.scrollBy(0, element.getBoundingClientRect().top - window.innerHeight - 60);
      });
      await page.waitForTimeout(800);
      expect(desk.requests.filter((item) => item.includes('client_emails'))).toEqual([]);
      await waiting.scrollIntoViewIfNeeded();
      await expect.poll(() => desk.requests.some((item) => item.includes('client_emails'))).toBe(true);
    });

    test('Back goes to the page it was opened from', async ({ page }) => {
      const desk = new ReturnDesk();
      await desk.open(page, '/tax/returns?type=individual');
      await page.getByRole('link', { name: /Tomas Watanabe/ }).first().click();
      await page.getByRole('link', { name: 'Back to Returns' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\?type=individual/);
    });

    test('a half-typed note survives a payment being saved', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 7, approvedBy: 'Tina Flores', signature: 'signed', filing: 'filed_drt', filedAt: '2027-02-14T01:00:00Z' });
      await desk.open(page);
      const note = page.getByRole('textbox', { name: 'Notes for the team' });
      await note.fill('Call Tomas about the');
      await press(page, 'Take payment and close');
      await page.getByRole('dialog').getByLabel('Amount received ($)').fill('100');
      await dialogButton(page, 'Record the payment only');
      await step(page, 'Ready for pickup. Tomas owes $125');
      await expect(note).toHaveValue('Call Tomas about the');
      await page.getByRole('button', { name: 'Save notes' }).click();
      await expect(page.getByText('Notes saved.')).toBeVisible();
      expect(desk.notes).toBe('Call Tomas about the');
    });

    test('a part that fails to load says so, can be tried again, and hides nothing else', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 3 });
      desk.broken.add('/tax_practice/returns/71/documents');
      desk.broken.add('/tax_practice/returns/71/payments');
      await desk.open(page);
      const papers = page.getByRole('region', { name: 'Papers', exact: true });
      await expect(papers.getByText('The files couldn’t be loaded.')).toBeVisible();
      await step(page, 'Prepare the return');
      for (const heading of ['Our fee', 'Review, signature, filing', 'Income sources', 'Notes for the team', 'What Tomas can see', 'Also for Tomas', 'History']) {
        await expect(page.getByRole('heading', { level: 2, name: heading })).toBeVisible();
      }
      await shot(page, 'part-failed');
      desk.broken.clear();
      await papers.getByRole('button', { name: 'Try again' }).click();
      await expect(papers.getByText('No papers yet.')).toBeVisible();
    });

    test('a long name fits, nothing scrolls sideways, and every control can be tapped and has a name', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 5, clientName: 'Maria Concepcion Guadalupe Villagomez-Quitugua de los Santos and Family', first: 'Maria Concepcion', approvedBy: 'Tina Flores', signature: 'requested', notes: 'Prefers a call in the morning.' });
      desk.ask('W-2');
      desk.addFile('a-very-long-file-name-from-a-scanner-that-never-uses-spaces-20270215.pdf', 'w2', { client_visible: true });
      desk.others.push({ ...desk.record(), id: 72, tax_year: 2025, next_step: { key: 'finished', waiting_on: 'done', text: 'Finished', detail: null } });
      await desk.open(page);
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      for (const heading of ['What Maria Concepcion can see', 'Also for Maria Concepcion', 'History']) {
        await unfold(page, heading);
        await page.getByRole('region', { name: heading }).evaluate((card) => card.scrollIntoView({ block: 'start' }));
        await page.waitForTimeout(400);
      }
      await expect(page.getByRole('heading', { name: 'Signed permissions' })).toBeVisible();
      await expect(page.getByRole('link', { name: /2025 1040/ })).toBeVisible();
      await noSideScroll(page);
      await shot(page, 'long-name');

      const problems = await page.evaluate((phone) => {
        const main = document.querySelector('main') ?? document.body;
        const shown = (element: Element) => { const at = element.getBoundingClientRect(); return at.width > 1 && at.height > 1; };
        const found: string[] = [];
        for (const element of main.querySelectorAll<HTMLElement>('button, a[href], select, input:not([type=file]), textarea')) {
          if (!shown(element)) continue;
          const label = element.getAttribute('aria-label') ?? element.getAttribute('aria-labelledby') ?? (element as HTMLInputElement).labels?.[0]?.textContent ?? element.textContent;
          if (!label?.trim()) found.push(`no name: ${element.outerHTML.slice(0, 120)}`);
          // A checkbox is tapped by its whole row; a link inside a heading or a sentence reads as text.
          const target = (element as HTMLInputElement).labels?.[0] && ['checkbox', 'radio'].includes((element as HTMLInputElement).type) ? (element as HTMLInputElement).labels![0] : element;
          if (phone && target.getBoundingClientRect().height < 43.5 && !element.closest('h1, p')) found.push(`small: ${label?.trim()} ${target.getBoundingClientRect().height}`);
        }
        const levels = [...main.querySelectorAll('h1, h2, h3, h4')].filter(shown).map((heading) => Number(heading.tagName[1]));
        levels.forEach((level, index) => { if (index > 0 && level > levels[index - 1] + 1) found.push(`heading jumps from ${levels[index - 1]} to ${level}`); });
        return found;
      }, mobile);
      expect(problems).toEqual([]);
    });

    test('the whole of a step can be done from the keyboard', async ({ page }) => {
      test.skip(mobile, 'A phone has no Tab key.');
      const desk = new ReturnDesk({ me: 'tina', stageId: 4, reviewer: 'tina' });
      await desk.open(page);
      await step(page, 'Ready for your review');
      await box(page).getByRole('button', { name: 'Approve' }).focus();
      await page.keyboard.press('Enter');
      const approve = page.getByRole('button', { name: 'Approve and move to Ready to Sign' });
      await expect(approve).toBeEnabled();
      for (let tabs = 0; tabs < 8 && !(await approve.evaluate((element) => element === document.activeElement)); tabs += 1) await page.keyboard.press('Tab');
      await expect(approve).toBeFocused();
      await page.keyboard.press('Enter');
      await step(page, 'Tomas needs to sign');
      // The button that was pressed is gone, so the reader is on what's next, not at the top of the page.
      await expect(box(page).getByRole('heading', { level: 2 })).toBeFocused();
    });

    test('opens with a handful of requests, and asks for the rest only on the way down', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 3 });
      await desk.open(page);
      await step(page, 'Prepare the return');
      await page.waitForTimeout(600);
      const first = [...new Set(desk.requests)];
      test.info().annotations.push({ type: 'first requests', description: first.join(', ') });
      expect(first.length).toBeLessThanOrEqual(8);
      // Reading the whole history or the signed permissions is written down, so neither happens on its own.
      expect(first.filter((item) => /events|consents/.test(item))).toEqual([]);
      for (const heading of ['What Tomas can see', 'Also for Tomas', 'History']) await unfold(page, heading);
      for (const heading of ['What Tomas can see', 'Also for Tomas', 'History']) await page.getByRole('heading', { name: heading }).scrollIntoViewIfNeeded();
      await expect.poll(() => desk.requests.some((item) => item.includes('consents'))).toBe(true);
      expect(desk.requests.some((item) => item.includes('events'))).toBe(false);
    });
  });
}

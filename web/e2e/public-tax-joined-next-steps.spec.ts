import { expect, test, type Locator, type Page } from '@playwright/test';
import { ReturnDesk, STAGES, unfold } from './helpers/tax-return-page-mock';

// What belongs together is one save (Tax slice 6, last part): the signed form
// with the move to where it's filed, the filing with the move to pickup, the
// payment with closing the return. Each refusal, a lost answer and a second
// try, two people on one return, and the page keeping itself current. On a
// phone and on a laptop. Every person, file and amount is made up.
// E2E_EVIDENCE_DIR saves pictures.

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'laptop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;
const FORM = { name: 'form-8879-signed.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 signed sample') };
const RETURN = '/tax_practice/returns/71';
const MINUTE = 61_000;
/** What a save sends unless staff saw "Email the client" and left it on. */
const NO_EMAIL = { skip_client_email: true, real_skip_reason: true };
const NOT_EMAILED = 'This stage emails clients now, and the client wasn’t emailed.';

const box = (page: Page): Locator => page.getByRole('region', { name: 'Next step' });
const step = (page: Page, text: string) => expect(box(page).getByRole('heading', { level: 2 })).toHaveText(text);
const press = (page: Page, name: string) => box(page).getByRole('button', { name, exact: true }).click();
const dialog = (page: Page): Locator => page.getByRole('dialog');
const button = (page: Page, name: string): Locator => dialog(page).getByRole('button', { name, exact: true });
const pickForm = (page: Page) => dialog(page).locator('input[type=file]').setInputFiles(FORM);

const toSign = (extra: Partial<ReturnDesk> = {}) => new ReturnDesk({ stageId: 5, approvedBy: 'Tina Flores', signature: 'requested', ...extra });
const toFile = (extra: Partial<ReturnDesk> = {}) => new ReturnDesk({ stageId: 6, approvedBy: 'Tina Flores', signature: 'signed', signedAt: '2027-02-12T14:00:00Z', ...extra });
const toPickup = (extra: Partial<ReturnDesk> = {}) => new ReturnDesk({
  stageId: 7, approvedBy: 'Tina Flores', signature: 'signed', signedAt: '2027-02-12T14:00:00Z', filing: 'filed_drt', filedAt: '2027-02-13T14:00:00Z', ...extra,
});
/** What each save sent, in order. */
const saves = (desk: ReturnDesk) => desk.sent.map((item) => item.part);
/** Until the cards that read their lists once they're on screen have all done so. */
async function settled(page: Page, desk: ReturnDesk): Promise<void> {
  let before = -1;
  while (before !== desk.requests.length) {
    before = desk.requests.length;
    await page.clock.runFor(3_000);
    await page.waitForTimeout(400);
  }
}
/** A minute that passes second by second, and never ahead of an answer: this clock is much faster than a busy computer. */
async function aMinutePasses(page: Page): Promise<void> {
  const waiting = new Set<unknown>();
  const asked = (request: unknown) => { waiting.add(request); };
  const answered = (request: unknown) => { waiting.delete(request); };
  page.on('request', asked);
  page.on('requestfinished', answered);
  page.on('requestfailed', answered);
  for (let second = 0; second < MINUTE; second += 1_000) {
    await page.clock.runFor(1_000);
    await page.waitForTimeout(20);
    await expect.poll(() => waiting.size, { intervals: [10] }).toBe(0);
  }
  page.off('request', asked);
  page.off('requestfinished', answered);
  page.off('requestfailed', answered);
}
const reads = (desk: ReturnDesk) => desk.requests.filter((item) => item.startsWith('GET'));

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`One save for what belongs together, ${name}`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile, reducedMotion: 'reduce' });

    const shot = async (page: Page, title: string) => {
      if (!process.env.E2E_EVIDENCE_DIR) return;
      await page.waitForTimeout(300);
      await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/${title}-${viewport.width}.png`, animations: 'disabled' });
    };
    const buttonsFit = async (page: Page) => {
      const sticksOut = await dialog(page).evaluate((element) => {
        const edge = element.getBoundingClientRect();
        return Array.from(element.querySelectorAll('button')).filter((item) => {
          const { left, right } = item.getBoundingClientRect();
          return left < edge.left + 16 || right > edge.right - 16 || item.scrollWidth > item.clientWidth + 1;
        }).map((item) => item.textContent);
      });
      // The dialog's own close button sits in its corner.
      expect(sticksOut.filter((text) => text && text !== 'Close')).toEqual([]);
    };
    const fits = async (page: Page) => {
      const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
      expect(widths.scroll).toBeLessThanOrEqual(widths.inner);
    };

    test.describe('The signed form', () => {
      test('the file, the day and the move are one button', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await press(page, 'Add the signed form');
        await expect(dialog(page).getByLabel('Day they signed')).toHaveValue('2027-02-15');
        await shot(page, 'signed-form');
        await pickForm(page);
        await expect(dialog(page).getByText('form-8879-signed.pdf')).toBeVisible();
        await dialog(page).getByLabel('Day they signed').fill('2027-02-13');
        await shot(page, 'signed-form-filled');
        await fits(page);
        await button(page, 'Save and move to Filing').click();
        await step(page, 'File it, then record it here');
        await expect(page.getByText('Signed form saved, signed Feb 13, 2027. Moved to Filing.')).toBeVisible();
        await expect(page.getByRole('list', { name: 'Papers on this return' }).getByText('form-8879-signed.pdf')).toBeAttached();
        await shot(page, 'signed-form-saved');
        expect(saves(desk)).toEqual(['transition']);
        expect(desk.sent[0].body).toMatchObject({
          tax_workflow_stage_id: 6, tax_return: { signature_status: 'signed', signed_at: '2027-02-13T00:00:00+10:00' }, expected: { stage_id: 5, signature_status: 'requested' },
        });
        expect(desk.files.map((file) => [file.category, file.description, file.client_visible])).toEqual([['other', 'Signed signature form (Form 8879)', false]]);
      });

      test('it asks for the file and a day that isn’t later than today', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await press(page, 'Add the signed form');
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText('Choose the signed form.')).toBeVisible();
        await pickForm(page);
        await dialog(page).getByLabel('Day they signed').fill('2027-02-16');
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText('Choose the day they signed, today or earlier.')).toBeVisible();
        expect([saves(desk), desk.files.length]).toEqual([[], 0]);
      });

      test('a form added with the other papers asks only for the day, and without a review it is saved and stays', async ({ page }) => {
        const desk = new ReturnDesk({ stageId: 3 });
        await desk.open(page);
        await page.getByRole('button', { name: 'Add a paper', exact: true }).click();
        await pickForm(page);
        await button(page, 'Upload').click();
        await expect(page.getByRole('dialog', { name: 'Add the signed form' }).getByText('Saved in Papers')).toBeVisible();
        await expect(dialog(page).getByText('Nobody has reviewed this return yet. The form will be saved, but the return can’t move to Filing until it’s approved.')).toBeVisible();
        await shot(page, 'signed-form-no-review');
        await button(page, 'Save the form').click();
        await expect(page.getByText('Signed form saved, signed Feb 15, 2027. A reviewer needs to approve it before it can be filed.')).toBeVisible();
        await step(page, 'Prepare the return');
        expect([saves(desk), desk.signature, desk.files.length]).toEqual([['update'], 'signed', 1]);
      });

      test('an approval taken back meanwhile is said in the server’s words, and the form can still be saved', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await press(page, 'Add the signed form');
        await pickForm(page);
        desk.approvedBy = null;
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText('The form is saved in Papers, but the return isn’t marked signed. This return needs to be reviewed and approved first.')).toBeVisible();
        await expect(button(page, 'Send for review')).toBeVisible();
        await shot(page, 'signed-form-refused');
        await button(page, 'Save the form').click();
        await expect(page.getByText(/^Signed form saved/)).toBeVisible();
        expect([saves(desk), desk.signature, desk.stageId, desk.files.length]).toEqual([['transition', 'update'], 'signed', 5, 1]);
      });

      test('an upload nobody answered is not sent twice', async ({ page }) => {
        const desk = toSign({ lost: new Set([`${RETURN}/documents`]) });
        await desk.open(page);
        await press(page, 'Add the signed form');
        await pickForm(page);
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText('We couldn’t tell whether the form was uploaded. Try again: if it’s already here, it won’t go up again.')).toBeVisible();
        await button(page, 'Save and move to Filing').click();
        await step(page, 'File it, then record it here');
        expect([saves(desk), desk.files.length]).toEqual([['transition'], 1]);
      });

      test('a save nobody answered is tried again without the file, and happens once', async ({ page }) => {
        const desk = toSign({ lost: new Set([`${RETURN}/transition`]) });
        await desk.open(page);
        await press(page, 'Add the signed form');
        await pickForm(page);
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText('The form is saved in Papers. We couldn’t tell whether it was saved. Try again: it’s saved only once.')).toBeVisible();
        await button(page, 'Save and move to Filing').click();
        await step(page, 'File it, then record it here');
        expect([saves(desk), desk.files.length, desk.requests.filter((item) => item === 'POST /returns/71/documents').length]).toEqual([['transition', 'transition'], 1, 1]);
        expect(desk.events.filter((event) => event.description === 'Moved to Filing')).toHaveLength(1);
      });

      test('a file that couldn’t go up changes nothing', async ({ page }) => {
        const desk = toSign({ broken: new Set([`${RETURN}/documents`]) });
        await desk.open(page);
        await press(page, 'Add the signed form');
        await pickForm(page);
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText(/whether the form was uploaded/)).toBeVisible();
        expect([saves(desk), desk.signature]).toEqual([[], 'requested']);
      });

      test('no signature needed goes on to Filing in the same save', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await press(page, 'Signature not needed');
        await shot(page, 'signature-not-needed');
        await button(page, 'Save and move to Filing').click();
        await step(page, 'File it, then record it here');
        await expect(page.getByText('Marked as not needing a signature. Moved to Filing.')).toBeVisible();
        expect(desk.sent.map((item) => [item.part, item.body.tax_return])).toEqual([['transition', { signature_status: 'waived' }]]);
      });

      test('a move refused for its signature is made by the button that gives it one', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await page.getByRole('combobox', { name: /^Status for/ }).selectOption({ label: 'Filing' });
        await expect(page.getByText(/needs a signed or waived signature.*It stayed where it was\./)).toBeVisible();
        await page.getByRole('button', { name: 'Mark as signed' }).click();
        await expect(page.getByText('Moved to Filing. It’s marked signed.')).toBeVisible();
        expect([saves(desk), desk.stageId, desk.signature]).toEqual([['transition', 'transition'], 6, 'signed']);
      });
    });

    test.describe('The filing', () => {
      test('where, when, the numbers and the move are one button, and the email is said first', async ({ page }) => {
        const desk = toFile();
        await desk.open(page);
        await press(page, 'Record the filing');
        await expect(dialog(page).getByText('The client will be emailed: ‘About your 2026 tax return: Ready for Pickup’')).toBeVisible();
        await expect(dialog(page).getByRole('checkbox', { name: 'Email the client' })).toBeChecked();
        await expect(dialog(page).getByLabel('Taxpayer’s signature')).toHaveCount(0);
        await expect(dialog(page).getByLabel('Where it was filed')).toHaveValue('filed_drt');
        await expect(dialog(page).getByLabel('Filed on')).toHaveValue('2027-02-15');
        await dialog(page).getByLabel(/^Guam DRT confirmation number/).fill('DRT-SAMPLE-1');
        await buttonsFit(page);
        await shot(page, 'filing');
        await fits(page);
        await button(page, 'Save and mark ready for pickup').click();
        await step(page, 'Ready for pickup. Tomas owes $225');
        await expect(page.getByText('Filing recorded. Moved to Ready for Pickup. The client will be emailed in 5 minutes.')).toBeVisible();
        expect([saves(desk), desk.stageId, desk.filing, desk.drt, desk.emails.length]).toEqual([['transition'], 7, 'filed_drt', 'DRT-SAMPLE-1', 1]);
      });

      test('the client isn’t emailed when staff say so', async ({ page }) => {
        const desk = toFile();
        await desk.open(page);
        await press(page, 'Record the filing');
        await dialog(page).getByRole('checkbox', { name: 'Email the client' }).uncheck();
        await button(page, 'Save and mark ready for pickup').click();
        await expect(page.getByText('Filing recorded. Moved to Ready for Pickup. The client wasn’t emailed.')).toBeVisible();
        expect([desk.sent[0].body, desk.emails.map((item) => item.status)]).toEqual([expect.objectContaining(NO_EMAIL), ['skipped']]);
      });

      test('it can be recorded without moving', async ({ page }) => {
        const desk = toFile();
        await desk.open(page);
        await press(page, 'Record the filing');
        await button(page, 'Save without moving').click();
        await expect(page.getByText('Filing recorded.', { exact: true })).toBeVisible();
        expect([saves(desk), desk.stageId, desk.filing, desk.emails.length]).toEqual([['update'], 6, 'filed_drt', 0]);
      });

      test('the button names the firm’s own next stage', async ({ page }) => {
        const desk = toFile({ stages: STAGES.map((item) => (item.id === 7 ? { ...item, name: 'At the front desk', notify_client: false } : item)) });
        await desk.open(page);
        await press(page, 'Record the filing');
        await expect(dialog(page).getByTestId('client-email-notice')).toHaveCount(0);
        await buttonsFit(page);
        await button(page, 'Save and move to At the front desk').click();
        await expect(page.getByText('Filing recorded. Moved to At the front desk.')).toBeVisible();
      });

      test('a long stage name wraps inside its button', async ({ page }) => {
        const long = 'With the front desk, waiting for the client to come and pick everything up';
        const desk = toSign({ stages: STAGES.map((item) => (item.id === 6 ? { ...item, name: long } : item.id === 7 ? { ...item, name: `${long} again` } : item)) });
        await desk.open(page);
        await press(page, 'Add the signed form');
        await expect(button(page, `Save and move to ${long}`)).toBeVisible();
        await buttonsFit(page);
        await shot(page, 'long-stage-name');
        await button(page, 'Cancel').click();
        await press(page, 'Signature not needed');
        await buttonsFit(page);
        await button(page, `Save and move to ${long}`).click();
        await press(page, 'Record the filing');
        await expect(button(page, `Save and move to ${long} again`)).toBeVisible();
        await buttonsFit(page);
      });

      test('a signature taken back is refused in the server’s words, with the way to fix it there', async ({ page }) => {
        const desk = toFile();
        await desk.open(page);
        await press(page, 'Record the filing');
        desk.signature = 'not_needed';
        await button(page, 'Save and mark ready for pickup').click();
        await expect(dialog(page).getByText(/needs a signed or waived signature.*Nothing was saved\./)).toBeVisible();
        await shot(page, 'filing-refused');
        await expect(button(page, 'Mark as signed')).toBeVisible();
        expect([desk.filing, desk.stageId]).toEqual(['not_filed', 6]);
      });

      test('an approval taken back is refused too, and can be sent for review from there', async ({ page }) => {
        const desk = toFile({ reviewer: 'tina' });
        await desk.open(page);
        await press(page, 'Record the filing');
        desk.approvedBy = null;
        await button(page, 'Save and mark ready for pickup').click();
        await expect(dialog(page).getByText('This return needs to be reviewed and approved first. Nothing was saved.')).toBeVisible();
        await button(page, 'Send for review').click();
        await step(page, 'With Tina for review');
      });

      test('an answer that never came is tried again and recorded once', async ({ page }) => {
        const desk = toFile({ lost: new Set([`${RETURN}/transition`]) });
        await desk.open(page);
        await press(page, 'Record the filing');
        await button(page, 'Save and mark ready for pickup').click();
        await expect(dialog(page).getByText('We couldn’t tell whether it was saved. Try again: it’s saved only once.')).toBeVisible();
        await button(page, 'Save and mark ready for pickup').click();
        await step(page, 'Ready for pickup. Tomas owes $225');
        expect([desk.events.filter((event) => event.description === 'Moved to Ready for Pickup').length, desk.emails.length]).toEqual([1, 1]);
      });
    });

    test.describe('The payment', () => {
      test('what’s owed is filled in, and one button takes it and closes the return', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        await expect(dialog(page).getByLabel('Amount received ($)')).toHaveValue('225.00');
        await buttonsFit(page);
        await shot(page, 'payment');
        await fits(page);
        await button(page, 'Take payment and close').click();
        await step(page, 'Finished');
        await expect(page.getByText('$225.00 recorded. Nothing more is owed. The return is closed, in Complete.')).toBeVisible();
        await shot(page, 'payment-closed');
        expect(desk.sent.map((item) => [item.part, item.body.close, item.body.expected_balance_cents])).toEqual([['payments', true, 22_500]]);
        expect([desk.paid, desk.stageId]).toEqual([22_500, 8]);
      });

      test('the payment can be recorded alone', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        await dialog(page).getByLabel('Amount received ($)').fill('100');
        await expect(dialog(page).getByText('$125.00 will still be owed. Closing the return keeps that on it.')).toBeVisible();
        await button(page, 'Record the payment only').click();
        await step(page, 'Ready for pickup. Tomas owes $125');
        expect([desk.sent[0].body.close, desk.stageId, desk.paid]).toEqual([undefined, 7, 10_000]);
      });

      test('an answer that never came is tried again with the same key, and the money is recorded once', async ({ page }) => {
        const desk = toPickup({ lost: new Set([`${RETURN}/payments`]) });
        await desk.open(page);
        await press(page, 'Take payment and close');
        await button(page, 'Take payment and close').click();
        await expect(dialog(page).getByText('We couldn’t tell whether the payment was recorded. Try again: it will be recorded only once.')).toBeVisible();
        await shot(page, 'payment-no-answer');
        await button(page, 'Take payment and close').click();
        await step(page, 'Finished');
        const keys = desk.sent.map((item) => (item.body.payment as { request_key: string }).request_key);
        expect([keys.length, new Set(keys).size, desk.payments.length, desk.paid]).toEqual([2, 1, 1, 22_500]);
      });

      test('giving up after no answer shows what is there', async ({ page }) => {
        const desk = toPickup({ lost: new Set([`${RETURN}/payments`]) });
        await desk.open(page);
        await press(page, 'Take payment and close');
        await button(page, 'Take payment and close').click();
        await expect(dialog(page).getByText(/whether the payment was recorded/)).toBeVisible();
        await button(page, 'Cancel').click();
        await step(page, 'Finished');
      });

      test('a filing taken back is refused in the server’s words, with the button that records it', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        desk.filing = 'not_filed';
        await button(page, 'Take payment and close').click();
        await expect(dialog(page).getByText(/No filing is recorded on this return.*Nothing was recorded\./)).toBeVisible();
        await shot(page, 'payment-refused');
        await button(page, 'Record the filing').click();
        await expect(page.getByRole('dialog', { name: 'Record the filing' })).toBeVisible();
        expect(desk.paid).toBe(0);
      });

      test('a return billed with an invoice meanwhile sends staff there', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        desk.invoice = true;
        await button(page, 'Take payment and close').click();
        await expect(dialog(page).getByText('This return has an invoice. Record payments on the invoice, not here. Nothing was recorded.')).toBeVisible();
        await button(page, 'Go to the invoice').click();
        await expect(page.getByRole('region', { name: 'Our fee' }).getByText(/its payments are recorded on the invoice, in one place/)).toBeVisible();
      });

      test('a payment in part still goes through after somebody else took one', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        await dialog(page).getByLabel('Amount received ($)').fill('50');
        desk.meanwhile('ray', () => { desk.paid = 10_000; });
        await button(page, 'Record the payment only').click();
        await expect(dialog(page).getByText('$125.00 is still owed on this return.')).toBeVisible();
        await expect(dialog(page).getByLabel('Amount received ($)')).toHaveValue('50');
        await button(page, 'Record the payment only').click();
        await step(page, 'Ready for pickup. Tomas owes $75');
        expect(desk.sent.map((item) => item.body.expected_balance_cents)).toEqual([22_500, 12_500]);
      });

      test('money somebody else just took is never taken twice', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        desk.meanwhile('ray', () => { desk.paid = 20_000; });
        await button(page, 'Take payment and close').click();
        await expect(dialog(page).getByText('What’s owed changed while you had this open: it’s $25.00 now. Nothing was recorded.')).toBeVisible();
        await expect(dialog(page).getByText('$25.00 is still owed on this return.')).toBeVisible();
        await shot(page, 'payment-two-people');
        const credit = dialog(page).getByText('That’s $200.00 more than what’s owed. The extra will show as a credit.');
        await credit.scrollIntoViewIfNeeded();
        await expect(credit).toBeVisible();
        await shot(page, 'payment-more-than-owed');
        await button(page, 'Use what’s owed now').click();
        await expect(dialog(page).getByLabel('Amount received ($)')).toHaveValue('25.00');
        await button(page, 'Take payment and close').click();
        await step(page, 'Finished');
        expect(desk.paid).toBe(22_500);
      });

      test('before it’s filed, a payment is only a payment', async ({ page }) => {
        const desk = new ReturnDesk({ stageId: 3 });
        await desk.open(page);
        await page.getByRole('button', { name: 'Record a payment' }).click();
        await expect(button(page, 'Record the payment only')).toHaveCount(0);
        await button(page, 'Record payment').click();
        await expect(page.getByText('$225.00 recorded. Nothing more is owed.')).toBeVisible();
        expect([desk.sent[0].body.close, desk.stageId]).toEqual([undefined, 3]);
      });
    });

    test.describe('A stage that began emailing clients after the page loaded', () => {
      test('the signed form’s move sends nothing, and says so', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await press(page, 'Add the signed form');
        await pickForm(page);
        desk.startsEmailing(6);
        await button(page, 'Save and move to Filing').click();
        await expect(page.getByText(`Moved to Filing. ${NOT_EMAILED}`)).toBeVisible();
        expect([desk.sent.find((item) => item.part === 'transition')?.body, desk.emails.map((item) => item.status)]).toEqual([expect.objectContaining(NO_EMAIL), ['skipped']]);
        await shot(page, 'not-emailed');
        await fits(page);
      });

      test('a move from the page’s own picker sends nothing, and the next one asks', async ({ page }) => {
        const desk = new ReturnDesk({ stageId: 2 });
        await desk.open(page);
        await step(page, 'Check what papers we have');
        desk.startsEmailing(3);
        const picker = page.getByRole('combobox', { name: /^Status for/ });
        await picker.selectOption('3');
        await expect(page.getByText(`Moved to In Preparation. ${NOT_EMAILED}`)).toBeVisible();
        expect([desk.sent[0].body, desk.emails.map((item) => item.status)]).toEqual([{ tax_workflow_stage_id: 3, ...NO_EMAIL }, ['skipped']]);
        desk.stageId = 1;
        await page.reload();
        await picker.selectOption('3');
        await dialog(page).getByRole('button', { name: 'Move to In Preparation' }).click();
        await expect(page.getByText('Moved to In Preparation. The client will be emailed in 5 minutes.')).toBeVisible();
        expect([desk.sent[1].body, desk.emails.map((item) => item.status)]).toEqual([{ tax_workflow_stage_id: 3 }, ['pending', 'skipped']]);
      });

      test('a payment that closes the return sends nothing, and says so', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page);
        await press(page, 'Take payment and close');
        desk.startsEmailing(8);
        await button(page, 'Take payment and close').click();
        await step(page, 'Finished');
        await expect(page.getByText(`The return is closed, in Complete. ${NOT_EMAILED}`)).toBeVisible();
        expect([desk.sent[0].body, desk.emails.map((item) => item.status)]).toEqual([expect.objectContaining({ close: true, ...NO_EMAIL }), ['skipped']]);
      });
    });

    test.describe('Two people on one return', () => {
      test('a save never undoes what somebody else did since, and says what that was', async ({ page }) => {
        const desk = toSign();
        await desk.open(page);
        await press(page, 'Signature not needed');
        desk.meanwhile('ray', () => { desk.signature = 'signed'; desk.signedAt = '2027-02-14T14:00:00Z'; desk.stageId = 6; });
        await button(page, 'Save and move to Filing').click();
        await expect(dialog(page).getByText(/^Someone else changed this return while you had this open, so your change to the return wasn’t saved\. It’s in Filing, its signature is “Signed” and its filing is “Not filed” now\./)).toBeVisible();
        await shot(page, 'two-people');
        await button(page, 'Cancel').click();
        await step(page, 'File it, then record it here');
        expect([desk.signature, desk.stageId]).toEqual(['signed', 6]);
      });

      test('what somebody else did shows by itself, and stale words go', async ({ page }) => {
        const desk = toSign();
        await desk.open(page, undefined, { ticking: true });
        await step(page, 'Tomas needs to sign');
        desk.meanwhile('ray', () => { desk.signature = 'signed'; desk.signedAt = '2027-02-14T14:00:00Z'; desk.stageId = 6; });
        await page.clock.runFor(MINUTE);
        await step(page, 'File it, then record it here');
        await expect(page.getByText('Ray Santos changed it')).toBeAttached();
      });
    });

    test.describe('The page keeps itself current', () => {
      test('nothing new costs one small question a minute, and none in a tab nobody sees', async ({ page }) => {
        const desk = toPickup();
        desk.ask('W-2');
        await desk.open(page, undefined, { ticking: true });
        await step(page, 'Ready for pickup. Tomas owes $225');
        await settled(page, desk);
        desk.requests = [];
        // The page plans its next look only once the last one is done, so that is what the clock waits for.
        await page.evaluate(() => {
          const counted = window as unknown as { planned: number };
          const plan = window.setTimeout.bind(window);
          counted.planned = 0;
          window.setTimeout = ((run: () => void, wait?: number, ...rest: unknown[]) => { if (wait === 60_000) counted.planned += 1; return plan(run, wait, ...rest); }) as typeof window.setTimeout;
        });
        for (let minute = 1; minute <= 5; minute += 1) {
          await page.clock.runFor(MINUTE);
          await expect.poll(() => page.evaluate(() => (window as unknown as { planned: number }).planned)).toBe(minute);
          expect(desk.requests).toEqual(Array(minute).fill('GET /returns/71'));
        }

        await page.evaluate(() => {
          Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'hidden' });
          document.dispatchEvent(new Event('visibilitychange'));
        });
        desk.requests = [];
        await page.clock.runFor(10 * MINUTE);
        expect(desk.requests).toEqual([]);
      });

      test('a bill somebody else sent shows, and then that it went out', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page, undefined, { ticking: true });
        await expect(box(page).getByRole('button', { name: 'Send the bill' })).toBeVisible();
        const card = page.getByRole('region', { name: 'Our fee' });
        await card.scrollIntoViewIfNeeded();
        await unfold(page, 'What Tomas can see');
        await page.getByRole('heading', { name: 'What Tomas can see' }).scrollIntoViewIfNeeded();
        await settled(page, desk);
        desk.requests = [];
        desk.meanwhile('ray', () => desk.billBecomes('pending'));
        await aMinutePasses(page);
        await expect(card.getByText('Bill email to Tomas queued.')).toBeAttached();
        await expect(box(page).getByRole('button', { name: 'Send the bill' })).toHaveCount(0);
        const emails = page.getByRole('list', { name: 'Client emails' });
        await expect(emails.getByText('Waiting to send')).toBeAttached();
        await card.scrollIntoViewIfNeeded();
        await shot(page, 'bill-by-somebody-else');
        desk.billBecomes('sent');
        await aMinutePasses(page);
        await expect(card.getByText('Bill sent to Tomas on Feb 15, 2027.')).toBeAttached();
        await expect(emails.getByText('Sent', { exact: true })).toBeAttached();
        // Each change is one read of the return, and of the lists that depend on it. Never the whole page again.
        expect(desk.requests.filter((item) => item === 'GET /returns/71/client_emails')).toHaveLength(2);
      });

      test('an email waiting for the client shows that it went out', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page, undefined, { ticking: true });
        desk.meanwhile('ray', () => desk.billBecomes('pending'));
        desk.lastBill = null;
        await unfold(page, 'What Tomas can see');
        await page.getByRole('heading', { name: 'What Tomas can see' }).scrollIntoViewIfNeeded();
        await settled(page, desk);
        await aMinutePasses(page);
        const emails = page.getByRole('list', { name: 'Client emails' });
        await expect(emails.getByRole('button', { name: 'Don’t send' })).toBeAttached();
        desk.emailGoesOut();
        await aMinutePasses(page);
        await expect(emails.getByText('Sent', { exact: true })).toBeAttached();
        await expect(emails.getByRole('button', { name: 'Don’t send' })).toHaveCount(0);
      });

      test('a paper the client just sent shows among the papers, and is asked about once', async ({ page }) => {
        const desk = new ReturnDesk({ stageId: 2 });
        desk.ask('W-2');
        await desk.open(page, undefined, { ticking: true });
        await step(page, 'Waiting for W-2');
        await settled(page, desk);
        desk.requests = [];
        const file = desk.addFile('w2-from-client.pdf', 'w2', { upload_source: 'portal', uploaded_by: null });
        Object.assign(desk.asked[0], { status: 'received', file });
        await page.clock.runFor(MINUTE);
        await step(page, 'Papers are all in, start it');
        await expect(page.getByRole('list', { name: 'Papers on this return' }).getByText('w2-from-client.pdf')).toBeAttached();
        await expect(page.getByText('Everything you asked for is in.')).toBeAttached();
        await page.clock.runFor(5_000);
        expect(reads(desk).sort()).toEqual(['GET /returns/71', 'GET /returns/71/document_requests', 'GET /returns/71/documents']);
      });

      test('it waits while a note is being typed, and keeps the words, the cursor and the focus', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page, undefined, { ticking: true });
        const note = page.getByRole('textbox', { name: 'Notes for the team' });
        await note.click();
        await page.keyboard.type('Call Tomas');
        desk.meanwhile('ray', () => { desk.paid = 20_000; });
        for (let second = 0; second < 70; second += 10) {
          await page.keyboard.type('.');
          await page.clock.runFor(10_000);
        }
        await step(page, 'Ready for pickup. Tomas owes $225');
        // They stop, and the cursor stays where it was.
        await page.clock.runFor(2 * MINUTE);
        await step(page, 'Ready for pickup. Tomas owes $25');
        await expect(note).toBeFocused();
        await expect(note).toHaveValue('Call Tomas.......');
        await page.keyboard.type('!');
        await expect(note).toHaveValue('Call Tomas.......!');
      });

      test('it waits for an open form, and shows the change once it’s closed', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page, undefined, { ticking: true });
        await step(page, 'Ready for pickup. Tomas owes $225');
        await press(page, 'Take payment and close');
        await dialog(page).getByLabel('Amount received ($)').fill('50');
        desk.meanwhile('ray', () => { desk.paid = 20_000; });
        await page.clock.runFor(3 * MINUTE);
        await expect(dialog(page).getByLabel('Amount received ($)')).toHaveValue('50');
        await expect(dialog(page).getByText('$225.00 is still owed on this return.')).toBeVisible();
        await button(page, 'Cancel').click();
        await page.clock.runFor(MINUTE);
        await step(page, 'Ready for pickup. Tomas owes $25');
      });

      test('a change above never moves what is being read, or takes the focus', async ({ page }) => {
        const desk = new ReturnDesk({ stageId: 3, notes: 'Prefers a call in the morning.' });
        desk.addFile('w2.pdf', 'w2');
        await desk.open(page, undefined, { ticking: true });
        await step(page, 'Prepare the return');
        const history = page.getByRole('heading', { name: 'History', exact: true });
        // Low on the screen: the page can't scroll past its own end to keep something higher up than that.
        const lookAtIt = () => history.evaluate((element) => element.scrollIntoView({ block: 'end' }));
        await lookAtIt();
        // The cards on the way there load as they come into view, and can push it off the screen again.
        await aMinutePasses(page);
        await lookAtIt();
        await history.focus();
        await page.clock.runFor(3_000);
        const top = () => history.evaluate((element) => Math.round(element.getBoundingClientRect().top));
        const before = await top();
        for (let index = 1; index <= 6; index += 1) desk.addFile(`added-by-ray-${index}.pdf`, 'w2');
        desk.meanwhile('ray', () => undefined);
        await aMinutePasses(page);
        await expect(page.getByText('added-by-ray-6.pdf')).toBeAttached();
        await expect(history).toBeFocused();
        // The page puts it back once the longer list is drawn.
        await expect.poll(async () => Math.abs(await top() - before)).toBeLessThanOrEqual(2);
      });

      test('at the top of the page, what has the focus stays put too', async ({ page }) => {
        test.skip(mobile, 'A phone’s first screen has only the next step.');
        await page.setViewportSize({ width: viewport.width, height: 1_000 });
        const desk = new ReturnDesk({ stageId: 3, notes: 'Prefers a call in the morning.' });
        desk.addFile('w2.pdf', 'w2');
        await desk.open(page, undefined, { ticking: true });
        const history = page.getByRole('heading', { name: 'History', exact: true });
        await expect(history).toBeInViewport();
        await settled(page, desk);
        await history.evaluate((element: HTMLElement) => element.focus({ preventScroll: true }));
        const top = () => history.evaluate((element) => Math.round(element.getBoundingClientRect().top));
        const before = await top();
        desk.addFile('added-by-ray.pdf', 'w2');
        desk.meanwhile('ray', () => undefined);
        await aMinutePasses(page);
        await expect(page.getByText('added-by-ray.pdf')).toBeAttached();
        await expect(history).toBeFocused();
        await expect.poll(async () => Math.abs(await top() - before)).toBeLessThanOrEqual(2);
      });

      test('a check that fails says the page may be old, and trying again clears it', async ({ page }) => {
        const desk = toPickup();
        await desk.open(page, undefined, { ticking: true });
        await step(page, 'Ready for pickup. Tomas owes $225');
        desk.broken.add(RETURN);
        await page.clock.runFor(MINUTE);
        await expect(page.getByText('The latest changes couldn’t be loaded. What you see may be out of date.')).toBeVisible();
        desk.broken.clear();
        await page.getByRole('button', { name: 'Try again' }).click();
        await expect(page.getByText(/may be out of date/)).toHaveCount(0);
      });
    });
  });
}

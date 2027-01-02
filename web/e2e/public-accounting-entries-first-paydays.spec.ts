import { expect, test, type Page, type Route } from '@playwright/test';
import type { AccountChoiceInput, BooksAccount, EntrySummary, PaydayDetail, SavedChoice, UnsignedEntry } from '../src/services/books';
import fixture from './fixtures/accounting-entries-first-paydays.json' with { type: 'json' };

// Answers recorded in a Rails request spec: one client's first paydays, from no
// accounts to all signed. Made-up people and round amounts.
type Stage = 'start' | 'ready' | 'first_signed' | 'correction_ready' | 'correction_signed' | 'mid_signed' | 'mid_void_signed' | 'last_signed';
interface Recorded {
  unsigned: { entries: UnsignedEntry[] };
  accounts: { accounts: BooksAccount[]; types: string[] };
  statuses: Record<string, { entries: EntrySummary[]; refused_reason: string | null }>;
  details: Record<string, PaydayDetail>;
}
const recorded = fixture as unknown as Record<Stage, Recorded>;
const { paydays } = fixture;
const books = '/admin/books';
const starterRequest = fixture.starter_request as AccountChoiceInput[];
const phoneKey = starterRequest.find((row) => row.treatment === 'new_expense')!.key;
const json = (route: Route, body: unknown, status = 200) => route.fulfill({ status, json: body });
const byKey = (rows: AccountChoiceInput[]) => [...rows].sort((a, b) => a.key.localeCompare(b.key))
  .map(({ expected_id, ...row }) => ({ ...row, expected_id: expected_id ?? null }));

async function mockBooks(page: Page, start: Stage, options: { nameTaken?: boolean; reshape?: (detail: PaydayDetail) => PaydayDetail } = {}) {
  let stage = start;
  let { nameTaken } = options;
  const saved: AccountChoiceInput[][] = [];
  const next: Partial<Record<Stage, { at: string; answer: unknown; to: Stage }>> = {
    ready: { at: `${paydays.first}:payday`, answer: fixture.sign_first, to: 'first_signed' },
    correction_ready: { at: `${paydays.correction}:payday`, answer: fixture.sign_correction, to: 'correction_signed' },
    mid_signed: { at: `${paydays.mid}:paycheck_reversal`, answer: fixture.sign_mid_void, to: 'mid_void_signed' },
  };
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/auth/me') return json(route, { user: {
      id: fixture.actor_id, name: fixture.actor_name, email: 'books-staff@example.test', role: 'accountant', organization_id: fixture.organization_id,
      company_id: fixture.company_id, capabilities: ['payroll_operations'], assigned_company_ids: [fixture.company_id],
    } });
    if (path === '/companies') return json(route, {
      companies: [{ id: fixture.company_id, organization_id: fixture.organization_id, name: fixture.company_name, organization_name: 'Sample Ledger Firm',
        active: true, demo: true, pay_frequency: 'biweekly', accounting_entries_available: true }],
      current_company_id: fixture.company_id, can_switch_company: false, can_manage_clients: false,
    });
    if (!path.startsWith(books)) return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });

    const now = recorded[stage];
    if (path === `${books}/entries`) return json(route, fixture.list);
    if (path === `${books}/entries/unsigned`) return json(route, now.unsigned);
    if (path === `${books}/accounts`) return json(route, now.accounts);
    if (path === `${books}/choices`) return json(route, fixture.choices);
    if (path === `${books}/choices/bulk`) {
      const { choices } = request.postDataJSON() as { choices: AccountChoiceInput[] };
      saved.push(choices);
      if (nameTaken) {
        nameTaken = false;
        return json(route, { ...fixture.taken_error, row: choices.findIndex((row) => row.key === phoneKey) }, 409);
      }
      const answer = stage === 'start' ? fixture.starter_saved : fixture.get_back_saved;
      stage = stage === 'start' ? 'ready' : 'correction_ready';
      return json(route, answer, 201);
    }
    const sign = /\/entries\/(\d+)\/sign$/.exec(path);
    if (sign) {
      const { kind, source_id, fingerprint } = request.postDataJSON();
      const step = next[stage]!;
      expect(`${sign[1]}:${kind}`).toBe(step.at);
      const shown = now.details[sign[1]].entries.find((entry) => entry.kind === kind)!;
      expect({ source_id, fingerprint }).toEqual({ source_id: shown.source_id, fingerprint: shown.fingerprint });
      stage = step.to;
      return json(route, step.answer, 201);
    }
    const id = /\/entries\/(\d+)$/.exec(path)![1];
    if (new URL(request.url()).searchParams.get('summary') === 'true') return json(route, now.statuses[id]);
    return json(route, options.reshape ? options.reshape(now.details[id]) : now.details[id]);
  });
  await page.goto('/accounting-entries');
  return { saved };
}

async function capture(page: Page, name: string) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  // The page scrolls inside itself when it's wide, so show all of it.
  const { width, height } = page.viewportSize()!;
  const whole = await page.evaluate(() => Math.max(document.documentElement.scrollHeight, document.querySelector('main')!.scrollHeight));
  await page.setViewportSize({ width, height: Math.max(height, whole) });
  await page.screenshot({ path: `${process.env.EVIDENCE_DIR ?? 'test-results/first-paydays'}/${name}-${width}.png`, animations: 'disabled' });
  await page.setViewportSize({ width, height });
}

const open = (page: Page, name: RegExp) => page.getByRole('button', { name }).first().click();
const sign = async (page: Page) => {
  await page.getByRole('button', { name: 'Sign entry', exact: true }).click();
  await page.getByRole('dialog', { name: 'Sign this entry?' }).getByRole('button', { name: 'Confirm and sign' }).click();
};
const save = (page: Page) => page.getByRole('button', { name: 'Save accounts', exact: true });
const fillLeftQuestions = async (page: Page, phoneAccount: string) => {
  await page.getByLabel('Does this pay an existing reimbursement claim, or is it a new expense?').selectOption('new_expense');
  const phone = page.getByLabel('Account for Phone allowance');
  await phone.selectOption('new');
  await phone.locator('xpath=..').getByLabel('Account name').fill(phoneAccount);
  await page.getByLabel('Did the company lend this money, or does it go to another lender?').selectOption('company_advance');
  await page.getByLabel('Account for Laptop advance').selectOption('new');
  return phone;
};
const useStarterList = async (page: Page) => {
  await page.getByRole('button', { name: 'Use a starter list' }).click();
  await expect(page.getByRole('heading', { name: 'Starter list' })).toBeFocused();
  await page.getByLabel('Account name for Payroll taxes payable').fill('Payroll liabilities');
};

test.use({ launchOptions: { args: ['--mute-audio'] } });

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 850 }]) {
  test.describe(`First paydays at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('goes from a starter list to a signed entry and on to the next payday', async ({ page }) => {
      const { saved } = await mockBooks(page, 'start');
      await expect(page.getByRole('button', { name: /^Dec 10, 2026 · Correction/ })).toBeVisible();
      await expect(page.getByRole('button', { name: /^Dec 11, 2026 · Bonus/ })).toBeVisible();
      await expect(page.getByRole('button', { name: /^Void of Suri Example’s paycheck · Dec 18, 2026/ })).toBeVisible();
      await expect(page.getByText('Checking status…')).toHaveCount(0);
      await capture(page, 'paydays');
      await open(page, /^Nov 19, 2026/);
      await expect(page.getByRole('button', { name: 'Use a starter list' })).toBeVisible();
      await capture(page, 'questions');
      await useStarterList(page);
      await expect(page.getByText('You already have this one. Regular wages, Overtime wages')).toBeVisible();
      await expect(page.getByLabel('Account type for Payroll taxes payable')).toHaveValue('liability');
      await capture(page, 'starter-list');
      await page.getByRole('button', { name: 'Use these accounts' }).click();
      expect(saved).toHaveLength(0);
      await expect(page.getByText('2 questions still need your answer. Then press Save accounts.')).toBeVisible();

      // One new account answers every question that suggested it, and only the first shows it to edit.
      const firstTax = page.getByLabel('Account for Guam income tax withheld', { exact: true });
      await expect(firstTax.locator('xpath=..').getByLabel('Account name')).toHaveValue('Payroll liabilities');
      const medicare = page.getByLabel('Account for Medicare withheld', { exact: true });
      await expect(medicare.locator('option:checked')).toHaveText('Payroll liabilities · New');
      await expect(medicare.locator('xpath=..')).toContainText('Shares the new account in “Account for Guam income tax withheld”. Edit it there.');
      await expect(page.getByText('Child support · Sample Support Office', { exact: true })).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Untaxed pay to people' })).toBeVisible();
      await fillLeftQuestions(page, 'Phone expense');
      await capture(page, 'starter-filled');
      await save(page).click();
      await expect(page.getByText('Check it, then sign', { exact: true })).toBeVisible();
      expect(byKey(saved[0])).toEqual(byKey(starterRequest));

      await capture(page, 'entry-by-account');
      await sign(page);
      const next = page.getByRole('button', { name: 'Next: Dec 10, 2026 payday · Correction' });
      await expect(next).toBeVisible();
      await expect(page.getByRole('button', { name: 'Withdraw signature' })).toBeVisible();
      await capture(page, 'signed-next');
      await next.click();
      await expect(page.getByRole('heading', { name: 'Dec 10, 2026 payday · Correction' })).toBeVisible();
    });

    test('clears a row’s error once it’s fixed, then saves everything', async ({ page }) => {
      const { saved } = await mockBooks(page, 'start', { nameTaken: true });
      await open(page, /^Nov 19, 2026/);
      await useStarterList(page);
      await page.getByRole('button', { name: 'Use these accounts' }).click();
      const phone = await fillLeftQuestions(page, 'Wages expense');
      await save(page).click();
      await expect(page.getByRole('alert')).toHaveText(fixture.taken_error.error);
      await expect(page.getByText('No accounts were saved.')).toBeVisible();
      await capture(page, 'row-error');
      await phone.locator('xpath=..').getByLabel('Account name').fill('Phone expense');
      await expect(page.getByRole('alert')).toHaveCount(0);
      await expect(page.getByText('No accounts were saved.')).toHaveCount(0);
      await save(page).click();
      await expect(page.getByText('Check it, then sign', { exact: true })).toBeVisible();
      expect(saved).toHaveLength(2);
      expect(byKey(saved[1])).toEqual(byKey(starterRequest));
    });

    test('lets a new account typed in one question answer another before saving', async ({ page }) => {
      await mockBooks(page, 'start');
      await open(page, /^Nov 19, 2026/);
      const regular = page.getByLabel('Account for Regular wages', { exact: true });
      const overtime = page.getByLabel('Account for Overtime wages', { exact: true });
      await expect(regular.locator('option', { hasText: 'Wages expense' })).toHaveText(['6000 · Wages expense (suggested)']);
      await expect(regular.locator('option[value=new]')).toHaveText('Add a new account');
      await regular.selectOption('new');
      await regular.locator('xpath=..').getByLabel('Account name').fill('Kitchen wages');
      await overtime.selectOption({ label: 'Kitchen wages · New' });
      await regular.locator('xpath=..').getByLabel('Account name').fill('Shop wages');
      await expect(overtime.locator('option:checked')).toHaveText('Shop wages · New');
      // The account moves with the question that still uses it.
      await regular.selectOption({ label: '6000 · Wages expense (suggested)' });
      await expect(overtime.locator('xpath=..').getByLabel('Account name')).toHaveValue('Shop wages');
    });

    test('suggests a type for a reimbursement claim answered before the starter list opens', async ({ page }) => {
      await mockBooks(page, 'start');
      await open(page, /^Nov 19, 2026/);
      await page.getByLabel('Does this pay an existing reimbursement claim, or is it a new expense?').selectOption('reimbursement_claim');
      await page.getByRole('button', { name: 'Use a starter list' }).click();
      await expect(page.getByLabel('Account type for Reimbursements payable')).toHaveValue('liability');
      await page.getByRole('button', { name: 'Use these accounts' }).click();
      await expect(page.getByRole('heading', { name: 'Starter list' })).toHaveCount(0);
      await expect(page.getByLabel('Account for Phone allowance').locator('option:checked')).toHaveText('Reimbursements payable · New (suggested)');
    });

    test('won’t put a tax owed in an expense account that has the same name', async ({ page }) => {
      await mockBooks(page, 'start');
      await open(page, /^Nov 19, 2026/);
      const overtime = page.getByLabel('Account for Overtime wages', { exact: true });
      await overtime.selectOption('new');
      await overtime.locator('xpath=..').getByLabel('Account name').fill('Kitchen wages');
      await page.getByRole('button', { name: 'Use a starter list' }).click();
      const taxes = page.getByLabel('Account name for Payroll taxes payable');
      for (const name of ['Wages expense', 'kitchen wages']) {
        await taxes.fill(name);
        await page.getByRole('button', { name: 'Use these accounts' }).click();
        await expect(page.getByRole('alert')).toHaveText(new RegExp(`“${name}” is already an expense account. Use another name, or choose that type.`, 'i'));
        await expect(taxes).toBeFocused();
        if (name === 'Wages expense') await capture(page, 'starter-name-taken');
      }
      await taxes.fill('Payroll liabilities');
      await page.getByRole('button', { name: 'Use these accounts' }).click();
      await expect(page.getByLabel('Account for Medicare withheld', { exact: true }).locator('option:checked')).toHaveText('Payroll liabilities · New');
    });

    test('keeps an answer chosen by hand while the starter list is open', async ({ page }) => {
      await mockBooks(page, 'start');
      await open(page, /^Nov 19, 2026/);
      await useStarterList(page);
      const contractor = page.getByLabel('Account for Contractor fees', { exact: true });
      await contractor.selectOption({ label: '6000 · Wages expense' });
      const takeHome = page.getByLabel('Account for Take-home pay', { exact: true });
      await takeHome.selectOption('new');
      await expect(takeHome.locator('xpath=..').getByLabel('Account name')).toHaveValue('Take-home pay payable');
      await expect(page.getByText('You typed this one below. It will be added when you save. Contractor take-home pay')).toBeVisible();
      await expect(page.getByRole('checkbox', { name: 'Use Contract labor' })).toHaveCount(0);
      await page.getByRole('button', { name: 'Use these accounts' }).click();
      await expect(contractor.locator('option:checked')).toHaveText('6000 · Wages expense');
      await expect(contractor.locator('option', { hasText: 'Contract labor' })).toHaveText(['Add a new account · Contract labor']);
      await expect(page.getByLabel('Account for Contractor take-home pay', { exact: true }).locator('option:checked')).toHaveText('Take-home pay payable · New (suggested)');
      await expect(page.getByLabel('Account for Medicare withheld', { exact: true }).locator('option:checked')).toHaveText('Payroll liabilities · New');
    });

    test('asks who was overpaid and where pay to get back is tracked', async ({ page }) => {
      const { saved } = await mockBooks(page, 'first_signed');
      await open(page, /^Dec 10, 2026 · Correction/);
      const account = page.getByLabel('Milo Practice was overpaid $140.00. Which account tracks money to get back?');
      await expect(account).toBeVisible();
      await expect(page.getByText('Pay to get back', { exact: true })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Use a starter list' })).toHaveCount(0);
      await capture(page, 'pay-to-get-back');
      await account.selectOption({ label: 'Employee advances (suggested)' });
      await save(page).click();
      await expect(page.getByText('Check it, then sign', { exact: true })).toBeVisible();
      expect(saved).toEqual([fixture.get_back_request.map((row) => ({ ...row, expected_id: null }))]);
      await sign(page);
      await expect(page.getByRole('button', { name: 'Next: Dec 11, 2026 payday · Bonus' })).toBeVisible();
      await page.getByRole('button', { name: 'Accounts', exact: true }).click();
      for (const name of ['Pay to get back', 'Child support · Sample Support Office', 'Laptop advance', 'Phone allowance']) {
        await expect(page.getByRole('button', { name: `Change account for ${name}`, exact: true })).toBeVisible();
      }
      await capture(page, 'accounts');
    });

    test('opens an account by keyboard to show the people behind its total', async ({ page }) => {
      await mockBooks(page, 'ready');
      await open(page, /^Nov 19, 2026/);
      const table = page.getByRole('table', { name: 'Entry amounts' });
      const wages = table.getByRole('button', { name: '6000 · Wages expense' });
      await expect(wages).toHaveAttribute('aria-expanded', 'false');
      await expect(table.getByText('Suri Example')).toHaveCount(0);
      await wages.focus();
      await page.keyboard.press('Enter');
      await expect(wages).toHaveAttribute('aria-expanded', 'true');
      await expect(table.getByRole('row', { name: 'Suri Example Regular wages $1,000.00 —' })).toBeVisible();
      await expect(table.getByRole('row', { name: 'Milo Practice Regular wages $800.00 —' })).toBeVisible();
      expect(await wages.evaluate((element) => element.getBoundingClientRect().height)).toBeGreaterThanOrEqual(44);
      await capture(page, 'account-open');
      await page.keyboard.press('Space');
      await expect(table.getByText('Suri Example')).toHaveCount(0);
    });

    test('points to a waiting void, names the person, and offers the next payday after it', async ({ page }) => {
      await mockBooks(page, 'mid_signed');
      await open(page, /^Dec 17, 2026/);
      await expect(page.getByText('Void of Suri Example’s paycheck: its entry is below and still needs to be signed.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Next: Void of Suri Example’s paycheck, Dec 18, 2026' })).toBeVisible();
      await capture(page, 'void-waiting');
      await page.getByRole('button', { name: 'Go to the void' }).click();
      await expect(page.getByRole('heading', { name: 'Void of Suri Example’s paycheck for Dec 18, 2026' })).toBeFocused();
      await expect(page.getByText(/in a different year/)).toHaveCount(0);
      await sign(page);
      await expect(page.getByText(/still needs to be signed/)).toHaveCount(0);
      await page.getByRole('button', { name: 'Next: Dec 31, 2026 payday' }).click();
      await expect(page.getByRole('heading', { name: 'Dec 31, 2026 payday', exact: true })).toBeVisible();
    });

    test('says what is true of each void, and each button goes to the right one', async ({ page }) => {
      // The recorded void, copied once for each status.
      const statuses = ['ready', 'payroll_changed', 'refused', 'refused'] as const;
      await mockBooks(page, 'mid_signed', { reshape: (detail) => {
        const copies = <T extends { source_id: number }>([payday, voided]: T[], change: (row: T, index: number) => T) =>
          [payday, ...statuses.map((_, index) => change({ ...voided, source_id: voided.source_id + index }, index))];
        const signed = detail.entries[0].signed;
        return { ...detail,
          entries: copies(detail.entries, (row, index) => (statuses[index] === 'payroll_changed' ? { ...row, signed } : row)),
          summaries: copies(detail.summaries, (row, index) => ({ ...row, status: statuses[index],
            reason: statuses[index] === 'refused' ? 'The original payroll liability posting is missing.' : null })),
          account_setup: copies(detail.account_setup, (row) => row) };
      } });
      await open(page, /^Dec 17, 2026/);
      const notices = page.getByRole('list', { name: 'Voids to look at' });
      await expect(notices.getByRole('paragraph')).toHaveText([
        'Void of Suri Example’s paycheck: its entry is below and still needs to be signed.',
        'Void of Suri Example’s paycheck: payroll changed after it was signed.',
        '2 voids can’t be booked yet.',
      ]);
      await capture(page, 'void-statuses');
      const first = recorded.mid_signed.details[paydays.mid].entries[1].source_id;
      for (const [button, index] of [['Go to the void', 0], ['See what changed', 1], ['See why', 2]] as const) {
        await notices.getByRole('button', { name: button, exact: true }).click();
        await expect(page.locator(`[id="paycheck_reversal-${first + index}"]`)).toBeFocused();
      }
    });

    test('says when a void is dated in a different year from its payday', async ({ page }) => {
      await mockBooks(page, 'last_signed');
      await open(page, /^Void of the payday · Jan 9, 2027/);
      await expect(page.getByText('This void is dated Jan 9, 2027, in a different year from its Dec 31, 2026 payday.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Sign entry', exact: true })).toBeVisible();
      await capture(page, 'void-next-year');
    });
  });
}

test('the starter list stops two accounts from sharing a name with different types, and leaves out what’s cleared', async ({ page }) => {
  await mockBooks(page, 'start');
  await open(page, /^Nov 19, 2026/);
  await page.getByRole('button', { name: 'Use a starter list' }).click();
  await page.getByLabel('Account name for Take-home pay payable').fill('Contract labor');
  await page.getByRole('button', { name: 'Use these accounts' }).click();
  await expect(page.getByRole('alert').first()).toHaveText('Another account here has this name with a different type. Change one of them.');
  await page.getByLabel('Account name for Take-home pay payable').fill('Net pay owed');
  await expect(page.getByRole('alert')).toHaveCount(0);
  await page.getByRole('checkbox', { name: 'Use Contract labor' }).uncheck();
  await page.getByRole('button', { name: 'Use these accounts' }).click();
  await expect(page.getByLabel('Account for Contractor fees', { exact: true })).toHaveValue('');
  await expect(page.getByLabel('Account for Take-home pay', { exact: true }).locator('option:checked')).toHaveText('Net pay owed · New');
});

test('the Accounts tab can still change a choice to a new account', async ({ page }) => {
  const { saved } = await mockBooks(page, 'first_signed');
  await page.getByRole('button', { name: 'Accounts', exact: true }).click();
  await page.getByRole('button', { name: 'Change account for Pay to get back', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Change account' });
  await dialog.getByLabel('Account for Pay to get back').selectOption('new');
  await dialog.getByLabel('Account name').fill('Due from staff');
  await dialog.getByLabel('Account type').selectOption('asset');
  await dialog.getByRole('button', { name: 'Save choice' }).click();
  await expect(dialog).toHaveCount(0);
  const current = (fixture.choices.choices as unknown as SavedChoice[]).find((choice) => choice.label === 'Pay to get back')!;
  expect(saved).toEqual([[{ key: current.key, expected_id: current.id, treatment: 'use_account', new_account: { name: 'Due from staff', account_type: 'asset' } }]]);
});

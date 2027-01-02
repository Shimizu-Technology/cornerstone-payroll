import { expect, test, type Page, type Route } from '@playwright/test';
import type { AccountChoiceInput, PaydayDetail, PaydayStatus } from '../src/services/books';
import recorded from './fixtures/accounting-entries.json' with { type: 'json' };

// Responses recorded in a Rails request spec with synthetic payroll.
const books = '/admin/books';
const company = { id: recorded.company_id, organization_id: recorded.organization_id, name: recorded.company_name,
  organization_name: 'Sample Ledger Firm',
  active: true, demo: true, pay_frequency: 'weekly', accounting_entries_available: true };
const alternativeWages = { id: 90_001, name: 'Hourly payroll', number: '6010', account_type: 'expense', active: true, lock_version: 0 };
const reviewingSigner = 'Kai Example';
const unavailableAccount = { row: 0, code: 'account_unavailable', error: "Choose one of this client's active accounts." };
const takenAccount = 'Another active account already uses that name or number.';

type World = 'first_time' | 'ready' | 'signed' | 'changed' | 'ready_again' | 'signed_again' | 'support';
type Views = { detail: PaydayDetail; status: PaydayStatus };
const views = recorded as unknown as Record<World | 'void' | 'refusal' | 'failed_check', Views>;
const primaryId = views.ready.detail.pay_period_id;
const paydayLabel = new Intl.DateTimeFormat('en-US', {
  dateStyle: 'medium', timeZone: 'UTC',
}).format(new Date(`${recorded.list.paydays.find((row) => row.id === primaryId)!.pay_date}T00:00:00Z`));
const json = (route: Route, body: unknown, status = 200) => route.fulfill({ status, json: body });
const sizes = [{ width: 390, height: 844 }, { width: 1280, height: 850 }];

async function mockBooks(page: Page, start: World = 'first_time', flags: {
  secondPerson?: boolean;
  rejectBulk?: boolean;
  off?: boolean;
  switchClient?: boolean;
  manageAccounts?: boolean;
  viewOnly?: boolean;
  retireOnSave?: boolean;
  changeWhileSigning?: boolean;
  accountConflicts?: boolean;
  beforeDetail?: () => Promise<void>;
} = {}) {
  let state = start;
  let bulkSaves = 0;
  let signatures = 0;
  let withdrawals = 0;
  let staleEdit = flags.accountConflicts;
  let staleChoice = flags.accountConflicts;
  const accounts = structuredClone(recorded.accounts);
  const choices = structuredClone(recorded.choices);
  const history = structuredClone(recorded.history);
  if (flags.manageAccounts) accounts.accounts.push(alternativeWages);
  const otherCompany = { ...company, id: company.id + 1, name: 'Example Kite Shop', accounting_entries_available: false };
  await page.route('**/api/v1/**', async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/auth/view_as') return json(route, { name: recorded.actor_name, company_id: company.id,
      employee_url: null, expires_at: new Date(Date.now() + 20 * 60_000).toISOString() });
    if (path === '/auth/me') return json(route, {
      user: { id: recorded.actor_id + (flags.secondPerson ? 1 : 0),
        name: flags.secondPerson ? reviewingSigner : recorded.actor_name, email: 'books-staff@example.test', role: 'accountant',
        organization_id: company.organization_id, company_id: company.id, capabilities: ['payroll_operations'],
        assigned_company_ids: [company.id, ...(flags.switchClient ? [otherCompany.id] : [])] },
    });
    if (path === '/companies') return json(route, {
      companies: [{ ...company, accounting_entries_available: !flags.off }, ...(flags.switchClient ? [otherCompany] : [])],
      current_company_id: company.id, can_switch_company: Boolean(flags.switchClient), can_manage_clients: false,
    });
    if (!path.startsWith(books)) return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
    if (flags.off || req.headers()['x-company-id'] === String(otherCompany.id)) {
      return json(route, { code: 'module_off', error: 'Payroll accounting entries are off for this client.' }, 403);
    }
    expect(req.headers()['x-company-id']).toBe(String(company.id));
    if (path === `${books}/entries`) return json(route, recorded.list);
    if (path === `${books}/entries/unsigned`) return json(route, recorded.unsigned);
    if (path === `${books}/accounts`) return json(route,
      state === 'first_time' && !flags.retireOnSave && !flags.viewOnly ? recorded.empty_accounts : accounts);
    if (path === `${books}/choices`) return json(route, choices);
    if (path === `${books}/choices/history`) return json(route, history);
    if (flags.manageAccounts && path.startsWith(`${books}/accounts/`)) {
      expect(req.method()).toBe('PATCH');
      const account = accounts.accounts.find((row) => row.id === Number(path.split('/').at(-1)))!;
      const patch = req.postDataJSON();
      expect(patch.lock_version).toBe(account.lock_version);
      if (staleEdit) {
        staleEdit = false;
        Object.assign(account, { name: 'Wages updated by Tina', lock_version: account.lock_version + 1 });
        return json(route, { code: 'stale', error: 'This account changed since you opened it. Reload and try again.' }, 409);
      }
      if (accounts.accounts.some((other) => other.id !== account.id && other.active
        && (other.name === patch.name || (patch.number && other.number === patch.number)))) {
        return json(route, { error: takenAccount }, 409);
      }
      Object.assign(account, patch, { lock_version: account.lock_version + 1 });
      [...choices.choices, ...history.choices].filter((row) => row.account.id === account.id)
        .forEach((row) => Object.assign(row.account, account));
      return json(route, { account });
    }
    if (path === `${books}/choices/bulk`) {
      expect(req.method()).toBe('POST');
      if (flags.manageAccounts) {
        const [input] = req.postDataJSON().choices as AccountChoiceInput[];
        const current = choices.choices.find((row) => row.key === input.key)!;
        expect(input.expected_id).toBe(current.id);
        expect(input.treatment).toBe('use_account');
        if (staleChoice) {
          staleChoice = false;
          Object.assign(current, { id: current.id + 100, account: alternativeWages });
          return json(route, { row: 0, code: 'stale', error: 'Someone else changed this since you opened it. Reload and check it.' }, 409);
        }
        let nextAccount = accounts.accounts.find((account) => account.id === input.account_id);
        if (input.new_account) {
          const { name, number, account_type } = input.new_account;
          if (accounts.accounts.some((account) => account.active && (account.name === name || (number && account.number === number)))) {
            return json(route, { row: 0, error: takenAccount }, 409);
          }
          nextAccount = { id: 90_002, name, number: number || null, account_type, active: true, lock_version: 0 };
          accounts.accounts.push(nextAccount);
        }
        expect(nextAccount?.active).toBe(true);
        Object.assign(current, { id: current.id + 100, account: nextAccount });
        history.choices.unshift(structuredClone(current));
        return json(route, { choices: [current] }, 201);
      }
      const { choices: submitted } = req.postDataJSON() as { choices: AccountChoiceInput[] };
      expect(submitted).toHaveLength(4);
      bulkSaves++;
      if (flags.retireOnSave && bulkSaves === 1) {
        const wageAccount = accounts.accounts.find((account) => account.id === submitted[0].account_id)!;
        wageAccount.active = false;
        return json(route, unavailableAccount, 422);
      }
      expect(submitted.find((choice) => choice.new_account?.name === 'Wages expense')?.new_account).toEqual({
        name: 'Wages expense', account_type: 'expense', number: '6000',
      });
      expect(submitted.find((choice) => choice.treatment === 'company_advance')?.new_account?.account_type).toBe('asset');
      if (flags.rejectBulk && bulkSaves === 1) return json(route, recorded.bulk_error, 422);
      state = 'ready';
      return json(route, recorded.bulk, 201);
    }
    if (path === `${books}/entries/${primaryId}/sign`) {
      signatures++;
      const reviewed = views[state].detail.entries[0];
      expect(req.postDataJSON()).toEqual({ kind: reviewed.kind, source_id: reviewed.source_id, fingerprint: reviewed.fingerprint });
      if (flags.secondPerson) {
        state = 'signed';
        return json(route, recorded.second_person, 409);
      }
      if (flags.changeWhileSigning) {
        state = 'changed';
        return json(route, { ...recorded.sign, status: 'payroll_changed', message: views.changed.status.entries[0].reason }, 201);
      }
      const signingAgain = state === 'ready_again';
      state = signingAgain ? 'signed_again' : 'signed';
      return json(route, signingAgain ? recorded.sign_again : recorded.sign, 201);
    }
    if (path === `${books}/signed_entries/${recorded.sign.signed.id}/withdraw`) {
      withdrawals++;
      expect(req.postDataJSON()).toEqual({ reason: 'Payroll was corrected', expected_export_status: 'not_exported' });
      state = 'ready_again';
      return json(route, recorded.withdraw);
    }
    const match = /\/entries\/(\d+)$/.exec(path);
    if (match) {
      const id = Number(match[1]);
      const view = id === primaryId ? views[state] : [views.void, views.refusal, views.failed_check].find((item) => item.detail.pay_period_id === id);
      if (!view) throw new Error(`Missing payday ${id}`);
      if (url.searchParams.get('summary') === 'true') return json(route, view.status);
      await flags.beforeDetail?.();
      return json(route, view.detail);
    }
    throw new Error(`Unexpected books request ${req.method()} ${path}`);
  });
  await page.goto(`/accounting-entries${flags.viewOnly ? `#support-view=${'v'.repeat(43)}` : ''}`);
  return { saves: () => bulkSaves, signatures: () => signatures, withdrawals: () => withdrawals, otherCompany };
}

async function capture(page: Page, name: string, width: number) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
  if (process.env.CAPTURE_EVIDENCE === '1') {
    if (width < 640 && !await page.getByRole('dialog').count()) {
      await page.evaluate(() => window.scrollTo(0, 0));
    }
    if (width === 1280 && ['ready-to-sign', 'signed', 'accounts'].includes(name)) {
      await page.locator('main').evaluate((element) => { element.scrollTop = 0; });
    }
    await page.screenshot({ path: `${process.env.EVIDENCE_DIR ?? 'test-results/accounting-entries'}/${name}-${width}.png`,
      fullPage: true, animations: 'disabled' });
  }
}

async function openPrimary(page: Page) {
  await page.getByRole('button', { name: new RegExp(paydayLabel) }).click();
}

async function confirmSign(page: Page, captureWidth?: number, signer = recorded.actor_name) {
  await page.getByRole('button', { name: 'Sign entry', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Sign this entry?' });
  await expect(dialog.getByText(new RegExp(`Signing as ${signer}`))).toBeVisible();
  const button = dialog.getByRole('button', { name: 'Confirm and sign' });
  await expect.poll(() => button.evaluate((element: HTMLButtonElement) => element.offsetHeight)).toBeGreaterThanOrEqual(44);
  if (captureWidth) {
    await capture(page, 'sign-confirmation', captureWidth);
    await button.evaluate((element: HTMLButtonElement) => { element.click(); element.click(); });
  }
  else await button.press('Enter');
}

test.use({ launchOptions: { args: ['--mute-audio'] } });

for (const viewport of sizes) {
  test.describe(`Accounting entries at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('chooses accounts together, corrects a row error, then signs', async ({ page }) => {
      const actions = await mockBooks(page, 'first_time', { rejectBulk: true });
      await expect(page.getByRole('button', { name: new RegExp(paydayLabel) })).toContainText('Needs accounts');
      await capture(page, 'paydays', viewport.width);
      await openPrimary(page);
      await expect(page.getByText('Choose 4 accounts', { exact: true })).toBeVisible();
      await page.getByRole('button', { name: 'Choose accounts' }).click();
      await expect(page.getByRole('heading', { name: 'Accounts to choose' })).toBeFocused();
      await capture(page, 'choose-accounts', viewport.width);
      const wage = page.getByLabel('Account for Regular wages', { exact: true });
      await wage.selectOption('new');
      const wageRow = wage.locator('xpath=..');
      await wageRow.getByLabel('Account number (optional)').fill('6000');
      await page.getByLabel('Account for Guam income tax withheld', { exact: true }).selectOption('new');
      await page.getByLabel('Account for Take-home pay', { exact: true }).selectOption('new');
      await page.getByLabel('Did the company lend this money, or does it go to another lender?').selectOption('company_advance');
      await page.getByLabel('Account for Loan deduction', { exact: true }).selectOption('new');
      expect(actions.saves()).toBe(0);
      const save = page.getByRole('button', { name: 'Save accounts', exact: true });
      await save.click();
      await expect(page.getByRole('alert')).toContainText(recorded.bulk_error.error);
      await expect(page.getByText('No accounts were saved.')).toBeVisible();
      await expect(wageRow.getByLabel('Account number (optional)')).toHaveValue('6000');
      await capture(page, 'save-accounts-error', viewport.width);
      await save.click();
      await expect(page.getByText('Check it, then sign', { exact: true })).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Next step' })).toBeFocused();
      expect(actions.saves()).toBe(2);
      await capture(page, 'ready-to-sign', viewport.width);
      await confirmSign(page, viewport.width);
      await expect(page.getByText(`Signed by ${recorded.actor_name} on`, { exact: false }).first()).toBeVisible();
      expect(actions.signatures()).toBe(1);
      await capture(page, 'signed', viewport.width);
    });

    test('withdraws a changed entry, shows its earlier signed copy and signs again', async ({ page }) => {
      const actions = await mockBooks(page, 'changed');
      await openPrimary(page);
      await expect(page.getByText('Payroll changed after this was signed. Withdraw it and sign the new one.')).toBeVisible();
      await capture(page, 'payroll-changed', viewport.width);
      await page.getByRole('button', { name: 'Withdraw signature', exact: true }).click();
      const dialog = page.getByRole('dialog', { name: 'Withdraw this signature?' });
      await dialog.getByRole('textbox', { name: 'Reason for withdrawing' }).fill('Payroll was corrected');
      await dialog.getByRole('button', { name: 'Withdraw signature', exact: true }).click();
      await expect(page.getByRole('heading', { name: 'Earlier versions' })).toBeVisible();
      await page.locator('summary').filter({ hasText: `Signed by ${recorded.actor_name}` }).click();
      await expect(page.getByText(/Withdrawn .*Payroll was corrected/)).toBeVisible();
      await capture(page, 'withdrawn', viewport.width);
      await confirmSign(page);
      await expect(page.getByRole('heading', { name: 'The signed entry' })).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Earlier versions' })).toBeVisible();
      expect(actions.withdrawals()).toBe(1);
      expect(actions.signatures()).toBe(1);
      await capture(page, 'signed-again', viewport.width);
    });

    test('shows a void, a refusal and an open failed check', async ({ page }) => {
      await mockBooks(page, 'ready');
      await page.getByRole('button', { name: /^Void of the payday/ }).click();
      await expect(page.getByText(/^Void of the payday · /)).toBeVisible();
      await expect(page.getByRole('button', { name: 'Sign entry', exact: true })).toBeVisible();
      await capture(page, 'void-entry', viewport.width);
      await page.getByRole('button', { name: 'Back to paydays' }).click();
      await page.getByRole('button', { name: /original payroll liability posting is missing/ }).click();
      await expect(page.getByRole('heading', { name: 'Can’t be booked yet' })).toBeVisible();
      await capture(page, 'refused-payday', viewport.width);
      await page.getByRole('button', { name: 'Back to paydays' }).click();
      await page.getByRole('button', { name: /doesn't match the loan record/ }).click();
      await expect(page.getByRole('heading', { name: 'Doesn’t match the loan records' })).toBeVisible();
      await expect(page.getByText('Check the loan payments recorded for this payday, then open it again.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Sign entry', exact: true })).toHaveCount(0);
      await capture(page, 'failed-check', viewport.width);
    });

    test('shows the Sign in as limit and account history', async ({ page }) => {
      await mockBooks(page, 'support');
      await openPrimary(page);
      await expect(page.getByText(/You’re using Sign in as/)).toBeVisible();
      await expect(page.getByRole('button', { name: /Sign entry|Withdraw signature/ })).toHaveCount(0);
      await capture(page, 'support', viewport.width);
      await page.getByRole('button', { name: 'Accounts', exact: true }).click();
      await expect(page.getByText('6000 · Wages expense', { exact: true }).first()).toBeVisible();
      await expect(page.getByRole('button', { name: 'Edit Wages expense' })).toBeVisible();
      const wagesChoice = page.getByRole('button', { name: 'Change account for Regular wages', exact: true });
      await wagesChoice.locator('xpath=..').getByText('Choice history', { exact: true }).click();
      await expect(wagesChoice.locator('xpath=..').getByText(`Chosen by ${recorded.actor_name}`, { exact: false })).toHaveCount(2);
      await capture(page, 'accounts', viewport.width);
    });

    test('edits, retires, restores and changes an account choice', async ({ page }) => {
      await mockBooks(page, 'ready', { manageAccounts: true });
      await page.getByRole('button', { name: 'Accounts', exact: true }).click();
      await page.getByRole('button', { name: 'Edit Wages expense' }).click();
      await page.getByRole('dialog', { name: 'Edit account' }).getByLabel('Account name').fill('Payroll wages');
      await page.getByRole('button', { name: 'Save account', exact: true }).click();
      await expect(page.getByRole('button', { name: 'Retire Payroll wages' })).toBeVisible();
      await page.getByRole('button', { name: 'Retire Payroll wages' }).click();
      await page.getByRole('dialog', { name: 'Retire this account?' }).getByRole('button', { name: 'Retire account' }).click();
      await page.getByRole('button', { name: 'Bring back Payroll wages' }).click();
      await page.getByRole('dialog', { name: 'Bring back this account?' }).getByRole('button', { name: 'Bring back account' }).click();
      await expect(page.getByRole('button', { name: 'Retire Payroll wages' })).toBeVisible();
      const change = page.getByRole('button', { name: 'Change account for Regular wages', exact: true });
      await change.click();
      await page.getByRole('dialog', { name: 'Change account' }).getByLabel('Account for Regular wages').selectOption(String(alternativeWages.id));
      await page.getByRole('button', { name: 'Save choice', exact: true }).click();
      await expect(change.locator('xpath=..').getByText('6010 · Hourly payroll', { exact: true })).toBeVisible();
      await change.locator('xpath=..').getByText('Choice history', { exact: true }).click();
      await expect(change.locator('xpath=..').getByText('6000 · Payroll wages', { exact: true })).toBeVisible();
      await capture(page, 'choice-history', viewport.width);
    });

    test('reopens the same payday when another person signs first', async ({ page }) => {
      const actions = await mockBooks(page, 'ready', { secondPerson: true });
      await openPrimary(page);
      await confirmSign(page, undefined, reviewingSigner);
      await expect(page.getByRole('alert')).toHaveText(recorded.second_person.error);
      await expect(page.getByRole('heading', { name: 'The signed entry' })).toBeVisible();
      await expect(page.getByRole('heading', { name: `${paydayLabel} payday` })).toBeVisible();
      expect(actions.signatures()).toBe(1);
      await capture(page, 'already-signed', viewport.width);
    });

    test('reloads after an account retires and keeps the other account choices', async ({ page }) => {
      await mockBooks(page, 'first_time', { retireOnSave: true });
      await openPrimary(page);
      const wage = page.getByLabel('Account for Regular wages', { exact: true });
      const wageAccount = recorded.accounts.accounts.find((account) => account.name === 'Wages expense')!;
      await wage.selectOption(String(wageAccount.id));
      const tax = page.getByLabel('Account for Guam income tax withheld', { exact: true });
      await tax.selectOption('new');
      // An account with the suggested name exists, so a second one starts without a name.
      await expect(tax.locator('xpath=..').getByLabel('Account name')).toHaveValue('');
      await tax.locator('xpath=..').getByLabel('Account name').fill('Tax deposits payable');
      await page.getByLabel('Account for Take-home pay', { exact: true }).selectOption({ label: 'Take-home pay payable (suggested)' });
      await page.getByLabel('Did the company lend this money, or does it go to another lender?').selectOption('company_advance');
      const loan = page.getByLabel('Account for Loan deduction', { exact: true });
      await loan.selectOption('new');
      await loan.locator('xpath=..').getByLabel('Account name').fill('Staff loans');
      const save = page.getByRole('button', { name: 'Save accounts', exact: true });
      await save.click();
      await expect(page.getByRole('alert')).toHaveText(unavailableAccount.error);
      const reload = page.getByRole('button', { name: 'Reload entry and accounts' });
      await expect(reload).toBeVisible();
      await reload.click();
      await expect(page.getByRole('alert')).toHaveCount(0);
      await expect(tax.locator('option:checked')).toHaveText('Tax deposits payable · New');
      await expect(tax.locator('xpath=..').getByLabel('Account name')).toHaveValue('Tax deposits payable');
      await expect(wage).toHaveValue('');
      await expect(wage.locator(`option[value="${wageAccount.id}"]`)).toHaveCount(0);
      await wage.selectOption('new');
      await wage.locator('xpath=..').getByLabel('Account number (optional)').fill('6000');
      await save.click();
      await expect(page.getByText('Check it, then sign', { exact: true })).toBeVisible();
    });

    test('shows the changed entry without a signed notice if payroll changes while signing', async ({ page }) => {
      await mockBooks(page, 'ready', { changeWhileSigning: true });
      await openPrimary(page);
      await confirmSign(page);
      await expect(page.getByText('Payroll changed after this was signed. Withdraw it and sign the new one.')).toBeVisible();
      await expect(page.getByText('Entry signed.', { exact: true })).toHaveCount(0);
    });

    test('shows entries and accounts without write controls in View as', async ({ page }) => {
      await mockBooks(page, 'first_time', { viewOnly: true, manageAccounts: true });
      await openPrimary(page);
      await expect(page.getByText(/You’re using View as. You can look at entries and accounts/)).toBeVisible();
      await expect(page.getByText('This entry needs accounts.')).toBeVisible();
      await expect(page.getByRole('button', { name: /Choose accounts|Save accounts|Sign entry|Withdraw signature/ })).toHaveCount(0);
      await capture(page, 'view-as', viewport.width);
      await page.getByRole('button', { name: 'Accounts', exact: true }).click();
      await expect(page.getByRole('heading', { name: 'Which accounts are used' })).toBeVisible();
      await expect(page.getByText('6000 · Wages expense', { exact: true }).first()).toBeVisible();
      await expect(page.getByRole('button', { name: /Edit |Retire |Bring back |Change account/ })).toHaveCount(0);
    });
  });
}

test('reloads stale account edits and choices before reopening the dialogs', async ({ page }) => {
  await mockBooks(page, 'ready', { manageAccounts: true, accountConflicts: true });
  await page.getByRole('button', { name: 'Accounts', exact: true }).click();
  await page.getByRole('button', { name: 'Edit Wages expense' }).click();
  let dialog = page.getByRole('dialog', { name: 'Edit account' });
  await dialog.getByRole('button', { name: 'Save account', exact: true }).click();
  await expect(dialog.getByRole('alert')).toContainText('This account changed since you opened it.');
  await expect(dialog.getByRole('button', { name: 'Save account', exact: true })).toBeDisabled();
  await dialog.getByRole('button', { name: 'Cancel' }).click();
  await page.getByRole('button', { name: 'Edit Wages updated by Tina' }).click();
  await expect(dialog.getByLabel('Account name')).toHaveValue('Wages updated by Tina');
  await dialog.getByRole('button', { name: 'Cancel' }).click();

  const change = page.getByRole('button', { name: 'Change account for Regular wages' });
  await change.click();
  dialog = page.getByRole('dialog', { name: 'Change account' });
  await dialog.getByRole('button', { name: 'Save choice', exact: true }).click();
  await expect(dialog.getByRole('alert')).toContainText('Someone else changed this since you opened it.');
  await dialog.getByRole('button', { name: 'Cancel' }).click();
  await change.click();
  await expect(dialog.getByLabel('Account for Regular wages')).toHaveValue(String(alternativeWages.id));
  await dialog.getByRole('button', { name: 'Save choice', exact: true }).click();
  await expect(dialog).toHaveCount(0);
});

test('keeps account editing available after a duplicate name', async ({ page }) => {
  await mockBooks(page, 'ready', { manageAccounts: true });
  await page.getByRole('button', { name: 'Accounts', exact: true }).click();
  await page.getByRole('button', { name: 'Edit Wages expense' }).click();
  const edit = page.getByRole('dialog', { name: 'Edit account' });
  const saveAccount = edit.getByRole('button', { name: 'Save account', exact: true });
  await edit.getByLabel('Account name').fill(alternativeWages.name);
  await saveAccount.click();
  await expect(edit.getByRole('alert')).toContainText(takenAccount);
  await expect(saveAccount).toBeEnabled();
  await expect(edit.getByRole('alert')).toHaveText(takenAccount);
  await edit.getByLabel('Account name').fill('Current wages');
  await saveAccount.click();
  await expect(edit).toHaveCount(0);
});

test('keeps choice saving available after a duplicate number', async ({ page }) => {
  await mockBooks(page, 'ready', { manageAccounts: true });
  await page.getByRole('button', { name: 'Accounts', exact: true }).click();
  await page.getByRole('button', { name: 'Change account for Regular wages' }).click();
  const choice = page.getByRole('dialog', { name: 'Change account' });
  const saveChoice = choice.getByRole('button', { name: 'Save choice', exact: true });
  await choice.getByLabel('Account for Regular wages').selectOption('new');
  await choice.getByLabel('Account name').fill('New wages');
  await choice.getByLabel('Account type').selectOption('expense');
  const number = choice.getByLabel('Account number (optional)');
  await number.fill(alternativeWages.number);
  await saveChoice.click();
  await expect(choice.getByRole('alert')).toContainText(takenAccount);
  await expect(saveChoice).toBeEnabled();
  await expect(choice.getByRole('alert')).toHaveText(takenAccount);
  await number.fill('6020');
  await saveChoice.click();
  await expect(choice).toHaveCount(0);
  await expect(page.getByText('6020 · New wages', { exact: true }).first()).toBeVisible();
});

test('hides Accounting entries from Find when the client switch is off', async ({ page }) => {
  await mockBooks(page, 'ready', { off: true });
  await expect(page.getByRole('alert')).toContainText('Payroll accounting entries are off for this client.');
  await page.getByRole('button', { name: 'Find a page or client' }).first().click();
  await page.getByPlaceholder(/Type a page/).fill('Accounting entries');
  await expect(page.getByRole('dialog').getByText('Accounting entries', { exact: true })).toHaveCount(0);
});

test('Find opens Accounting entries for a client with the switch on', async ({ page }) => {
  await mockBooks(page, 'ready');
  await page.goto('/app');
  await page.getByRole('button', { name: 'Find a page or client' }).first().click();
  await page.getByPlaceholder(/Type a page/).fill('Accounting entries');
  await page.getByRole('dialog').getByText('Accounting entries', { exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Accounting entries', exact: true })).toBeVisible();
});

test('switching clients while a payday loads cannot show the old payday', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  let release: () => void = () => {};
  const waiting = new Promise<void>((resolve) => { release = resolve; });
  const actions = await mockBooks(page, 'ready', { switchClient: true, beforeDetail: () => waiting });
  await openPrimary(page);
  await expect(page.getByText('Loading the payday…')).toBeVisible();
  await page.getByRole('button', { name: /Switch client/ }).click();
  await page.getByRole('dialog', { name: 'Switch client' }).getByText(actions.otherCompany.name, { exact: true }).click();
  release();
  await expect(page.getByRole('heading', { name: `${paydayLabel} payday` })).toHaveCount(0);
  await expect(page.getByRole('button', { name: `Working on ${actions.otherCompany.name}. Switch client` })).toBeVisible();
});

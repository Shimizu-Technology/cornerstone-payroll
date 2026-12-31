import { expect, test, type Page, type Route } from '@playwright/test';

const harnessModule = '/e2e/fixtures/check-print-dialog-harness.tsx';
const queuePattern = '**/admin/pay_periods/703/check_print_queue';

const queueResponse = {
  items: [{ key: 'payroll_item:901', source_type: 'payroll_item', source_id: 901, check_number: '1001', payee: 'Test Employee', amount: 100, kind: 'employee', kind_label: 'Employee', status: 'unprinted', print_count: 0, printed_at: null, prepared_at: null, eligible: true, disabled_reason: null }],
  meta: {
    total: 1, eligible: 1, unprinted: 1, prepared: 0, printed: 0, voided: 0, check_stock_type: 'bottom_check', next_check_number: 1100, slot_count: 1,
    printer_profile: { id: 8, name: 'Payroll Room Printer', check_stock_type: 'bottom_check', lock_version: 3, updated_at: '2026-09-22T00:00:00Z' },
  },
};

const printerProfile = {
  id: 8, organization_id: 2, name: 'Payroll Room Printer', description: null, notes: null,
  check_stock_type: 'bottom_check', check_offset_x: 0.125, check_offset_y: -0.05,
  check_layout_config: {}, is_default: false, created_by_id: 1, created_by_name: 'Leon',
  updated_by_id: 1, updated_by_name: 'Leon', selection_count: 1, selected_for_current_user: true,
  lock_version: 3, created_at: '2026-09-22T00:00:00Z', updated_at: '2026-09-22T00:00:00Z',
};

interface HeldRequest {
  started: Promise<void>;
  release: () => void;
  cleanup: () => Promise<void>;
}

async function mountHarness(page: Page): Promise<void> {
  await page.goto('/');
  await page.addScriptTag({ type: 'module', content: `import { mountCheckPrintDialogHarness } from '${harnessModule}'; mountCheckPrintDialogHarness();` });
}

async function fulfillJson(route: Route, body: unknown, status = 200): Promise<void> {
  await route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

async function routeWorkspace(page: Page): Promise<void> {
  await page.route('**/admin/printer_profiles', (route) => fulfillJson(route, { printer_profiles: [printerProfile], selections: [], active_printer_profile_id: 8 }));
  await page.route('**/admin/pay_periods/703/check_print_runs', (route) => fulfillJson(route, { check_print_runs: [] }));
  await page.route('**/admin/pay_periods/703/check_print_generations/active', (route) => fulfillJson(route, { check_print_generation: null }));
}

for (const width of [390, 1280]) {
  test(`check number conflicts can be fixed in the worksheet at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await routeWorkspace(page);
    const employee = queueResponse.items[0];
    const tax = { ...employee, key: 'non_employee_check:902', source_type: 'non_employee_check', source_id: 902,
      check_number: '1002', payee: 'Example tax office', kind: 'tax_deposit', kind_label: 'Tax deposit' };
    const queue = { ...queueResponse, items: [employee, tax], meta: { ...queueResponse.meta, total: 2, eligible: 2 } };
    await page.route(queuePattern, (route) => fulfillJson(route, queue));
    let saves = 0;
    await page.route('**/admin/pay_periods/703/check_numbers', (route) => {
      saves += 1;
      return fulfillJson(route, {
        code: 'check_number_conflict',
        error: 'Check number 0999 belongs to a voided check. Use a new number.',
        conflict: { kind: 'voided_paycheck', live: false, number: '0999', description: 'voided check #999' },
        suggested_check_numbers: ['1100', '1102'],
      }, 422);
    });
    await mountHarness(page);
    const dialog = page.getByRole('dialog', { name: 'Print checks' });
    const employeeNumber = dialog.getByRole('textbox', { name: 'Check number for Test Employee' });
    const taxNumber = dialog.getByRole('textbox', { name: 'Check number for Example tax office' });
    const save = dialog.getByRole('button', { name: 'Save check numbers', exact: true });
    await employeeNumber.fill('0999');
    await taxNumber.fill('999');
    for (const field of [employeeNumber, taxNumber]) {
      await expect(field).toHaveAccessibleDescription(/Check #999 is also on (Test Employee|Example tax office)'s check/);
      await expect(field).toHaveAttribute('aria-invalid', 'true');
    }
    await expect(save).toBeDisabled();
    expect(saves).toBe(0);

    await taxNumber.fill('0998');
    await save.click();
    await expect(dialog.getByRole('alert')).toContainText("Check #0999 can't be used again. It belongs to voided check #999. Put back the saved numbers, or use the next free numbers.");
    const putBack = dialog.getByRole('button', { name: 'Put back 1001–1002' });
    await putBack.scrollIntoViewIfNeeded();
    if (process.env.EVIDENCE_DIR) await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/after-${width}.png`, animations: 'disabled' });
    await putBack.focus();
    await page.keyboard.press('Enter');
    await expect(employeeNumber).toHaveValue('1001');
    await expect(taxNumber).toHaveValue('1002');
    await expect(save).toHaveCount(0);
    expect(saves).toBe(1);

    await employeeNumber.fill('0999');
    await taxNumber.fill('0998');
    await save.click();
    await dialog.getByRole('button', { name: 'Use 1100, 1102' }).click();
    await expect(employeeNumber).toHaveValue('1100');
    await expect(taxNumber).toHaveValue('1102');
    await expect(save).toBeFocused();
    expect(saves).toBe(2);

    await page.keyboard.press('Enter');
    await expect(dialog.getByRole('button', { name: 'Confirm and save check numbers' })).toBeVisible();
    expect(saves).toBe(2);
  });
}

async function holdAndReject(page: Page, pattern: string, method: string, message: string): Promise<HeldRequest> {
  let signalStarted!: () => void;
  let releaseRequest!: () => void;
  const started = new Promise<void>((resolve) => { signalStarted = resolve; });
  const released = new Promise<void>((resolve) => { releaseRequest = resolve; });
  const handler = async (route: Route): Promise<void> => {
    if (route.request().method() !== method) return route.continue();
    signalStarted();
    await released;
    await fulfillJson(route, { error: message }, 422);
  };
  await page.route(pattern, handler);
  return { started, release: releaseRequest, cleanup: async () => { releaseRequest(); await page.unroute(pattern, handler); } };
}

test('check printing uses a structured loading workspace and still allows closing', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  const loadingRequest = await holdAndReject(page, queuePattern, 'GET', 'Queue load failed');
  try {
    await mountHarness(page);
    await loadingRequest.started;
    const dialog = page.getByRole('dialog', { name: 'Print checks' });
    await expect(dialog.getByLabel('Loading check print workspace')).toBeVisible();
    await dialog.getByRole('button', { name: 'Close' }).click();
    await expect(dialog).toBeHidden();
  } finally {
    await loadingRequest.cleanup();
  }
});

test('the printer chooser stays usable at laptop height and sends people to setup to add a printer', async ({ page }): Promise<void> => {
  await page.setViewportSize({ width: 1366, height: 768 });
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, queueResponse));
  await mountHarness(page);

  const workspace = page.getByRole('dialog', { name: 'Print checks' });
  await workspace.getByRole('button', { name: 'Change printer' }).click();
  const manager = page.getByRole('dialog', { name: 'Choose a printer' });
  await expect(manager).toBeVisible();
  const laptopBounds = await manager.boundingBox();
  expect(laptopBounds).not.toBeNull();
  expect(Math.abs(laptopBounds!.x + laptopBounds!.width / 2 - 1366 / 2)).toBeLessThan(2);
  await expect(manager.getByRole('button', { name: 'Done' })).toBeVisible();
  await expect(manager.getByRole('button', { name: /New profile|Create/ })).toHaveCount(0);
  await expect(manager.getByRole('link', { name: /Add or adjust a printer on the Check printing setup page/ })).toHaveAttribute('href', '/check-settings?return_to=%2F');
  await page.setViewportSize({ width: 2048, height: 1137 });
  const desktopBounds = await manager.boundingBox();
  expect(desktopBounds).not.toBeNull();
  expect(Math.abs(desktopBounds!.x + desktopBounds!.width / 2 - 2048 / 2)).toBeLessThan(2);
});

test('phone check list stays visible when the centered printer chooser closes', async ({ page }): Promise<void> => {
  await page.setViewportSize({ width: 390, height: 844 });
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, queueResponse));
  await mountHarness(page);

  const workspace = page.getByRole('dialog', { name: 'Print checks' });
  const mobileList = workspace.getByLabel('Checks available to print');
  await expect(mobileList.getByText('Test Employee')).toBeVisible();
  await expect(mobileList.getByRole('checkbox', { name: 'Select check 1001' })).toBeVisible();
  await workspace.getByRole('button', { name: 'Change printer' }).click();

  const manager = page.getByRole('dialog', { name: 'Choose a printer' });
  await expect(manager).toBeVisible();
  const bounds = await manager.boundingBox();
  expect(bounds).not.toBeNull();
  expect(Math.abs(bounds!.x + bounds!.width / 2 - 195)).toBeLessThan(2);
  expect(Math.abs(bounds!.y + bounds!.height / 2 - 422)).toBeLessThan(2);

  await manager.getByRole('button', { name: 'Done' }).click();
  await expect(mobileList.getByText('Test Employee')).toBeVisible();
  await mobileList.getByRole('checkbox', { name: 'Select check 1001' }).check();
  await expect(workspace.getByRole('button', { name: 'Get checks ready' })).toBeEnabled();

  await page.setViewportSize({ width: 320, height: 700 });
  await workspace.getByRole('button', { name: 'Change printer' }).click();
  await expect(manager.getByRole('button', { name: 'Done' })).toBeVisible();
  const narrowBounds = await manager.boundingBox();
  expect(narrowBounds).not.toBeNull();
  expect(narrowBounds!.x).toBeGreaterThanOrEqual(0);
  expect(narrowBounds!.x + narrowBounds!.width).toBeLessThanOrEqual(320);
});

test('previously printed checks remain visible but require explicit selection for another package', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  let selectedProfileId = 8;
  await page.route('**/admin/printer_profiles', (route) => fulfillJson(route, { printer_profiles: [printerProfile, { ...printerProfile, id: 9, name: 'Office Printer' }], selections: [], active_printer_profile_id: 8 }));
  await page.route('**/admin/printer_profile_selections/bottom_check', (route) => {
    selectedProfileId = 9;
    return fulfillJson(route, { selection: { id: 9 } });
  });
  await page.route(queuePattern, (route) => fulfillJson(route, {
    ...queueResponse,
    items: [{ ...queueResponse.items[0], status: 'printed', print_count: 1, printed_at: '2026-09-22T01:05:00Z' }],
    meta: { ...queueResponse.meta, unprinted: 0, printed: 1, printer_profile: { ...queueResponse.meta.printer_profile, id: selectedProfileId } },
  }));
  await mountHarness(page);

  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  await expect(dialog.getByText('Test Employee')).toBeVisible();
  await expect(dialog.getByText('All these checks are already saved.')).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Get checks ready' })).toBeDisabled();
  await expect(dialog.getByRole('button', { name: /^Select checks not saved yet/ })).toHaveCount(0);
  // One click picks everything for another package, and the prepared-before warning stays.
  await dialog.getByRole('button', { name: 'Select this check' }).click();
  await expect(dialog.getByText('1 selected check was saved before. Review your selection before saving the checks again.')).toBeVisible();
  await expect(dialog.getByRole('checkbox', { name: 'Select check 1001' })).toBeChecked();
  await expect(dialog.getByRole('button', { name: 'Get checks ready' })).toBeEnabled();
  await dialog.getByRole('combobox', { name: 'Printer profile' }).selectOption('9');
  await expect(dialog.getByRole('combobox', { name: 'Printer profile' })).toHaveValue('9');
  await expect(dialog.getByRole('checkbox', { name: 'Select check 1001' })).toBeChecked();
  await expect(dialog.getByRole('button', { name: 'Get checks ready' })).toBeEnabled();
});

test('a saved package is complete without print confirmation and checks remain available', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, {
    ...queueResponse,
    items: [{ ...queueResponse.items[0], status: 'prepared', prepared_at: '2026-09-22T01:05:00Z' }],
    meta: { ...queueResponse.meta, unprinted: 0, prepared: 1 },
  }));
  await page.unroute('**/admin/pay_periods/703/check_print_runs');
  await page.route('**/admin/pay_periods/703/check_print_runs', (route) => fulfillJson(route, {
    check_print_runs: [{
      id: 42, pay_period_id: 703, status: 'prepared', check_stock_type: 'bottom_check',
      printer_profile_id: 8, printer_profile_name: 'Payroll Room Printer', printer_profile_lock_version: 3,
      calibration_digest: 'b'.repeat(64), starting_slot: 1, selected_count: 1,
      manifest: [{ key: 'payroll_item:901', source_type: 'payroll_item', source_id: 901, check_number: '1001', payee: 'Test Employee', amount: '100.00' }],
      filename: 'checks.pdf', sha256: 'a'.repeat(64), byte_size: 100,
      generated_at: '2026-09-22T01:00:00Z', confirmed_at: null,
      created_by_id: 1, created_by_name: 'Leon', confirmed_by_id: null, confirmed_by_name: null,
      confirmation_state: 'prepared', confirmation_issue: null,
    }],
  }));
  await page.route('**/admin/check_print_runs/42/pdf**', (route) => route.fulfill({
    status: 200, contentType: 'application/pdf', body: '%PDF-1.4\n%%EOF',
  }));
  await mountHarness(page);

  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  await expect(dialog.getByText('Saved checks #42', { exact: true })).toBeVisible();
  await expect(dialog.getByText('Test Employee')).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Confirm printed correctly' })).toHaveCount(0);
  await dialog.getByRole('button', { name: 'Get more checks ready' }).click();
  await expect(dialog.getByText('Test Employee')).toBeVisible();
  await expect(dialog.getByRole('checkbox', { name: 'Select check 1001' })).not.toBeChecked();
});

test('check printing shows a stable starting state and can close without cancelling generation', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, queueResponse));
  const generationRequest = await holdAndReject(page, '**/admin/pay_periods/703/check_print_generations', 'POST', 'Package generation failed');
  try {
    await mountHarness(page);
    const dialog = page.getByRole('dialog', { name: 'Print checks' });
    await dialog.getByRole('button', { name: 'Get checks ready' }).click();
    await generationRequest.started;
    await expect(dialog.getByRole('button', { name: 'Getting started…' })).toBeDisabled();
    await dialog.getByRole('button', { name: 'Close' }).click();
    await expect(dialog).toBeHidden();
  } finally {
    await generationRequest.cleanup();
  }
});

test('check printing reports durable background progress and allows every close path', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, queueResponse));
  const generation = {
    id: 90, pay_period_id: 703, status: 'queued', phase: 'queued', completed_items: 0, total_items: 1,
    error_code: null, error_message: null, check_print_run_id: null, created_at: new Date().toISOString(),
    started_at: null, completed_at: null, failed_at: null,
  };
  await page.route('**/admin/pay_periods/703/check_print_generations', (route) => fulfillJson(route, { check_print_generation: generation }, 202));
  await page.route('**/admin/pay_periods/703/check_print_generations/90', (route) => fulfillJson(route, { check_print_generation: { ...generation, status: 'processing', phase: 'rendering' } }));
  await mountHarness(page);
  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  await dialog.getByRole('button', { name: 'Get checks ready' }).click();
  await expect(dialog.getByText('Getting checks ready', { exact: true })).toBeVisible();
  await expect(dialog.getByText(/You can close this window while we get the checks ready/)).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(dialog).toBeHidden();
});

test('check printing blocks dismissal only while saving check-number mutations', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, queueResponse));
  await mountHarness(page);
  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  await dialog.getByRole('textbox', { name: 'Check number for Test Employee' }).fill('1002');
  const saveRequest = await holdAndReject(page, '**/admin/pay_periods/703/check_numbers', 'PATCH', 'Check number save failed');
  try {
    await dialog.getByRole('button', { name: 'Save check numbers' }).click();
    await saveRequest.started;
    await expect(dialog.getByRole('button', { name: 'Saving…' })).toBeDisabled();
    await page.keyboard.press('Escape');
    await expect(dialog).toBeVisible();
    await dialog.getByRole('button', { name: 'Close' }).click();
    await expect(dialog).toBeVisible();
    saveRequest.release();
    await expect(dialog.getByText('Check number save failed')).toBeVisible();
  } finally {
    await saveRequest.cleanup();
  }
});

test('a payment release hold is explained above the fold on desktop and phone', async ({ page }): Promise<void> => {
  const hold = 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.';
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, {
    ...queueResponse,
    items: [
      { ...queueResponse.items[0], eligible: false, disabled_reason: hold },
      { ...queueResponse.items[0], key: 'payroll_item:902', source_id: 902, check_number: '1002', payee: 'Sample Worker', amount: 250, eligible: false, disabled_reason: hold },
    ],
    meta: { ...queueResponse.meta, total: 2, eligible: 0, unprinted: 2 },
  }));
  await mountHarness(page);
  const workspace = page.getByRole('dialog', { name: 'Print checks' });

  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    await page.setViewportSize(viewport);
    const banner = workspace.getByRole('alert', { name: /Printing is paused: payment is on hold for 2 paychecks/ });
    await expect(banner).toBeVisible();
    await expect(banner).toContainText('No one can clear this hold in the app, administrators included: contact support and give them this pay run\'s pay date. Printing can resume once the hold is cleared.');
    await expect(banner).not.toContainText('Ask an administrator');
    const bounds = await banner.boundingBox();
    // The sticky footer must not cover the banner.
    const footer = await workspace.locator('#check-print-hold-footer').locator('..').boundingBox();
    expect(bounds!.y + bounds!.height).toBeLessThanOrEqual(footer!.y);
    const selectAll = workspace.getByRole('button', { name: 'Select all checks (0 of 2 can print)' });
    await expect(selectAll).toBeDisabled();
    await expect(selectAll).toHaveAccessibleDescription(/committed without a saved time record/);
    const generate = workspace.getByRole('button', { name: 'Get checks ready' });
    await expect(generate).toBeDisabled();
    await expect(generate).toHaveAccessibleDescription(/Payment is on hold, so no checks can print yet/);
    await expect(workspace.getByText('Payment is on hold, so no checks can print yet. See the note at the top.')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  }
});

test('a time-changed hold says who clears it and links to the pay run', async ({ page }): Promise<void> => {
  const hold = 'Time changed after this payroll was committed. Record an approved late-correction plan that pays the change through one later payroll before releasing payment.';
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, {
    ...queueResponse,
    items: [
      { ...queueResponse.items[0], eligible: false, disabled_reason: hold },
      { ...queueResponse.items[0], key: 'payroll_item:902', source_id: 902, check_number: '1002', payee: 'Sample Worker', amount: 250, eligible: false, disabled_reason: hold },
    ],
    meta: { ...queueResponse.meta, total: 2, eligible: 0, unprinted: 2 },
  }));
  await mountHarness(page);
  const workspace = page.getByRole('dialog', { name: 'Print checks' });

  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    await page.setViewportSize(viewport);
    const banner = workspace.getByRole('alert', { name: /Printing is paused: payment is on hold for 2 paychecks/ });
    await expect(banner).toBeVisible();
    await expect(banner).toContainText('An Organization Admin clears it by opening the pay run and recording an approved late-correction plan there');
    // This viewer can't clear the hold, so the link doesn't tell them to.
    await expect(banner.getByRole('link', { name: 'Go to the pay run', exact: true })).toHaveAttribute('href', '/pay-periods/703');
    await expect(banner.getByRole('link', { name: /clear the hold/ })).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    if (process.env.EVIDENCE_DIR) await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/held-pay-run-${viewport.width}.png`, animations: 'disabled' });
  }
});

test('a paused pay run hides the printer and numbering controls, and focus starts inside the dialog', async ({ page }): Promise<void> => {
  const hold = 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.';
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, {
    ...queueResponse,
    items: [
      { ...queueResponse.items[0], eligible: false, disabled_reason: hold },
      { ...queueResponse.items[0], key: 'payroll_item:902', source_id: 902, check_number: '1002', payee: 'Sample Worker', amount: 250, eligible: false, disabled_reason: hold },
    ],
    meta: { ...queueResponse.meta, total: 2, eligible: 0, unprinted: 2, printer_profile: null },
  }));
  await mountHarness(page);
  const workspace = page.getByRole('dialog', { name: 'Print checks' });
  await expect(workspace.getByRole('alert', { name: /Printing is paused/ })).toBeVisible();
  // Keyboard focus is inside the dialog, never left on the page behind it.
  await expect.poll(() => workspace.evaluate((element) => element.contains(document.activeElement))).toBe(true);
  expect(await page.evaluate(() => document.activeElement === document.body)).toBe(false);

  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    await page.setViewportSize(viewport);
    const printer = workspace.getByRole('region', { name: 'Printer' });
    await expect(printer).toContainText('Printing is paused, so there is no printer to choose yet. Choose one after the hold is cleared.');
    await expect(workspace.getByText('No printer chosen yet')).toHaveCount(0);
    await expect(workspace.getByText(/Choose a printer before you save the checks/)).toHaveCount(0);
    await expect(workspace.getByRole('combobox', { name: 'Printer profile' })).toHaveCount(0);
    await expect(workspace.getByText('Number checks starting from')).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    if (process.env.EVIDENCE_DIR) {
      await printer.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/paused-print-dialog-${viewport.width}.png`, animations: 'disabled' });
    }
  }
});

test('Check printing setup names the pay run tab at every size, and says a too-low number before asking', async ({ page }): Promise<void> => {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Demo Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['use_printer_profiles', 'manage_printer_profile_library', 'manage_client_check_settings'],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Sample Client Co', active: true, client_capabilities: ['manage_client_check_settings'] }], can_switch_company: false, current_company_id: 1 } });
    if (path.endsWith('/check_settings')) return route.fulfill({ json: { check_settings: {
      check_stock_type: 'bottom_check', check_offset_x: 0, check_offset_y: 0, bank_name: 'Sample Bank', bank_address: '', check_layout_config: {},
      check_memo_template: '', auto_create_fit_check: false, require_distinct_check_print_confirmer: false, next_check_number: 1044,
      active_printer_profile_id: 8, active_printer_profile_name: printerProfile.name, active_printer_profile_lock_version: 3,
      next_check_number_source: { highest_used_check_number: '1041', highest_blocked_check_number: '1043', highest_used_description: null, highest_used_link: null, last_change: null },
    } } });
    if (path.endsWith('/check_layout')) return route.fulfill({ json: { check_layout: null } });
    if (path.endsWith('/printer_profiles')) return route.fulfill({ json: { printer_profiles: [printerProfile], selections: [], active_printer_profile_id: 8 } });
    return route.fulfill({ json: {} });
  });
  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    await page.setViewportSize(viewport);
    await page.goto('/check-settings');
    const howItWorks = page.locator('#how-check-printing-works');
    await expect(howItWorks).toContainText('Open the pay run and go to its Paychecks tab.');
    await expect(howItWorks).toContainText("choose Record Issued for it on the pay run's Paychecks tab.");
    await expect(page.locator('main')).not.toContainText(/Checks tab|Checks section/);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    if (process.env.EVIDENCE_DIR) {
      await howItWorks.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/check-setup-tab-name-${viewport.width}.png`, animations: 'disabled' });
    }

    // A number at or below a used or retired one is refused before any confirmation.
    const card = page.locator('#check-numbers');
    await card.getByLabel('Next Check Number').fill('1043');
    await card.getByRole('button', { name: 'Update Next Number' }).click();
    await expect(card.getByRole('alert')).toHaveText('Next check number must be higher than the highest issued, used, or retired check number (1043). Enter 1044 or higher.');
    await expect(page.getByRole('dialog')).toHaveCount(0);
    if (process.env.EVIDENCE_DIR) {
      await card.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/check-number-too-low-${viewport.width}.png`, animations: 'disabled' });
    }
  }
});

// WCAG contrast of an element's text against its composited sRGB background (handles oklch/rgba).
async function textContrast(page: Page, selector: string): Promise<{ foreground: string; background: string; ratio: number }> {
  return page.evaluate((target) => {
    const element = document.querySelector<HTMLElement>(target)!;
    const canvas = document.createElement('canvas');
    canvas.width = 1;
    canvas.height = 1;
    const ctx = canvas.getContext('2d')!;
    const ancestors: HTMLElement[] = [];
    for (let node: HTMLElement | null = element; node; node = node.parentElement) ancestors.unshift(node);
    // Composite each ancestor's background over white so translucent tints (e.g. bg-blue-50/50) measure accurately.
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, 1, 1);
    for (const node of ancestors) {
      const bg = getComputedStyle(node).backgroundColor;
      if (bg && bg !== 'transparent' && bg !== 'rgba(0, 0, 0, 0)') {
        ctx.fillStyle = bg;
        ctx.fillRect(0, 0, 1, 1);
      }
    }
    const [bgR, bgG, bgB] = ctx.getImageData(0, 0, 1, 1).data;
    // Composite the element's text color onto the measured background in case text has alpha (e.g. text-white/80).
    ctx.fillStyle = getComputedStyle(element).color;
    ctx.fillRect(0, 0, 1, 1);
    const [fgR, fgG, fgB] = ctx.getImageData(0, 0, 1, 1).data;
    const luminance = (r: number, g: number, b: number): number => {
      const [rl, gl, bl] = [r, g, b].map((channel) => {
        const c = channel / 255;
        return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
      });
      return 0.2126 * rl + 0.7152 * gl + 0.0722 * bl;
    };
    const [light, dark] = [luminance(fgR, fgG, fgB), luminance(bgR, bgG, bgB)].sort((a, b) => b - a);
    return {
      foreground: `rgb(${fgR}, ${fgG}, ${fgB})`,
      background: `rgb(${bgR}, ${bgG}, ${bgB})`,
      ratio: (light + 0.05) / (dark + 0.05),
    };
  }, selector);
}

const preparedRun = {
  id: 42, pay_period_id: 703, status: 'prepared', check_stock_type: 'bottom_check',
  printer_profile_id: 8, printer_profile_name: 'Payroll Room Printer', printer_profile_lock_version: 3,
  calibration_digest: 'b'.repeat(64), starting_slot: 1, selected_count: 1,
  manifest: [{ key: 'payroll_item:901', source_type: 'payroll_item', source_id: 901, check_number: '1001', payee: 'Test Employee', amount: '100.00' }],
  filename: 'checks.pdf', sha256: 'a'.repeat(64), byte_size: 100,
  generated_at: '2026-09-22T01:00:00Z', confirmed_at: null,
  created_by_id: 1, created_by_name: 'Demo Admin', confirmed_by_id: null, confirmed_by_name: null,
  confirmation_state: 'prepared', confirmation_issue: null,
};

test('the Print checks header subtitle meets WCAG AA in light and dark color schemes', async ({ page }): Promise<void> => {
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, queueResponse));
  await mountHarness(page);
  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  const subtitle = dialog.getByText(/Get the selected checks ready and save them as a PDF/);
  await expect(subtitle).toBeVisible();
  await subtitle.evaluate((element) => element.setAttribute('data-contrast-probe', ''));

  for (const colorScheme of ['light', 'dark'] as const) {
    await page.emulateMedia({ colorScheme });
    for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
      await page.setViewportSize(viewport);
      const { ratio } = await textContrast(page, '[data-contrast-probe]');
      expect(ratio).toBeGreaterThanOrEqual(4.5);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    }
  }
  await page.setViewportSize({ width: 1280, height: 800 });
  await expect(dialog.getByText('Bottom-of-page check paper')).toBeVisible();
  await expect(dialog.getByRole('textbox', { name: 'Number checks starting from' })).toHaveAttribute('placeholder', 'e.g. 1041');
});

test('a new package explains earlier ones, offers one Select all, and confirms saved check numbers', async ({ page }): Promise<void> => {
  const preparedItem = { ...queueResponse.items[0], status: 'prepared', prepared_at: '2026-09-22T01:05:00Z' };
  const prepared = {
    ...queueResponse,
    items: [preparedItem, { ...preparedItem, key: 'payroll_item:902', source_id: 902, check_number: '1002', payee: 'Sample Worker', amount: 250 }],
    meta: { ...queueResponse.meta, total: 2, eligible: 2, unprinted: 0, prepared: 2 },
  };
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, prepared));
  await page.unroute('**/admin/pay_periods/703/check_print_runs');
  await page.route('**/admin/pay_periods/703/check_print_runs', (route) => fulfillJson(route, { check_print_runs: [preparedRun] }));
  await page.route('**/admin/check_print_runs/42/pdf**', (route) => route.fulfill({ status: 200, contentType: 'application/pdf', body: '%PDF-1.4\n%%EOF' }));
  await page.route('**/admin/pay_periods/703/check_numbers', (route) => fulfillJson(route, {
    updated_count: 1,
    check_print_queue: { ...prepared, items: [{ ...prepared.items[0], check_number: '1041' }, prepared.items[1]] },
  }));
  await mountHarness(page);

  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  await expect(dialog.getByText('Saved checks', { exact: true })).toBeVisible();
  await expect(dialog.getByText(/Saving another file does not automatically mark an earlier one Outdated/)).toHaveCount(1);
  await dialog.getByRole('button', { name: 'Get more checks ready' }).click();
  await expect(dialog.getByText('All these checks are already saved.')).toBeVisible();
  await expect(dialog.getByText(/Saving another file does not automatically mark an earlier one Outdated/)).toHaveCount(2);
  await expect(dialog.getByRole('button', { name: /^Select all/ })).toHaveCount(1);
  await expect(dialog.getByRole('button', { name: 'Select all 2 checks' })).toBeVisible();

  await dialog.getByRole('textbox', { name: 'Check number for Test Employee' }).fill('1041');
  await dialog.getByRole('button', { name: 'Save check numbers' }).click();
  await expect(dialog.getByRole('status').filter({ hasText: 'Saved check numbers.' })).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Save check numbers' })).toHaveCount(0);
});

test('Check printing setup offers a way back to the pay period and labels printer notes', async ({ page }): Promise<void> => {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Demo Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['use_printer_profiles', 'manage_printer_profile_library', 'manage_client_check_settings'],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Sample Client Co', active: true, client_capabilities: ['manage_client_check_settings'] }], can_switch_company: false, current_company_id: 1 } });
    if (path.endsWith('/check_settings')) return route.fulfill({ json: { check_settings: {
      check_stock_type: 'bottom_check', check_offset_x: 0.125, check_offset_y: -0.05, bank_name: 'Sample Bank', bank_address: '', check_layout_config: {},
      check_memo_template: '', auto_create_fit_check: false, require_distinct_check_print_confirmer: false, next_check_number: 1041,
      active_printer_profile_id: 8, active_printer_profile_name: printerProfile.name, active_printer_profile_lock_version: 3,
    } } });
    if (path.endsWith('/check_layout')) return route.fulfill({ json: { check_layout: null } });
    if (path.endsWith('/printer_profiles')) return route.fulfill({ json: { printer_profiles: [{ ...printerProfile, description: 'Load paper face down, logo first' }], selections: [], active_printer_profile_id: 8 } });
    return route.fulfill({ json: {} });
  });

  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    await page.setViewportSize(viewport);
    await page.goto(`/check-settings?return_to=${encodeURIComponent('/companies/1/pay-runs/703?tab=checks')}`);
    const back = page.getByRole('link', { name: 'Back to pay period' });
    await expect(back).toBeVisible();
    await expect(back).toHaveAttribute('href', '/companies/1/pay-runs/703?tab=checks');
    await expect(page.getByText('Note: Load paper face down, logo first')).toBeVisible();
    const stockLine = page.getByText(/Stock: Bottom-of-page check/);
    await expect(stockLine).toBeVisible();
    await stockLine.evaluate((element) => element.setAttribute('data-stock-contrast-probe', ''));
    const { ratio: stockContrast } = await textContrast(page, '[data-stock-contrast-probe]');
    expect(stockContrast).toBeGreaterThanOrEqual(4.5);
    if (viewport.width === 390) await expect(page.getByTestId('phone-header-scope')).toHaveText('Your printerCheck printing setup');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  }

  for (const rejectedReturn of ['//evil.example/phish', '/check-settings', '/check-settings?company_id=1']) {
    await page.goto(`/check-settings?return_to=${encodeURIComponent(rejectedReturn)}`);
    await expect(page.getByText('Note: Load paper face down, logo first')).toBeVisible();
    await expect(page.getByRole('link', { name: 'Back to pay period' })).toHaveCount(0);
  }
});

test('saving a check number past the next check number asks first, inside Print checks, on desktop and phone', async ({ page }): Promise<void> => {
  // A check numbered 1040 typed as 5004 by mistake: the counter would jump from 1041 to 5005.
  const counterQueue = { ...queueResponse, items: [{ ...queueResponse.items[0], check_number: '1040' }], meta: { ...queueResponse.meta, next_check_number: 1041 } };
  const saves: Array<Record<string, unknown>> = [];
  await routeWorkspace(page);
  await page.route(queuePattern, (route) => fulfillJson(route, counterQueue));
  await page.route('**/admin/pay_periods/703/check_numbers', (route) => {
    const body = route.request().postDataJSON() as Record<string, unknown>;
    saves.push(body);
    return fulfillJson(route, {
      updated_count: 1,
      check_print_queue: { ...counterQueue, items: [{ ...counterQueue.items[0], check_number: '5004' }], meta: { ...counterQueue.meta, next_check_number: 5005 } },
    });
  });

  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    saves.length = 0;
    await page.setViewportSize(viewport);
    await mountHarness(page);
    const dialog = page.getByRole('dialog', { name: 'Print checks' });
    await dialog.getByRole('textbox', { name: 'Check number for Test Employee' }).first().fill('5004');
    await dialog.getByRole('button', { name: 'Save check numbers' }).click();

    const headline = dialog.getByText('Next check number will change from 1041 to 5005.');
    await expect(headline).toBeVisible();
    // Focus lands on Cancel, and Tab moves straight on to Confirm inside the dialog.
    await expect(dialog.getByRole('button', { name: 'Cancel — review numbers' })).toBeFocused();
    await page.keyboard.press('Tab');
    await expect(dialog.getByRole('button', { name: 'Confirm and save check numbers' })).toBeFocused();
    await expect(dialog.getByText(/Future pay periods will start at check 5005 instead of 1041\./)).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    const prompt = dialog.getByRole('group', { name: 'Next check number will change from 1041 to 5005.' });
    expect(await prompt.evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(true);

    await dialog.getByRole('button', { name: 'Cancel — review numbers' }).click();
    await expect(headline).toHaveCount(0);
    await expect(dialog.getByRole('button', { name: 'Save check numbers' })).toBeFocused();
    expect(saves).toHaveLength(0);
    await expect(dialog.getByRole('textbox', { name: 'Check number for Test Employee' }).first()).toHaveValue('5004');

    await dialog.getByRole('button', { name: 'Save check numbers' }).click();
    await dialog.getByRole('button', { name: 'Confirm and save check numbers' }).click();
    await expect(dialog.getByRole('status').filter({ hasText: 'The next check number is now 5005.' })).toBeVisible();
    expect(saves).toEqual([expect.objectContaining({
      confirm_next_check_number_advance: true, expected_next_check_number: 1041, confirmed_next_check_number: 5005,
    })]);
  }
});

test('Check printing setup sets the next check number back down, on desktop and phone', async ({ page }): Promise<void> => {
  let nextNumber = 5005;
  const checkSettings = () => ({
    check_stock_type: 'bottom_check', check_offset_x: 0.125, check_offset_y: -0.05, bank_name: 'Sample Bank', bank_address: '', check_layout_config: {},
    check_memo_template: '', auto_create_fit_check: false, require_distinct_check_print_confirmer: false, next_check_number: nextNumber,
    active_printer_profile_id: 8, active_printer_profile_name: printerProfile.name, active_printer_profile_lock_version: 3,
  });
  const requests: Array<{ next_check_number: number; expected_next_check_number?: number }> = [];
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Demo Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['use_printer_profiles', 'manage_printer_profile_library', 'manage_client_check_settings'],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Sample Client Co', active: true, client_capabilities: ['manage_client_check_settings'] }], can_switch_company: false, current_company_id: 1 } });
    if (path.endsWith('/companies/next_check_number') && route.request().method() === 'PATCH') {
      const body = route.request().postDataJSON() as { next_check_number: number; expected_next_check_number?: number };
      const requested = Number(body.next_check_number);
      requests.push(body);
      const before = nextNumber;
      nextNumber = requested;
      return route.fulfill({ json: { check_settings: checkSettings(), next_check_number_before: before, next_check_number_after: requested } });
    }
    if (path.endsWith('/check_settings')) return route.fulfill({ json: { check_settings: checkSettings() } });
    if (path.endsWith('/check_layout')) return route.fulfill({ json: { check_layout: null } });
    if (path.endsWith('/printer_profiles')) return route.fulfill({ json: { printer_profiles: [printerProfile], selections: [], active_printer_profile_id: 8 } });
    return route.fulfill({ json: {} });
  });
  // The change is confirmed in the app's own dialog, never a browser one.
  const browserDialogs: string[] = [];
  page.on('dialog', (dialog) => { browserDialogs.push(dialog.message()); void dialog.dismiss(); });

  for (const viewport of [{ width: 1280, height: 800 }, { width: 390, height: 844 }]) {
    nextNumber = 5005;
    await page.setViewportSize(viewport);
    await page.goto('/check-settings');
    const card = page.locator('#check-numbers');
    await expect(card.getByText(/set it back down if it was moved too far by mistake/)).toBeVisible();
    const field = card.getByLabel('Next Check Number');
    await expect(field).toHaveValue('5005');
    // A decimal is refused as typed, never rounded.
    await field.fill('1041.5');
    await card.getByRole('button', { name: 'Update Next Number' }).click();
    await expect(card.getByRole('alert')).toHaveText('Use a whole number for the next check number, like 1041, with no decimals.');
    await expect(field).toHaveValue('1041.5');
    await expect(page.getByRole('dialog')).toHaveCount(0);

    await field.fill('1041');
    await card.getByRole('button', { name: 'Update Next Number' }).click();
    const confirm = page.getByRole('dialog', { name: 'Change the next check number?' });
    await expect(confirm).toContainText('Set the next check number back down from 5005 to 1041? Future checks will start at 1041.');
    await confirm.getByRole('button', { name: 'Set to 1041' }).click();
    await expect(confirm).toHaveCount(0);

    await expect(card.getByRole('status')).toHaveText('Next check number changed from 5005 to 1041.');
    await expect(card.getByText('Current next number:')).toContainText('1041');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  }
  expect(browserDialogs).toEqual([]);
  expect(requests).toEqual([
    { next_check_number: 1041, expected_next_check_number: 5005 },
    { next_check_number: 1041, expected_next_check_number: 5005 },
  ]);
});

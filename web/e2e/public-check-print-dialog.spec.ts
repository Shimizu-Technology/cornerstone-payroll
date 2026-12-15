import { expect, test, type Page, type Route } from '@playwright/test';

const harnessModule = '/e2e/fixtures/check-print-dialog-harness.tsx';
const queuePattern = '**/admin/pay_periods/703/check_print_queue';

const queueResponse = {
  items: [{ key: 'payroll_item:901', source_type: 'payroll_item', source_id: 901, check_number: '1001', payee: 'Test Employee', amount: 100, kind: 'employee', kind_label: 'Employee', status: 'unprinted', print_count: 0, printed_at: null, prepared_at: null, eligible: true, disabled_reason: null }],
  meta: {
    total: 1, eligible: 1, unprinted: 1, prepared: 0, printed: 0, voided: 0, check_stock_type: 'bottom_check', slot_count: 1,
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
  await expect(manager.getByRole('link', { name: /Add or adjust a printer on the Check printing setup page/ })).toHaveAttribute('href', '/check-settings');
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
  const mobileList = workspace.getByLabel('Checks available for this package');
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
  await expect(workspace.getByRole('button', { name: 'Generate and save package' })).toBeEnabled();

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
  await expect(dialog.getByText('Every check here is already in a saved package.')).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Generate and save package' })).toBeDisabled();
  await expect(dialog.getByRole('button', { name: /^Select not prepared/ })).toHaveCount(0);
  // One click picks everything for another package, and the prepared-before warning stays.
  await dialog.getByRole('button', { name: 'Select this check' }).click();
  await expect(dialog.getByText('1 selected check was prepared before. Review the selection before generating another package.')).toBeVisible();
  await expect(dialog.getByRole('checkbox', { name: 'Select check 1001' })).toBeChecked();
  await expect(dialog.getByRole('button', { name: 'Generate and save package' })).toBeEnabled();
  await dialog.getByRole('combobox', { name: 'Printer profile' }).selectOption('9');
  await expect(dialog.getByRole('combobox', { name: 'Printer profile' })).toHaveValue('9');
  await expect(dialog.getByRole('checkbox', { name: 'Select check 1001' })).toBeChecked();
  await expect(dialog.getByRole('button', { name: 'Generate and save package' })).toBeEnabled();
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
  await expect(dialog.getByText('Package #42', { exact: true })).toBeVisible();
  await expect(dialog.getByText('Test Employee')).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Confirm printed correctly' })).toHaveCount(0);
  await dialog.getByRole('button', { name: 'Create another package' }).click();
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
    await dialog.getByRole('button', { name: 'Generate and save package' }).click();
    await generationRequest.started;
    await expect(dialog.getByRole('button', { name: 'Starting generation…' })).toBeDisabled();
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
  await dialog.getByRole('button', { name: 'Generate and save package' }).click();
  await expect(dialog.getByText('Generating and saving package')).toBeVisible();
  await expect(dialog.getByText(/Safe to close/)).toBeVisible();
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
    await expect(banner).toContainText('Ask an administrator to review those hours. Printing can resume once the hold is cleared.');
    const bounds = await banner.boundingBox();
    // The sticky footer must not cover the banner.
    const footer = await workspace.locator('#check-print-hold-footer').locator('..').boundingBox();
    expect(bounds!.y + bounds!.height).toBeLessThanOrEqual(footer!.y);
    const selectAll = workspace.getByRole('button', { name: 'Select all checks (0 of 2 can print)' });
    await expect(selectAll).toBeDisabled();
    await expect(selectAll).toHaveAccessibleDescription(/committed without a saved time record/);
    const generate = workspace.getByRole('button', { name: 'Generate and save package' });
    await expect(generate).toBeDisabled();
    await expect(generate).toHaveAccessibleDescription(/Payment is on hold, so no checks can print yet/);
    await expect(workspace.getByText('Payment is on hold, so no checks can print yet. See the note at the top.')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  }
});

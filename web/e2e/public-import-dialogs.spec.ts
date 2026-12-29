import { expect, test, type Page, type Route } from '@playwright/test';

const harnessModule = '/e2e/fixtures/import-dialog-harness.tsx';

interface HeldRejection {
  started: Promise<void>;
  release: () => void;
  cleanup: () => Promise<void>;
}

async function mountHarness(page: Page, exportName: string): Promise<void> {
  await page.route('**/admin/pay_periods/*/payroll_intake_imports', async (route): Promise<void> => {
    if (route.request().method() !== 'GET') {
      await route.continue();
      return;
    }

    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      body: JSON.stringify({ imports: [], disposition_targets: [] }),
    });
  });
  await page.goto('/');
  await page.addScriptTag({
    type: 'module',
    content: `import { ${exportName} } from '${harnessModule}'; ${exportName}();`,
  });
}

async function holdAndRejectPost(page: Page, pattern: string, error: string): Promise<HeldRejection> {
  let signalStarted!: () => void;
  let releaseRequest!: () => void;
  const started = new Promise<void>((resolve) => { signalStarted = resolve; });
  const released = new Promise<void>((resolve) => { releaseRequest = resolve; });
  const handler = async (route: Route): Promise<void> => {
    if (route.request().method() !== 'POST') {
      await route.continue();
      return;
    }

    signalStarted();
    await released;
    await route.fulfill({
      status: 422,
      contentType: 'application/json',
      body: JSON.stringify({ error }),
    });
  };
  await page.route(pattern, handler);

  return {
    started,
    release: releaseRequest,
    cleanup: async (): Promise<void> => {
      releaseRequest();
      await page.unroute(pattern, handler);
    },
  };
}

async function expectBusyDialogCannotDismiss(page: Page, dialogName: RegExp | string): Promise<void> {
  const dialog = page.getByRole('dialog', { name: dialogName });
  await page.keyboard.press('Escape');
  await expect(dialog).toBeVisible();
  await page.mouse.click(8, 8);
  await expect(dialog).toBeVisible();
}

function intakeImport(row: Record<string, unknown>): Record<string, unknown> {
  return {
    id: 901,
    company_id: 1,
    pay_period_id: 702,
    source_type: 'spike_email',
    source_label: 'Regression fixture',
    status: 'previewed',
    import_hash: 'dialog-regression',
    parser_version: 'test-v1',
    package_id: '11111111-2222-4333-8444-555555555555',
    package_revision: 1,
    package_schema_version: 'payroll-intake/v1',
    current: true,
    warnings: [],
    totals: {},
    created_at: '2026-09-07T00:00:00Z',
    documents: [],
    rows: [row],
  };
}

const matchedIntakeRow = {
  id: 902,
  position: 1,
  status: 'ready',
  excluded: false,
  row_kind: 'matched',
  disposition: 'pending',
  disposition_reason: null,
  target_pay_period_id: null,
  source_employee_name: 'Existing Employee',
  employee_id: 801,
  employee_name: 'Existing Employee',
  match_method: 'exact',
  match_confidence: 1,
  confidence: 1,
  week1_hours: 40,
  week2_hours: 40,
  extracted_total_hours: 80,
  regular_hours: 80,
  overtime_hours: 0,
  week1_tips: 0,
  week2_tips: 0,
  reported_tips: 0,
  tips_paid_out: 0,
  loan_deduction: 0,
  warnings: [],
  errors: [],
};

const unmatchedIntakeRow = {
  ...matchedIntakeRow,
  id: 903,
  status: 'needs_review',
  row_kind: 'unmatched_revel',
  source_employee_name: 'New Person',
  employee_id: null,
  employee_name: null,
  match_method: null,
  match_confidence: null,
  errors: [{ code: 'unmatched_employee', message: 'Select or create an employee.', severity: 'error' }],
};

test('ImportModal blocks dismissal while parsing and applying, then recovers after failures', async ({ page }, testInfo): Promise<void> => {
  await mountHarness(page, 'mountImportModalHarness');
  const dialogName = 'Import Payroll Data';
  const dialog = page.getByRole('dialog', { name: dialogName });
  await expect(dialog).toBeVisible();
  await page.route('**/admin/pay_periods/701/supplemental_template', async (route): Promise<void> => {
    await route.fulfill({
      status: 200,
      contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      body: Buffer.from('PK-generated-workbook'),
    });
  });
  const templateDownload = page.waitForEvent('download');
  await dialog.getByRole('button', { name: 'Download workbook' }).click();
  expect((await templateDownload).suggestedFilename()).toBe('Cornerstone-payroll-changes.xlsx');
  const pdfInput = dialog.locator('input[type="file"]').first();
  await pdfInput.setInputFiles({ name: 'hours.pdf', mimeType: 'application/pdf', buffer: Buffer.from('fixture') });

  const previewFailure = await holdAndRejectPost(page, '**/admin/pay_periods/701/preview_import', 'Preview parsing failed');
  try {
    await dialog.getByRole('button', { name: 'Preview Import' }).click();
    await previewFailure.started;
    await expect(dialog.getByRole('button', { name: 'Cancel' })).toBeDisabled();
    await expectBusyDialogCannotDismiss(page, dialogName);
    previewFailure.release();
    await expect(dialog.getByText('Preview parsing failed')).toBeVisible();
  } finally {
    await previewFailure.cleanup();
  }
  await page.keyboard.press('Escape');
  await expect(dialog).not.toBeVisible();

  await page.getByRole('button', { name: 'Open payroll import' }).click();
  await pdfInput.setInputFiles({ name: 'hours.pdf', mimeType: 'application/pdf', buffer: Buffer.from('fixture') });
  await page.route('**/admin/pay_periods/701/preview_import', async (route): Promise<void> => {
    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      body: JSON.stringify({
        import_id: 904,
        source_package: { id: 905, package_id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', package_revision: 1, package_schema_version: '1.0', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [] },
        preview: {
          matched: [{
            source_row_id: 906,
            employee_id: 801,
            employee_name: 'Existing Employee',
            employment_type: 'hourly',
            pay_rate: 12,
            confidence: 1,
            matched_name: 'Existing Employee',
            regular_hours: 80,
            overtime_hours: 0,
            total_hours: 80,
            pdf_employee_name: 'Existing Employee',
            total_tips: 0,
            tip_pool: null,
            loan_deduction: 0,
          }],
          unmatched_pdf_names: [],
          unmatched_excel_names: [],
          duplicate_employee_matches: [],
          low_confidence_matches: [],
          pdf_count: 1,
          excel_count: 0,
          matched_count: 1,
          can_apply: true,
          tips_paid_out_from_tips: false,
          source_rows: [{
            id: 906,
            position: 1,
            source_employee_name: 'Existing Employee',
            employee_id: 801,
            employee_name: 'Existing Employee',
            row_kind: 'matched',
            disposition: 'pending',
            disposition_reason: null,
            target_pay_period_id: null,
            errors: [],
            warnings: [],
          }],
        },
      }),
    });
  });
  await dialog.getByRole('button', { name: 'Preview Import' }).click();
  await expect(dialog.getByText('1 source retained and verified')).toBeVisible();
  await expect(dialog.getByRole('button', { name: /Apply Import/ })).toBeEnabled();

  const applyFailure = await holdAndRejectPost(page, '**/admin/pay_periods/701/apply_import', 'Import apply failed');
  try {
    await dialog.getByRole('button', { name: /Apply Import/ }).click();
    await applyFailure.started;
    const applying = dialog.getByRole('button', { name: 'Applying import…' });
    await expect(applying).toBeDisabled();
    await expect(applying).toHaveAttribute('aria-busy', 'true');
    const reducedMotion = await page.evaluate(() => matchMedia('(prefers-reduced-motion: reduce)').matches);
    await expect(applying.locator('svg')).toHaveCSS('animation-name', reducedMotion ? 'none' : 'spin');
    await expect(dialog.getByRole('status').filter({ hasText: 'Importing payroll data and calculating taxes…' })).toBeVisible();
    await dialog.screenshot({ path: testInfo.outputPath('applying-import.png') });
    await expectBusyDialogCannotDismiss(page, dialogName);
    applyFailure.release();
    await expect(dialog.getByText('Import apply failed')).toBeVisible();
  } finally {
    await applyFailure.cleanup();
  }
  await page.keyboard.press('Escape');
  await expect(dialog).not.toBeVisible();
});

test('PayrollIntakeImportModal guards preview, apply, and nested employee creation', async ({ page }): Promise<void> => {
  await mountHarness(page, 'mountPayrollIntakeModalHarness');
  const dialogName = 'Spike Payroll Intake';
  const dialog = page.getByRole('dialog', { name: dialogName });
  const sourceInput = dialog.getByRole('textbox', { name: 'Paste email body or copied table' });
  await sourceInput.fill('Existing Employee 40 40');

  const previewFailure = await holdAndRejectPost(page, '**/payroll_intake_imports/preview', 'Intake preview failed');
  try {
    await dialog.getByRole('button', { name: 'Preview Intake' }).click();
    await previewFailure.started;
    await expect(dialog.getByRole('button', { name: 'Cancel' })).toBeDisabled();
    await expectBusyDialogCannotDismiss(page, dialogName);
    previewFailure.release();
    await expect(dialog.getByText('Intake preview failed')).toBeVisible();
  } finally {
    await previewFailure.cleanup();
  }
  await page.keyboard.press('Escape');
  await expect(dialog).not.toBeVisible();

  let previewRow: Record<string, unknown> = matchedIntakeRow;
  await page.route('**/payroll_intake_imports/preview', async (route): Promise<void> => {
    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      body: JSON.stringify({ import: intakeImport(previewRow), duplicate: false }),
    });
  });
  await page.getByRole('button', { name: 'Open payroll intake' }).click();
  await sourceInput.fill('Existing Employee 40 40');
  await dialog.getByRole('button', { name: 'Preview Intake' }).click();
  await expect(dialog.getByRole('button', { name: 'Apply Reviewed Rows' })).toBeEnabled();

  const applyFailure = await holdAndRejectPost(page, '**/payroll_intake_imports/901/apply', 'Intake apply failed');
  try {
    await dialog.getByRole('button', { name: 'Apply Reviewed Rows' }).click();
    await applyFailure.started;
    await expect(dialog.getByText('Applying reviewed payroll intake...')).toBeVisible();
    await expectBusyDialogCannotDismiss(page, dialogName);
    applyFailure.release();
    await expect(dialog.getByText('Intake apply failed')).toBeVisible();
  } finally {
    await applyFailure.cleanup();
  }
  await page.keyboard.press('Escape');
  await expect(dialog).not.toBeVisible();

  previewRow = unmatchedIntakeRow;
  await page.getByRole('button', { name: 'Open payroll intake' }).click();
  await sourceInput.fill('New Person 40 40');
  await dialog.getByRole('button', { name: 'Preview Intake' }).click();
  await dialog.getByRole('combobox', { name: 'Outcome for New Person' }).selectOption('included');
  await dialog.getByRole('button', { name: 'New' }).click();
  const createDialog = page.getByRole('dialog', { name: 'Create employee' });
  await createDialog.getByLabel('Rate').fill('12.50');

  const createFailure = await holdAndRejectPost(page, '**/admin/employees*', 'Employee create failed');
  try {
    await createDialog.getByRole('button', { name: 'Create and map employee' }).click();
    await createFailure.started;
    await expect(createDialog.getByRole('button', { name: 'Cancel' })).toBeDisabled();
    await expectBusyDialogCannotDismiss(page, 'Create employee');
    createFailure.release();
    await expect(createDialog.getByText('Employee create failed')).toBeVisible();
  } finally {
    await createFailure.cleanup();
  }
  await createDialog.getByRole('button', { name: 'Add rate' }).click();
  await createDialog.locator('input[type="number"]').nth(1).fill('18');
  await createDialog.getByRole('radio', { name: 'Primary' }).nth(1).check();
  let wageWrites = 0;
  await page.route('**/admin/employee_wage_rates**', async (route) => {
    wageWrites += 1;
    await route.fulfill({ status: 409, json: { error: 'Unexpected separate wage-rate request' } });
  });
  await page.route('**/admin/employees', async (route) => {
    const { employee } = route.request().postDataJSON();
    expect(employee.pay_rate).toBe(18);
    expect(employee.wage_rates).toEqual([
      expect.objectContaining({ rate: 12.5, is_primary: false, active: true }),
      expect.objectContaining({ rate: 18, is_primary: true, active: true }),
    ]);
    await route.fulfill({ status: 201, json: { data: {
      ...employee, id: 802, full_name: 'New Person',
      wage_rates: employee.wage_rates.map((rate: object, index: number) => ({ ...rate, id: index + 1 })),
    } } });
  });
  await createDialog.getByRole('button', { name: 'Create and map employee' }).click();
  await expect(createDialog).not.toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Apply Reviewed Rows' })).toBeEnabled();
  expect(wageWrites).toBe(0);
});

test('MoSa import takes missing period pay in the review and requires review before replacing saved hours', async ({ page }): Promise<void> => {
  let periodPayEntered = false;
  const previewChunkRequests: string[] = [];
  await page.route(/\/src\/components\/documents\/PdfPreview\.tsx(?:\?|$)/, route => {
    previewChunkRequests.push(route.request().url());
    if (previewChunkRequests.length === 1) return route.abort();
    return route.fulfill({ contentType: 'text/javascript', body: 'export const PdfDocumentView = () => "Synthetic PDF preview";' });
  });
  await page.route('**/payroll_intake_imports/905/documents/907/preview', route =>
    route.fulfill({ contentType: 'application/pdf', body: '%PDF-1.4 synthetic fixture' }),
  );
  const previewBody = (): string => JSON.stringify({
      import_id: 904,
      source_package: { id: 905, package_id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', package_revision: 1, package_schema_version: '1.0', current: true, verified_source_count: 2, source_count: 2, disposition_targets: [],
        documents: [{ id: 907, source_role: 'revel_hours', filename: 'hours.pdf', content_type: 'application/pdf', byte_size: 26 }] },
      preview: {
        matched: [{ source_row_id: 906, employee_id: 801, employee_name: 'Variable Salary', employment_type: 'salary', pay_rate: 200000,
          confidence: 1, matched_name: 'Variable Salary', regular_hours: 0, overtime_hours: 0, total_hours: 0,
          pdf_employee_name: 'Variable Salary', total_tips: 0, tip_pool: null, loan_deduction: 0,
          period_pay_required: true, period_pay_missing: !periodPayEntered,
          current_period_pay: periodPayEntered ? '9000.0' : '0.0', overwrite_required: periodPayEntered }],
        unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [],
        pdf_count: 1, excel_count: 0, matched_count: 1, can_apply: true, tips_paid_out_from_tips: false,
        source_rows: [{ id: 906, position: 1, source_employee_name: 'Variable Salary', employee_id: 801,
          employee_name: 'Variable Salary', row_kind: 'matched', disposition: 'pending', disposition_reason: null,
          target_pay_period_id: null, errors: [], warnings: [] }],
      },
    });
  await page.route('**/admin/pay_periods/701/preview_import', async (route): Promise<void> => {
    await route.fulfill({ status: 200, contentType: 'application/json', body: previewBody() });
  });
  await page.route('**/admin/pay_periods/701/current_import', async (route): Promise<void> => {
    await route.fulfill({ status: 200, contentType: 'application/json', body: previewBody() });
  });
  let savedPay: unknown = null;
  await page.route('**/admin/pay_periods/701/payroll_items', async (route): Promise<void> => {
    if (route.request().method() === 'POST') {
      savedPay = route.request().postDataJSON();
      periodPayEntered = true;
      await route.fulfill({ status: 201, contentType: 'application/json', body: JSON.stringify({ payroll_item: { id: 990, employee_id: 801 } }) });
      return;
    }
    await route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify({ payroll_items: [] }) });
  });
  await mountHarness(page, 'mountImportModalHarness');
  const dialog = page.getByRole('dialog', { name: 'Import Payroll Data' });
  await dialog.locator('input[type="file"]').first().setInputFiles({ name: 'hours.pdf', mimeType: 'application/pdf', buffer: Buffer.from('fixture') });
  await dialog.getByRole('button', { name: 'Preview Import' }).click();
  await expect(dialog.getByText('Period pay is required for Variable Salary', { exact: false })).toBeVisible();
  await expect(dialog.getByText('Missing period pay', { exact: true }).filter({ visible: true })).toBeVisible();
  await expect(dialog.getByRole('button', { name: /Apply Import/ })).toBeDisabled();

  const openSources = dialog.getByRole('button', { name: /Show source files/ });
  if (await openSources.isVisible()) await openSources.click();
  await expect(dialog.getByText('The PDF preview could not load.')).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'Download PDF', exact: true })).toBeVisible();
  await dialog.getByRole('button', { name: 'Retry preview' }).click();
  await expect(dialog.getByText('Synthetic PDF preview')).toBeVisible();
  expect(previewChunkRequests).toHaveLength(2);
  expect(new URL(previewChunkRequests[1]).searchParams.has('previewRetry')).toBe(true);

  await dialog.getByLabel('Pay for Variable Salary this period').fill('9000');
  await dialog.getByRole('button', { name: 'Save pay for Variable Salary' }).click();
  await expect(dialog.getByText('$9,000.00', { exact: true }).filter({ visible: true })).toBeVisible();
  expect(savedPay).toMatchObject({ employee_id: 801, payroll_item: { salary_override: 9000 } });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole('button', { name: /Apply Import/ })).toBeDisabled();
  await dialog.getByRole('checkbox', { name: /Replace existing hours/ }).check();
  await expect(dialog.getByRole('button', { name: /Apply Import/ })).toBeEnabled();
  const failure = await holdAndRejectPost(page, '**/admin/pay_periods/701/apply_import', 'Reviewed request received');
  try {
    const requestPromise = page.waitForRequest((request) => request.url().endsWith('/apply_import'));
    await dialog.getByRole('button', { name: /Apply Import/ }).click();
    expect((await requestPromise).postDataJSON()).toMatchObject({ import_id: 904, force_overwrite: true, overwrite_employee_ids: [801] });
    failure.release();
    await expect(dialog.getByText('Reviewed request received')).toBeVisible();
  } finally {
    await failure.cleanup();
  }
});

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`MoSa names the person losing earlier hours after a partial decline at ${viewport.width}px`, async ({ page }, testInfo) => {
    await page.setViewportSize(viewport);
    const person = 'Quinn Example';
    await page.route('**/admin/pay_periods/701/preview_import', route => route.fulfill({ json: {
      import_id: 904,
      source_package: { id: 905, package_id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', package_revision: 2,
        package_schema_version: '1.0', current: true, verified_source_count: 2, source_count: 2, disposition_targets: [] },
      preview: {
        matched: [{ source_row_id: 906, employee_id: 801, employee_name: person, employment_type: 'hourly',
          pay_rate: 35, confidence: 1, matched_name: person, regular_hours: 0, overtime_hours: 0, total_hours: 0,
          pdf_employee_name: null, total_tips: 80, tip_pool: null, loan_deduction: 25 }],
        unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [],
        pdf_count: 1, excel_count: 1, matched_count: 1, can_apply: true, tips_paid_out_from_tips: false,
        source_rows: [{ id: 906, position: 1, source_employee_name: person, employee_name: person, employee_id: 801,
          row_kind: 'matched', disposition: 'pending', errors: [], warnings: [] }],
      },
      client_change_prefill: {
        submission_id: 20, revision: 2,
        earlier_extra_hours: [{ employee_id: 801, employee_name: person, hours: '68', keep_counts: [2] }],
        rows: [30, 40].map((hours, change_index) => ({
          change_index, kind: 'extra_hours', employee_id: 801, employee_name: person, in_files: true,
          employee_wage_rate_id: 1 + change_index, wage_rate_label: change_index === 0 ? 'Maintenance' : 'Service',
          wage_rate: '35', hours: String(hours), regular_hours: String(hours), overtime_hours: '0', extra_hours_mode: 'split',
        })),
      },
    } }));
    await mountHarness(page, 'mountImportModalHarness');
    const dialog = page.getByRole('dialog', { name: 'Import Payroll Data' });
    await dialog.locator('input[type="file"]').first().setInputFiles({ name: 'demo-hours.pdf', mimeType: 'application/pdf', buffer: Buffer.from('fixture') });
    await dialog.getByRole('button', { name: 'Preview Import' }).click();

    const confirmed = dialog.getByRole('checkbox', { name: /I checked the owner pay and extra hours/ });
    const decline = dialog.getByRole('checkbox', { name: `Don’t apply this change for ${person}` }).last();
    const removal = dialog.getByText(`${person}: remove the 68 extra hours previously sent for this payroll.`);
    const apply = dialog.getByRole('button', { name: /Apply Import/ });
    await expect(removal).toHaveCount(0);
    await confirmed.check();
    await decline.check();
    await dialog.getByLabel(`Reason for declining ${person}`).fill('Use the maintenance hours only');
    await dialog.getByRole('heading', { name: /From the client’s changes/ }).evaluate(heading => heading.scrollIntoView({ block: 'start' }));
    await page.screenshot({ path: testInfo.outputPath(`partial-decline-${viewport.width}.png`), animations: 'disabled' });
    await expect(removal).toBeVisible();
    await expect(confirmed).not.toBeChecked();
    await expect(apply).toBeDisabled();
    await decline.uncheck();
    await expect(removal).toHaveCount(0);
    await expect(confirmed).not.toBeChecked();
    await decline.check();
    await expect(removal).toBeVisible();

    await confirmed.focus();
    await confirmed.press('Space');
    await expect(apply).toBeEnabled();
    const layout = await apply.evaluate(button => ({
      overflow: document.documentElement.scrollWidth - window.innerWidth,
      applyTop: button.getBoundingClientRect().top,
      height: window.innerHeight,
    }));
    expect(layout.overflow).toBe(0);
    expect(layout.applyTop).toBeLessThan(layout.height);
    await testInfo.attach('import-review-layout', { body: JSON.stringify(layout), contentType: 'application/json' });

    await page.route('**/admin/pay_periods/701/apply_import', route => route.fulfill({
      status: 200, json: { results: { success: [], skipped: [], errors: [] }, pay_period: { id: 701 } },
    }));
    const request = page.waitForRequest('**/admin/pay_periods/701/apply_import');
    await apply.click();
    expect((await request).postDataJSON()).toMatchObject({
      confirm_client_changes: true,
      confirmed_extra_hours_removal_employee_ids: [801],
      reviewed_changes: [expect.objectContaining({ change_index: 0, regular_hours: '30' }),
        expect.objectContaining({ change_index: 1, decision: 'decline' })],
    });
  });
}

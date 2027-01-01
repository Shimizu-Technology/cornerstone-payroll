import { expect, test, type Locator, type Page } from '@playwright/test';

// Staff import review at phone and computer widths, every API call mocked with
// made-up people and pay: Apply is grey, the boxes it waits for sit right above
// it, a button shows what each is about, and Apply works once all are ticked.
// EVIDENCE_DIR=<folder> also saves a picture of each step there.
const names = ['Ana Reyes', 'Ben Cruz', 'Cai Torres', 'Dee Santos', 'Eli Perez', 'Fay Duenas', 'Gio Flores', 'Hana Lujan', 'Ira Blas', 'Jo Camacho', 'Kai Aguon', 'Lea Quinata'];
const preview = {
  import_id: 904,
  source_package: { id: 905, package_id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', package_revision: 3, package_schema_version: '1.0', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [] },
  portal_source: { selection_id: 5, submission_id: 20, revision: 2, period_id: 90, current: true, no_changes: false, changes: [
    { kind: 'wage_change', label: 'Raise', employee_id: 1, employee_name: names[0], new_wage: '17', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-11-30', answer: { status: 'approved', starts_on: '2026-11-30' } },
    { kind: 'wage_change', label: 'Raise', employee_id: 2, employee_name: names[1], new_wage: '30', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-11-30', answer: { status: 'declined', reason: 'Starts next payday' } },
    { kind: 'owner_pay', label: 'Owner pay', employee_id: 40, employee_name: 'Morgan Owner', amount: '4000.00' },
  ] },
  client_change_prefill: { submission_id: 20, revision: 2, rows: [{ change_index: 2, kind: 'owner_pay', label: 'Owner pay', employee_id: 40, employee_name: 'Morgan Owner', amount: '4000.00' }] },
  preview: {
    matched: names.map((name, index) => ({ source_row_id: 100 + index, employee_id: 1 + index, employee_name: name, employment_type: 'hourly', pay_rate: 15, confidence: index === 1 ? 0.85 : 1, matched_name: name,
      regular_hours: 80, overtime_hours: 0, total_hours: 80, pdf_employee_name: name, total_tips: 0, tip_pool: null, loan_deduction: 0, overwrite_required: index === 0 })),
    unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [],
    low_confidence_matches: [{ source: 'Revel hours', source_name: 'Benny Cruz', employee_id: 2, employee_name: names[1], confidence: 0.85 }],
    pdf_count: 12, excel_count: 0, matched_count: 12, can_apply: true, tips_paid_out_from_tips: false,
    source_rows: names.map((name, index) => ({ id: 100 + index, position: index + 1, source_employee_name: name, employee_id: 1 + index, employee_name: name, row_kind: 'matched', disposition: 'pending', disposition_reason: null, target_pay_period_id: null, errors: [], warnings: [] })),
  },
};

async function openReview(page: Page, body: unknown = preview): Promise<Locator> {
  const respond = (value: unknown) => ({ contentType: 'application/json', body: JSON.stringify(value) });
  await page.route('**/admin/pay_periods/*/payroll_intake_imports', route => route.fulfill(respond({ imports: [], disposition_targets: [] })));
  await page.route('**/admin/pay_periods/701/preview_import', route => route.fulfill(respond(body)));
  await page.route('**/admin/pay_periods/701/apply_import', route => route.fulfill(respond({ results: { success: names.map((name, index) => ({ employee_id: index + 1, name })), errors: [] }, pay_period: {} })));
  await page.goto('/');
  await page.addScriptTag({ type: 'module', content: "import { mountImportModalHarness } from '/e2e/fixtures/import-dialog-harness.tsx'; mountImportModalHarness();" });
  const dialog = page.getByRole('dialog', { name: 'Import Payroll Data' });
  await dialog.locator('input[type="file"]').first().setInputFiles({ name: 'hours.pdf', mimeType: 'application/pdf', buffer: Buffer.from('fixture') });
  await dialog.getByRole('button', { name: 'Preview Import' }).click();
  return dialog;
}

// What a person would touch at the element's top, middle and bottom is the element, not the bar over it.
const uncovered = (target: Locator): Promise<boolean> => target.evaluate(element => {
  const box = element.getBoundingClientRect();
  return [box.top + 2, box.top + box.height / 2, box.bottom - 2].every(y => {
    const hit = document.elementFromPoint(box.left + Math.min(box.width / 2, 40), y);
    return hit !== null && (element.contains(hit) || hit.contains(element) && hit.tagName === 'LABEL');
  });
});

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`staff find what keeps Apply grey, tick it and apply at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    const dialog = await openReview(page);
    const shot = async (name: string, target?: Locator): Promise<void> => {
      if (!process.env.EVIDENCE_DIR) return;
      await target?.evaluate(element => element.scrollIntoView({ block: 'center' }));
      await page.waitForTimeout(150);
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${viewport.width}-${name}.png`, animations: 'disabled' });
    };

    // Plain words for the client's files, and what was decided about each raise.
    const files = dialog.getByRole('region', { name: 'Portal change checklist' });
    await expect(files.getByRole('link', { name: 'Open what the client sent' })).toBeVisible();
    await expect(files.getByRole('listitem').filter({ hasText: names[0] })).toContainText('Approved, starting Nov 30, 2026');
    await expect(files.getByRole('listitem').filter({ hasText: names[1] })).toContainText('Declined: Starts next payday');
    await expect(dialog.getByText('1 file saved and checked')).toBeVisible();
    await expect(dialog.getByText('Import version 3 · reference aaaaaaaa')).toBeVisible();
    await shot('import-wording', files);

    const apply = dialog.getByRole('button', { name: /Apply Import/ });
    const boxes = dialog.getByRole('group', { name: 'Confirm before you apply' });
    if (process.env.BEFORE === '1') { await shot('apply-grey'); return; }
    for (const [index, [words, about]] of [
      ['I checked the pay, hours and vacation from the client’s changes, including any edits above.', 'From the client\'s changes'],
      ['I reviewed the suggested name matches above and they point to the correct employees.', 'Review 1 suggested name match'],
      ['Replace existing hours, tips and direct loan deductions', 'Saved entries this import replaces (1)'],
    ].entries()) {
      await expect(apply).toBeDisabled();
      await expect(dialog.locator('#apply-blocked-reason')).toHaveText(`Apply is off until you tick the ${index === 2 ? 'box' : `${3 - index} empty boxes`} below.`);
      // Every box is on screen with Apply, without scrolling.
      for (const box of await boxes.getByRole('checkbox').all()) await expect(box).toBeInViewport({ ratio: 1 });
      await expect(apply).toBeInViewport({ ratio: 1 });
      if (!index) await shot('apply-grey');
      await dialog.getByRole('button', { name: /^What to check/ }).click();
      const section = index === 1 ? dialog.getByText(about) : dialog.getByRole('region', { name: index ? 'Saved entries this import replaces' : about });
      await expect(section).toBeInViewport();
      expect(await uncovered(dialog.getByText(index ? about : 'From the client’s changes', { exact: true }))).toBe(true);
      if (!index) await shot('what-to-check');
      const box = boxes.getByLabel(words);
      const at = (await box.boundingBox())!.y;
      await box.check();
      // The line above may go; the box and Apply stay under the finger.
      expect(Math.abs((await box.boundingBox())!.y - at)).toBeLessThan(2);
    }
    await expect(dialog.getByRole('button', { name: /^(What to check|Go to it)/ })).toHaveCount(0);
    await expect(apply).toBeEnabled();
    await shot('apply-ready');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    const request = page.waitForRequest(sent => sent.url().endsWith('/apply_import'));
    await apply.click();
    expect((await request).postDataJSON()).toMatchObject({ import_id: 904, force_overwrite: true, overwrite_employee_ids: [1] });
    await expect(dialog.getByText('Successfully imported 12 employees.')).toBeVisible();
  });
}

// Four boxes make the bar as tall as it gets.
const fullBar = { ...preview, preview: { ...preview.preview, matched: preview.preview.matched.map((row, index) => index ? row
  : { ...row, hand_edited_hours: { employee_id: 1, employee_name: names[0], saved_regular_hours: '70', saved_overtime_hours: '0', source_regular_hours: '80', source_overtime_hours: '0' } }) } };

for (const viewport of [{ width: 390, height: 844 }, { width: 390, height: 667 }, { width: 844, height: 390 }, { width: 1280, height: 720 }]) {
  test(`nothing staff are sent to is behind the bar with four boxes at ${viewport.width}x${viewport.height}`, async ({ page }) => {
    await page.setViewportSize(viewport);
    const dialog = await openReview(page, fullBar);
    const boxes = dialog.getByRole('group', { name: 'Confirm before you apply' });
    await expect(boxes.getByRole('checkbox')).toHaveCount(4);
    const title = dialog.getByRole('heading', { name: 'Import Payroll Data' });
    const jump = async (button: Locator): Promise<Locator> => {
      await title.evaluate(element => element.scrollIntoView({ block: 'start' }));
      await button.click();
      return page.locator(':focus');
    };

    // Go to it, for a client's change with no amount: first the reason box, then the amount, each with its label.
    await dialog.getByLabel('Pay for Morgan Owner this period').fill('');
    let target = page.locator(':focus');
    for (const field of ["Reason for changing Morgan Owner's entry", 'Pay for Morgan Owner this period']) {
      target = await jump(dialog.getByRole('button', { name: /^Go to it/ }));
      await expect(target).toHaveAccessibleName(field);
      expect.soft(await uncovered(target), field).toBe(true);
      expect.soft(await uncovered(dialog.getByText(field, { exact: true })), `label: ${field}`).toBe(true);
      if (field.startsWith('Reason')) await target.fill('Client called');
    }
    if (process.env.EVIDENCE_DIR) await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${viewport.width}x${viewport.height}-go-to-it.png`, animations: 'disabled' });
    // The bar leaves enough of the review to read and scroll.
    const reviewHeight = (await dialog.getByRole('button', { name: /^Go to it/ }).boundingBox())!.y - (await dialog.boundingBox())!.y;
    expect(reviewHeight).toBeGreaterThan(viewport.height < 500 ? 60 : 180);
    await target.fill('4000.00');

    // The next row that needs an outcome, far down the list.
    await dialog.getByLabel(`Outcome for ${names[8]}`).filter({ visible: true }).selectOption('excluded');
    target = await jump(dialog.getByRole('button', { name: /^Next row needing attention/ }));
    await expect(target).toHaveAccessibleName(`Outcome for ${names[8]}`);
    expect.soft(await uncovered(target), 'the next row').toBe(true);
    await target.selectOption('included');

    // What to check, for each box in turn.
    for (const [index, about] of ['From the client’s changes', 'Review 1 suggested name match', 'Saved entries this import replaces (1)', 'Revel hours will replace hours entered by hand (1)'].entries()) {
      await jump(dialog.getByRole('button', { name: /^What to check/ }));
      expect.soft(await uncovered(dialog.getByText(about, { exact: true })), about).toBe(true);
      const box = boxes.getByRole('checkbox').nth(index);
      expect.soft(await uncovered(box), `the box for: ${about}`).toBe(true);
      await box.check();
    }

    // Tab never stops on something behind the bar.
    await title.evaluate(element => element.scrollIntoView({ block: 'start' }));
    await dialog.getByRole('link', { name: 'Open what the client sent' }).focus();
    const hidden: string[] = [];
    for (let step = 1; step <= 16; step += 1) {
      await page.keyboard.press('Tab');
      const focused = page.locator(':focus');
      if (!await uncovered(focused)) hidden.push(`${step}: ${await focused.evaluate(element => element.getAttribute('aria-label') || element.outerHTML.slice(0, 60))}`);
    }
    expect(hidden).toEqual([]);
  });
}

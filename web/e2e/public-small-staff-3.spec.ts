import { expect, test, type Page, type Route } from '@playwright/test';

// Small staff fixes 3. Every name, amount and company here is made up.
// CAPTURE_EVIDENCE=1 writes screenshots to EVIDENCE_DIR with CAPTURE_PREFIX
// (default after-). "before-" runs against the old screens only to take
// pictures, so checks there are soft.
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? 'test-results/evidence';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const check = PREFIX === 'before-' ? expect.soft : expect;
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 800 }];

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage, animations: 'disabled' });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const PEOPLE = ['Casey Example', 'Jordan Sample', 'Riley Placeholder'];
const items = PEOPLE.map((name, index) => ({
  id: 30 + index, employee_id: 70 + index, employee_name: name, company_id: 1, employment_type: 'hourly', pay_rate: 12,
  hours_worked: 80, overtime_hours: 0, gross_pay: 960 + index * 10, net_pay: 860 + index * 9, total_deductions: 100, withholding_tax: 50,
  check_number: index === 0 ? '2001' : null, check_status: index === 0 ? 'prepared' : null,
  effective_payment_delivery_method: index === 0 ? 'paper_check' : 'direct_deposit',
}));
const committedRun = {
  id: 2, company_id: 1, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18', status: 'committed',
  cycle: 'regular', run_purpose: 'regular', payroll_items: items, can_issue_corrective_paycheck: true, can_void: true,
};
const checkRow = {
  id: 30, pay_period_id: 2, employee_id: 70, employee_name: 'Casey Example', check_number: '2001', check_status: 'prepared',
  reconciliation_status: 'prepared', check_print_count: 0, check_printed_at: null, check_prepared_at: '2026-12-15T08:00:00Z',
  voided: false, voided_at: null, void_reason: null, reprint_of_check_number: null, gross_pay: 960, net_pay: 860, events: [],
};
const checksMeta = { total: 1, unprinted: 0, prepared: 1, printed: 0, delivered: 0, voided: 0, direct_deposit_count: 2, check_stock_type: 'bottom_check' };
const preflight = {
  eligible: true, blockers: [], requires_unpaid_acknowledgement: true, later_committed_run_ids: [],
  employee_checks: items.map(item => ({ id: item.id, check_number: item.check_number, payee: item.employee_name, amount: item.net_pay, status: item.check_status, already_voided: false })),
  other_payments: [{ id: 5, check_number: '2004', payee: 'Treasurer of Guam', amount: 150, status: 'prepared', already_voided: false }],
};

type Extra = (path: string, route: Route) => Promise<boolean> | boolean;
async function baseRoutes(page: Page, extra?: Extra) {
  page.on('console', message => { if (message.type() === 'error') console.log(`console error: ${message.text()}`); });
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (extra && await extra(path, route)) return;
    if (path.endsWith('/client_inbox/pay_period_readiness')) return json(route, { data: [], meta: { lead_days: 5 } });
    if (path.endsWith('/cable_ticket')) return json(route, { error: 'Live updates unavailable in this fixture' }, 403);
    if (path.endsWith('/comparison')) return json(route, { error: 'No earlier payday in this fixture' }, 404);
    if (path.endsWith('/tax_year_readiness')) return json(route, { verified_years: [2026, 2027], warnings: [] });
    if (path.endsWith('/auth/me')) {
      return json(route, { user: { id: 1, name: 'Review Admin', email: 'review@example.test', role: 'org_admin', organization_id: 1, company_id: 1,
        capabilities: ['payroll_operations', 'manage_users', 'break_glass'] } });
    }
    if (path.endsWith('/companies')) {
      return json(route, { companies: [{ id: 1, organization_id: 1, name: 'First client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly',
        client_portal_enabled: true, portal_payroll_files_enabled: true, payroll_intake_source_types: ['cornerstone_workbook'] }],
      can_manage_clients: true, can_switch_company: true, current_company_id: 1 });
    }
    if (/\/companies\/\d+$/.test(path)) return json(route, { company: { id: 1, name: 'First client' } });
    if (path === '/admin/pay_periods/2') return json(route, { pay_period: committedRun });
    if (path === '/admin/pay_periods/2/checks') return json(route, { checks: [checkRow], direct_deposit_items: [], earnings_statement_items: [], meta: checksMeta });
    if (path === '/admin/pay_periods/2/correction_preflight') return json(route, { correction_preflight: preflight, void_preflight: preflight, confirmation: 'First client / 2026-11-30 to 2026-12-13' });
    if (path.endsWith('/non_employee_checks')) return json(route, { non_employee_checks: [] });
    if (path.endsWith('/supplemental_pay_periods')) return json(route, { supplemental_pay_periods: [] });
    if (path.endsWith('/timecards')) return json(route, []);
    if (path.endsWith('/payroll_field_inputs')) return json(route, { payroll_field_inputs: { fields: [], assignments: [] } });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 50 } });
  });
}

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`small staff fixes 3 at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });

    test('reopening records a separate choice for the check number', async ({ page }) => {
      const token = 'synthetic-number-review';
      const review = {
        token,
        saved_files: [{ id: 1, at: '2026-12-15T08:00:00Z', status: 'prepared' }],
        print_history: [
          { id: 'audit-1', at: '2026-12-15T08:01:00Z', who: 'Review Admin', purpose: 'view' },
          { id: 'audit-2', at: '2026-12-15T08:02:00Z', who: 'Review Admin', purpose: 'print' },
          { id: 'audit-3', at: '2026-12-15T08:03:00Z', who: 'Review Admin', purpose: 'save' },
        ],
      };
      const reviewedPreflight = {
        ...preflight,
        employee_checks: preflight.employee_checks.map((payment, index) => {
          if (index === 0) return { ...payment, number_release_review: review };
          if (index === 1) return { ...payment, check_number: '2002', number_release_review: { unavailable_reason: 'The check was marked printed or issued' } };
          return payment;
        }),
        other_payments: [...preflight.other_payments, { ...preflight.other_payments[0], id: 6, check_number: '2005' }],
      };
      let submitted: unknown;
      await baseRoutes(page, async (path, route) => {
        if (path === '/admin/pay_periods/2/correction_preflight') {
          await json(route, { correction_preflight: reviewedPreflight, void_preflight: reviewedPreflight, confirmation: 'First client / 2026-11-30 to 2026-12-13' });
          return true;
        }
        if (path === '/admin/pay_periods/2/reopen_unpaid') {
          submitted = route.request().postDataJSON();
          await json(route, { source_pay_period: { ...committedRun, correction_status: 'voided' }, correction_run: { ...committedRun, id: 3, status: 'draft' } }, 201);
          return true;
        }
        return false;
      });
      await page.goto('/companies/1/pay-runs/2/activity');
      await page.getByRole('button', { name: 'Reopen unpaid payroll' }).click();
      const dialog = page.getByRole('dialog', { name: 'Reopen unpaid payroll' });
      await expect(dialog.getByText('Associated payments')).toBeVisible();
      if (PREFIX === 'before-') {
        await shot(page, 'check-number-review', width);
        return;
      }

      const printed = dialog.getByRole('radio', { name: 'Printed, or not sure' });
      const unprinted = dialog.getByRole('radio', { name: 'Never printed or handed out' });
      await expect(printed).toBeChecked();
      await expect(dialog.getByText(/File opened by Review Admin/)).toBeVisible();
      await expect(dialog.getByText(/Print window opened by Review Admin/)).toBeVisible();
      await expect(dialog.getByText(/File saved by Review Admin/)).toBeVisible();
      await expect(dialog.getByText('Older print activity may be missing.')).toBeVisible();
      await expect(dialog.getByText(/There’s no print history/)).toHaveCount(0);
      await expect(dialog.getByText(/Throw away any old saved files/)).toHaveCount(1);
      await expect(dialog.getByText(/Tax and other payment checks keep their numbers/)).toHaveCount(1);
      await expect(dialog.getByText('This check keeps its number: The check was marked printed or issued.')).toHaveCount(1);
      await dialog.getByText(/File opened by Review Admin/).scrollIntoViewIfNeeded();
      await shot(page, 'check-number-review', width);
      await printed.focus();
      await page.keyboard.press('ArrowDown');
      await expect(unprinted).toBeChecked();
      await expect(dialog.getByRole('checkbox')).not.toBeChecked();

      await dialog.getByRole('checkbox').check();
      await dialog.getByRole('textbox', { name: 'Reason for reopening' }).fill('Correct the example unpaid payroll');
      await dialog.getByRole('textbox', { name: 'Type the client and period exactly as shown' }).fill('First client / 2026-11-30 to 2026-12-13');
      await dialog.getByRole('button', { name: 'Reopen and create draft' }).click();
      await expect.poll(() => submitted).toMatchObject({
        check_number_releases: [{ payroll_item_id: 30, token, confirmation: 'This check was never printed or handed out' }],
        unpaid_acknowledgement: true,
      });
    });

    test('commit reviews a changed reuse plan with the same counter', async ({ page }) => {
      const reuse = [{ payroll_item_id: 30, check_number: '2001' }];
      const approvedRun = { ...committedRun, status: 'approved', correction_status: 'correction',
        payroll_items: items.map(item => ({ ...item, check_number: null })), outstanding_file_requests: [] };
      const numberSummary = { next_check_number: 2100, last_used_check_number: 2099, can_change: true };
      const conflict = 'The check numbers this payroll can reuse changed. Review the updated numbers and confirm again.';
      const submitted: unknown[] = [];
      await baseRoutes(page, async (path, route) => {
        if (path === '/admin/pay_periods/2') {
          await json(route, { pay_period: { ...approvedRun,
            check_number_summary: { ...numberSummary, reused_check_numbers: submitted.length ? [] : PREFIX === 'before-' ? ['2001'] : reuse } } });
          return true;
        }
        if (path === '/admin/pay_periods/2/commit') {
          submitted.push(route.request().postDataJSON());
          if (submitted.length === 1) {
            await json(route, { error: conflict, code: 'check_number_changed', details: { reused_check_numbers_changed: true } }, 409);
          } else {
            await json(route, { pay_period: committedRun });
          }
          return true;
        }
        return false;
      });
      await page.goto('/companies/1/pay-runs/2/work');
      await page.getByRole('region', { name: 'Payroll processing actions' }).getByRole('button', { name: 'Commit', exact: true }).click();
      const dialog = page.getByRole('dialog', { name: /Commit and finalize payroll/ });
      if (PREFIX === 'before-') {
        await expect(dialog.getByText(/#2001/)).toBeVisible();
        await shot(page, 'check-number-commit', width);
        return;
      }
      await expect(dialog.getByText('This payroll will reuse #2001.')).toBeVisible();
      await shot(page, 'check-number-commit', width);
      await dialog.getByRole('button', { name: 'Confirm commit' }).click();
      await expect(dialog.getByText(conflict)).toBeFocused();
      await expect(dialog.getByRole('alert')).toHaveText(conflict);
      await expect(dialog.getByText(/numbered from 2100/)).toBeVisible();
      await expect(dialog.getByText(/#2001|changed to 2100/)).toHaveCount(0);
      expect(submitted).toEqual([expect.objectContaining({ expected_next_check_number: 2100, expected_reused_check_numbers: reuse })]);
      await shot(page, 'check-number-commit-changed', width);
      await dialog.getByRole('button', { name: 'Confirm commit' }).click();
      await expect.poll(() => submitted.at(1)).toMatchObject({ expected_next_check_number: 2100, expected_reused_check_numbers: [] });
    });

    test('Paychecks refreshes a stale release review when the window is closed', async ({ page }) => {
      const review = { token: 'synthetic-voided-number', saved_files: [], print_history: [] };
      const retiredRun = { ...committedRun, correction_status: 'voided' };
      const changed = 'The check or its file history changed. Close this window and open it again.';
      let submitted = false;
      await baseRoutes(page, async (path, route) => {
        if (path === '/admin/pay_periods/2') {
          await json(route, { pay_period: retiredRun });
          return true;
        }
        if (path === '/admin/pay_periods/2/checks') {
          const numberReleaseReview = submitted ? { unavailable_reason: 'The check was marked printed or issued' } : review;
          await json(route, { checks: [{ ...checkRow, voided: true, check_status: 'voided', number_release_review: numberReleaseReview }],
            direct_deposit_items: [], earnings_statement_items: [], meta: { ...checksMeta, prepared: 0, voided: 1 } });
          return true;
        }
        if (path === '/admin/payroll_items/30/check/release_number') {
          expect(route.request().postDataJSON()).toMatchObject({ token: review.token });
          submitted = true;
          await json(route, { error: changed }, 422);
          return true;
        }
        return false;
      });
      await page.goto('/companies/1/pay-runs/2/checks');
      const more = page.getByRole('button', { name: /^More for check #2001/ }).filter({ visible: true });
      const release = page.getByRole('menuitem', { name: 'Release check number' });
      await more.click();
      await release.click();
      const dialog = page.getByRole('dialog', { name: 'Release check number #2001?' });
      await expect(dialog.getByText(/There’s no print history/)).toBeVisible();
      await dialog.getByRole('radio', { name: 'Never printed or handed out' }).check();
      await dialog.getByRole('button', { name: 'Release number' }).click();
      await expect(dialog.getByText(changed)).toBeVisible();
      await dialog.getByRole('button', { name: 'Cancel' }).click();
      await expect(dialog).toBeHidden();
      await expect(page.locator('[data-check-row="30"]:visible')).toBeFocused();
      await expect(page.locator('[data-check-row="30"]:visible')).toContainText('The check was marked printed or issued.');
      await more.click();
      await expect(release).toHaveCount(0);
    });

    test('Paychecks names the Payroll tab search that hides its checks', async ({ page }) => {
      await baseRoutes(page);
      await page.goto('/companies/1/pay-runs/2/work');
      // Search once the payroll has loaded, as a person would.
      await expect(page.getByText('Casey Example').filter({ visible: true }).first()).toBeVisible({ timeout: 15_000 });
      // On a phone the search sits in the Filters window.
      if (width === 390) await page.getByRole('button', { name: 'Filters' }).click();
      const search = page.getByRole('textbox', { name: 'Search employees' }).filter({ visible: true }).first();
      await search.fill('Nobody');
      if (width === 390) await page.getByRole('button', { name: 'Show results' }).click();
      // The Paychecks tab, which counts its checks (not the Paychecks shortcut buttons).
      await page.getByRole('link', { name: /^Paychecks\s*\d+$/ }).filter({ visible: true }).first().click();
      await check(page.getByText('No checks match “Nobody”, the search on the Payroll tab.')).toBeVisible();
      await page.getByText(/No checks match/).scrollIntoViewIfNeeded();
      await shot(page, 'paychecks-search', width);
    });

    test('corrections say in one line what each shown button is for, and promise nothing', async ({ page }) => {
      await baseRoutes(page);
      await page.goto('/companies/1/pay-runs/2/activity');
      const corrections = page.locator('#payroll-corrections');
      const lines = corrections.getByRole('list', { name: 'What each button is for' });
      // The Activity tab loads corrections after the page; slow on a busy runner.
      await check(lines).toBeVisible({ timeout: 15_000 });
      await check(lines.getByRole('listitem')).toHaveText([
        'Reopen unpaid payroll: change this payroll before it’s paid.',
        'Void This Pay Period: cancel this whole payroll.',
        'Correct, on Results: fix just one person’s pay.',
      ]);
      await check(corrections.getByText(/The app checks what’s been paid first and tells you if one isn’t possible\./)).toBeVisible();
      await lines.scrollIntoViewIfNeeded();
      await shot(page, 'corrections-text', width);
    });

    test('the import window calls the client’s files by plain names', async ({ page }) => {
      const submission = { id: 20, revision: 2, current: true, superseded: false, submitted_at: '2026-12-14T02:00:00Z', submitted_by_name: 'Pat Manager',
        acknowledged_at: '2026-12-14T03:00:00Z', acknowledged_by_name: 'Review Admin', imports: [], workbook_choice: 'none', no_changes: false,
        notes: null, changes: [{ kind: 'extra_hours', label: 'Extra hours', employee_name: 'Jordan Sample', hours: '6' }], documents: [] };
      const periodDetail = {
        ref: '88', id: 88, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18',
        accepts_files: true, status: 'received', status_label: 'Received', open_for_files: true, opens_on: '2026-12-13',
        current_revision: 2, last_submitted_at: '2026-12-14T02:00:00Z', status_changed_at: '2026-12-14T03:00:00Z', source: 'pay_period', pay_period_id: 2,
        schedule_note: '', thread_id: null, allowed_actions: ['start_review'], file_requests: [], standing_changes: [], submissions: [submission], drafts: [], history: [],
      };
      const preview = {
        import_id: 30,
        pending_portal_source: { submission_id: 20, revision: 2, period_id: 88, no_changes: false, workbook_choice: 'none', changes: submission.changes },
        source_package: { id: 1, package_id: 'synthetic-package', package_revision: 1, package_schema_version: '1', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [], documents: [] },
        preview: { matched: [], unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [], pdf_count: 0, excel_count: 0, matched_count: 0, can_apply: false, tips_paid_out_from_tips: false, source_rows: [] },
      };
      await baseRoutes(page, (path, route) => {
        if (path === '/admin/payroll_submission_periods/88') return json(route, { data: periodDetail }).then(() => true);
        if (path === '/admin/pay_periods/2/preview_import') return json(route, preview).then(() => true);
        return false;
      });
      await page.goto('/companies/1/payroll-submissions/88');
      await page.getByRole('button', { name: 'Use the client’s files' }).click();
      const waiting = page.getByRole('region', { name: /Client’s files waiting|Pending client revision/ });
      await check(waiting.getByRole('heading', { name: 'The client’s updated files · changes for this period' })).toBeVisible();
      await check(waiting).not.toContainText(/revision/i);
      await waiting.scrollIntoViewIfNeeded();
      await shot(page, 'import-client-files', width);
    });

    test('Users & access on a phone keeps Edit and Resend out and the rest under More', async ({ page }) => {
      const userRow = (id: number, name: string, extra: Record<string, unknown> = {}) => ({
        id, name, email: `${name.toLowerCase().replace(/[^a-z]+/g, '.')}@example.test`, role: 'accountant', active: true, invitation_pending: true,
        can_reset_two_step: true, can_recover_clerk_invitation: true, assigned_company_ids: [1], assigned_companies: [{ id: 1, name: 'First client' }],
        last_active_at: '2026-12-28T05:00:00Z', created_at: '2026-01-01', updated_at: '2026-01-01', ...extra,
      });
      await baseRoutes(page, (path, route) => path === '/admin/users'
        ? json(route, { data: [userRow(11, 'Jordan Sample'), userRow(12, 'Riley Example'), userRow(13, 'Quinn Fixture', { role: 'manager', invitation_pending: false })] }).then(() => true)
        : path.includes('audit_logs') ? json(route, { data: [], meta: { current_page: 1, total_pages: 1 } }).then(() => true)
        : false);
      await page.goto('/settings/users');
      await expect(page.getByText('Riley Example').filter({ visible: true }).first()).toBeVisible();
      await shot(page, 'users-cards', width, true);
      if (width !== 390) {
        // On a wide screen Activity is a side panel with the page showing beside it; a click there closes it.
        await page.getByLabel('More actions for Jordan Sample').filter({ visible: true }).click();
        const opener = page.getByRole('button', { name: 'Activity' }).filter({ visible: true }).first();
        await opener.click();
        const panel = page.getByRole('dialog', { name: /^Activity for / });
        await expect(panel).toBeVisible();
        check((await panel.boundingBox())!.width).toBeLessThanOrEqual(672 + 1);
        await page.waitForTimeout(500);
        await shot(page, 'users-activity', width);
        await page.mouse.click(100, 400);
        await expect(panel).toHaveCount(0);
        await expect(opener).toBeFocused();
        return;
      }
      const more = page.getByLabel('More actions for Riley Example').filter({ visible: true });
      await check(more).toBeVisible();
      await check(page.getByRole('button', { name: 'Reset two-step sign-in' }).filter({ visible: true })).toHaveCount(0);
      await more.focus();
      await page.keyboard.press('Enter');
      const menu = page.locator('details[data-user-more][open]');
      await check(menu.getByRole('button', { name: 'Reset two-step sign-in' })).toBeVisible();
      await check(menu.getByRole('button', { name: 'Delete user Riley Example (riley.example@example.test)' })).toBeVisible();
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      await menu.scrollIntoViewIfNeeded();
      await shot(page, 'users-more-open', width);
      await page.keyboard.press('Escape');
      await check(page.locator('details[data-user-more][open]')).toHaveCount(0);
      await check(more).toBeFocused();
    });
  });
}

// The client's payday form: a note alone is not a change, and the form says what to choose instead.
const clientCompany = {
  id: 97, organization_id: 4, organization_name: 'Cornerstone', name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};
const clientPeriod = {
  ref: '9', id: 9, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18',
  status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-12-13', accepts_files: true,
  current_revision: null, last_submitted_at: null, status_changed_at: null, schedule_note: '', thread_id: null,
  allowed_actions: ['submit', 'message'], submissions: [], drafts: [], history: [], standing_changes: [],
};
async function mockClient(page: Page): Promise<void> {
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Client Manager', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: 'Cornerstone', company_id: 97, company_name: clientCompany.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [clientCompany], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/employees**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 100 } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: clientPeriod }));
}

for (const viewport of VIEWPORTS) {
  test(`a note alone says, beside the box, what to choose before sending at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockClient(page);
    await page.goto('/payroll-files/9');
    await expect(page.getByRole('heading', { name: 'Send this payday’s files' })).toBeVisible();
    await page.getByLabel('Yes, add what changed').check();
    const notes = page.getByLabel(/^Notes for .* \(optional\)$/);
    await notes.fill('Pay Jordan his vacation, 16 hours');
    const hint = page.getByText(/A note alone doesn’t count as a change/);
    await check(hint).toBeVisible();
    await check(notes).toHaveAttribute('aria-describedby', 'notes-only-hint');
    await notes.scrollIntoViewIfNeeded();
    await shot(page, 'notes-only', viewport.width);
  });
}

// ── Client items from the client manager testers ──
const sentRevision = {
  id: 3, revision: 1, current: true, superseded: false, submitted_at: '2026-12-28T02:00:00Z', submitted_by_name: 'Client Manager',
  acknowledged_at: null, acknowledged_by_name: null, imports: [], workbook_choice: 'none', no_changes: true, notes: null, changes: [],
  documents: [{ role: 'revel_payroll', file_name: 'revel-dec.pdf', file_size: 2048, document: {
    id: 41, title: 'revel-dec.pdf', file_name: 'revel-dec.pdf', content_type: 'application/pdf', file_size: 2048, category: 'payroll_source',
    created_at: '2026-12-28T02:00:00Z', visible_to_client: true, shared_by_staff: false, uploaded_by_id: 41, preview_status: 'not_required', preview_available: true, scan_status: 'clean',
  } }],
};
async function clientRoutes(page: Page, periodOverrides: Record<string, unknown> = {}): Promise<void> {
  await mockClient(page);
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: { ...clientPeriod, ...periodOverrides } }));
  await page.route('**/api/v1/client/payroll_submission_periods', route => json(route, { data: [{ ...clientPeriod, ...periodOverrides }], meta: { derives_from_schedule: false } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9/check_hours_report', route => json(route, { data: { start_date: '2026-11-16', end_date: '2026-11-29', matches: false } }));
  await page.route('**/api/v1/client/documents**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 25 } }));
  await page.route('**/api/v1/client/employee_change_requests**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 25 } }));
}
const revelPdf = { name: 'revel.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') };

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`client payday form at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });

    test('choosing the first file, even with a long name, moves neither the choices below it nor Send', async ({ page }) => {
      await clientRoutes(page);
      await page.goto('/payroll-files/9');
      const input = page.getByLabel('Revel hours report (PDF)');
      const noTips = page.getByLabel('No tips or loans this period');
      const sendButton = page.getByRole('button', { name: /^Send to / });
      const longName = 'revel-hours-report-harbor-finch-kitchen-november-30-to-december-13-2026-final-version-2.pdf';
      await noTips.scrollIntoViewIfNeeded();
      // The web font can still be on its way, and swapping it in rewraps a line.
      await page.evaluate(async () => { await document.fonts.ready; });
      const before = { choice: (await noTips.boundingBox())!.y, send: (await sendButton.boundingBox())!.y };
      await input.setInputFiles({ ...revelPdf, name: longName });
      // The file takes the picker's line on one line, focus goes to its Remove
      // button, and the date warning arrives below Send.
      const remove = page.getByRole('button', { name: `Remove ${longName}` });
      await expect(remove).toBeFocused();
      const warning = page.getByText(/The hours report you chose \(revel-hours-report-.*\.pdf\) is for Nov 16 – 29, 2026/);
      await expect(warning).toBeVisible();
      const name = page.locator('[data-chosen-file] [data-file-name]');
      const line = await name.evaluate(element => ({ height: element.getBoundingClientRect().height, lineHeight: parseFloat(getComputedStyle(element).lineHeight) }));
      check(line.height).toBeLessThanOrEqual(line.lineHeight + 1);
      const after = { choice: (await noTips.boundingBox())!.y, send: (await sendButton.boundingBox())!.y };
      check(Math.abs(after.choice - before.choice)).toBeLessThanOrEqual(2);
      check(Math.abs(after.send - before.send)).toBeLessThanOrEqual(2);
      await shot(page, 'first-file-steady', width);
      // Shift+Tab from Remove goes to something people can see, never the hidden picker.
      await page.keyboard.press('Shift+Tab');
      check(await page.evaluate(() => { const active = document.activeElement as HTMLElement | null; return Boolean(active && active !== document.body && !active.closest('.sr-only') && active.getBoundingClientRect().width > 1); })).toBe(true);
    });

    test('Send an update goes straight to the changes, promising nothing about files, and says where to say someone left', async ({ page }) => {
      await clientRoutes(page, { status: 'submitted', status_label: 'Sent', current_revision: 1, submissions: [sentRevision] });
      await page.goto('/payroll-files/9');
      await page.getByRole('button', { name: 'Send an update' }).click();
      const box = page.locator('[data-update-choices]');
      await check(box).toContainText('Adding hours or another change?');
      await check(box).not.toContainText(/stays?|won’t be sent/);
      await box.scrollIntoViewIfNeeded();
      await shot(page, 'update-top', width);
      await box.getByRole('button', { name: 'Go to the changes' }).click();
      await page.getByLabel('Yes, add what changed').check();
      const left = page.locator('[data-someone-left]');
      await check(left).toContainText('Did someone leave?');
      await check(left.getByRole('link', { name: 'Employees (opens in a new tab)' })).toHaveAttribute('target', '_blank');
      await check(left.getByRole('link', { name: 'send Cornerstone a message (opens in a new tab)' })).toHaveAttribute('href', '/messages');
      await left.scrollIntoViewIfNeeded();
      await shot(page, 'someone-left', width);
    });

    test('Documents points to the W-2 card on Reports', async ({ page }) => {
      await clientRoutes(page);
      await page.goto('/documents');
      await expect(page.getByText(/^No (uploaded )?documents yet/)).toBeVisible();
      await check(page.getByRole('link', { name: 'Your staff’s W-2s on Reports' })).toHaveAttribute('href', '/reports#staff-w2s');
      await page.getByText('Looking for your staff’s W-2s?').scrollIntoViewIfNeeded();
      await shot(page, 'documents-w2', width);
    });

    test('after adding a new hire for review, the page says how to send their hours, with a link', async ({ page }) => {
      await clientRoutes(page);
      // What the employee form passes after saving a hire waiting for review (public-client-new-hire.spec.ts saves one for real).
      await page.addInitScript(() => {
        if (location.pathname === '/change-requests') {
          history.replaceState({ usr: {
            portalNotice: 'Paul Sample was saved for Cornerstone to review. If they already worked, their hours still need to be sent.',
            noticeInPage: true,
          }, key: 'nh', idx: 0 }, '');
        }
      });
      await page.goto('/change-requests');
      const saved = page.locator('[data-new-hire-saved]');
      await check(saved).toContainText('If they already worked, their hours still need to be sent.');
      await check(saved).toBeInViewport();
      await shot(page, 'new-hire-notice', width);
      await saved.getByRole('link', { name: 'Open Pay period files' }).click();
      await expect(page).toHaveURL(/\/payroll-files$/);
    });
  });
}

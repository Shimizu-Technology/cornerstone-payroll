import { expect, test, type Page } from '@playwright/test';

// Operations Boards, the Daily Task Board, Tax transmittals and the Tax audit
// log against a mocked API, at a phone and a desktop width (Phase 2 journeys
// J2 and J3). Every person, business and number here is fictional.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;

type Json = Record<string, unknown>;

const client = {
  id: 12, client_type: 'business', display_name: 'Example Trading LLC', first_name: null, last_name: null, business_name: 'Example Trading LLC',
  email: 'office@example.com', phone: null, filing_status: null, system_kind: null, internal: false, archived: false, archived_at: null,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
};
const businessReturn = { id: 72, tax_client_id: 12, client_display_name: 'Example Trading LLC', tax_year: 2026, return_type: 'business', form_type: '1120' };

interface Scenario { taxRole?: 'admin' | 'employee'; taxStaff?: boolean }

interface MockState {
  templates: Json[];
  templateTasks: Json[];
  assignments: Json[];
  cycles: Json[];
  cycleTasks: Json[];
  daily: Json[];
  transmittals: Json[];
  requests: string[];
}

function addDays(day: string, days: number): string {
  const [year, month, date] = day.split('-').map(Number);
  return new Date(Date.UTC(year, month - 1, date + days)).toISOString().slice(0, 10);
}

const audit = (id: number, overrides: Json = {}): Json => ({
  id, occurred_at: '2026-12-08T00:15:00.000Z', occurred_at_chst: '2026-12-08T10:15:00+10:00', event_category: 'read',
  action: 'api/v1/tax_practice/clients#show', outcome: 'success', http_status: 200, actor_type: 'staff', actor_user_id: 5,
  actor_name: 'Example Preparer', resource_type: 'TaxClient', resource_id: '12', tax_client_id: 12, tax_client_name: 'Example Trading LLC',
  reason: null, request_id: `req-${id}`, ip_address: '203.0.113.5', user_agent: 'Example Browser', metadata: {}, ...overrides,
});

async function mockApi(page: Page, scenario: Scenario = {}): Promise<MockState> {
  const taxRole = scenario.taxRole ?? 'admin';
  const taxStaff = scenario.taxStaff ?? true;
  const state: MockState = {
    templates: [{
      id: 4, name: 'Payroll checklist (history)', description: null, category: 'payroll', recurrence_type: 'biweekly', recurrence_interval: null,
      auto_generate: false, is_active: false, legacy_readonly: true, created_by_id: null, created_at: '2025-01-01T00:00:00Z', updated_at: '2025-01-01T00:00:00Z',
    }],
    templateTasks: [],
    assignments: [{
      id: 3, tax_client_id: 12, tax_client_name: 'Example Trading LLC', practice_operation_template_id: 4, cadence_type: null, cadence_interval: null,
      cadence_anchor: null, excluded_template_task_ids: [], active_from: '2025-01-01', active_until: null, is_active: true, auto_generate: false,
      legacy_readonly: true, created_at: '2025-01-01T00:00:00Z', updated_at: '2025-01-01T00:00:00Z',
    }],
    cycles: [],
    cycleTasks: [],
    daily: [],
    transmittals: [],
    requests: [],
  };
  let nextId = 100;
  const cycleWithTasks = (cycle: Json) => ({ ...cycle, tasks: state.cycleTasks.filter((task) => task.practice_operation_cycle_id === cycle.id) });

  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const body = (): Json => (request.postData() ? JSON.parse(request.postData() as string) as Json : {});
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });
    if (path.startsWith('/tax_practice/')) state.requests.push(`${method} ${path}${url.search}`);

    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'preparer@example.test', name: 'Example Preparer', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 7, company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7],
          capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: taxStaff, tax_workspace_active: taxStaff },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/tax_practice/context') {
      return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: taxRole });
    }
    if (path === '/tax_practice/clients') return json({ clients: [client], meta: { page: 1, per_page: 8, total: 1 } });
    if (path === '/tax_practice/returns') return json({ returns: [businessReturn], meta: { page: 1, per_page: 100, total: 1 } });

    // Operations Boards (p2.09 contract).
    if (path === '/tax_practice/operation_templates' && method === 'GET') {
      return json({ operation_templates: state.templates, active_categories: ['bookkeeping', 'compliance', 'general', 'custom'], recurrences: ['monthly'] });
    }
    if (path === '/tax_practice/operation_templates' && method === 'POST') {
      const input = body().operation_template as Json;
      const template = { id: nextId++, legacy_readonly: false, is_active: true, created_by_id: 3, created_at: '2026-12-08T00:00:00Z', updated_at: '2026-12-08T00:00:00Z', ...input };
      state.templates.push(template);
      return json({ operation_template: { ...template, tasks: [] } }, 201);
    }
    const templateMatch = path.match(/^\/tax_practice\/operation_templates\/(\d+)(\/tasks)?$/);
    if (templateMatch) {
      const id = Number(templateMatch[1]);
      const template = state.templates.find((item) => item.id === id) as Json;
      if (templateMatch[2] && method === 'POST') {
        const input = body().template_task as Json;
        const ours = state.templateTasks.filter((task) => task.practice_operation_template_id === id);
        const created = {
          id: nextId++, practice_operation_template_id: id, position: ours.length * 10, default_assignee_id: null, legacy_readonly: false,
          is_active: true, dependency_template_task_ids: [], description: null, ...input,
        };
        state.templateTasks.push(created);
        return json({ template_task: created }, 201);
      }
      return json({ operation_template: { ...template, tasks: state.templateTasks.filter((task) => task.practice_operation_template_id === id) } });
    }
    if (path === '/tax_practice/operation_assignments' && method === 'GET') {
      return json({ operation_assignments: state.assignments, meta: { page: 1, per_page: 200, total: state.assignments.length } });
    }
    if (path === '/tax_practice/operation_assignments' && method === 'POST') {
      const input = body().operation_assignment as Json;
      const template = state.templates.find((item) => item.id === input.practice_operation_template_id) as Json;
      if (template.category === 'payroll') return json({ error: 'Validation failed', code: 'payroll_category_refused' }, 422);
      const created = {
        id: nextId++, tax_client_name: 'Example Trading LLC', cadence_anchor: null, legacy_readonly: false, created_at: '2026-12-08T00:00:00Z',
        updated_at: '2026-12-08T00:00:00Z', ...input,
      };
      state.assignments.push(created);
      return json({ operation_assignment: created }, 201);
    }
    if (path === '/tax_practice/operation_cycles' && method === 'GET') {
      return json({ operation_cycles: state.cycles, meta: { page: 1, per_page: 50, total: state.cycles.length } });
    }
    if (path === '/tax_practice/operation_cycles' && method === 'POST') {
      const input = body();
      const assignment = state.assignments.find((item) => item.id === input.practice_client_operation_assignment_id) as Json;
      const template = state.templates.find((item) => item.id === assignment.practice_operation_template_id) as Json;
      if (template.category === 'payroll' || assignment.legacy_readonly) {
        return json({ error: 'Payroll runs stay on the Payroll Run Board', code: 'payroll_category_refused' }, 422);
      }
      const existing = state.cycles.find((cycle) => cycle.practice_client_operation_assignment_id === assignment.id);
      if (existing) return json({ operation_cycle: cycleWithTasks(existing), created: false });
      const cycle = {
        id: nextId++, tax_client_id: 12, tax_client_name: 'Example Trading LLC', practice_operation_template_id: template.id,
        practice_client_operation_assignment_id: assignment.id, category: template.category, cycle_label: 'December 2026', period_start: '2026-12-01',
        period_end: '2026-12-31', period_key: '2026-12', due_on: '2027-01-10', status: 'active', generation_mode: 'manual', generated_at: '2026-12-08T00:00:00Z',
        generated_by_id: 3, legacy_readonly: false,
      };
      state.cycles.push(cycle);
      const ids = new Map<unknown, number>();
      state.templateTasks.filter((task) => task.practice_operation_template_id === template.id).forEach((task) => ids.set(task.id, nextId++));
      state.templateTasks.filter((task) => task.practice_operation_template_id === template.id).forEach((task) => {
        state.cycleTasks.push({
          id: ids.get(task.id), practice_operation_cycle_id: cycle.id, practice_operation_template_task_id: task.id, title: task.title,
          description: task.description ?? null, position: task.position, dependency_task_ids: (task.dependency_template_task_ids as number[]).map((dep) => ids.get(dep)),
          due_on: '2027-01-05', assigned_to_id: 3, status: 'not_started', started_at: null, completed_at: null, completed_by_id: null,
          evidence_required: task.evidence_required, evidence_note: null, proof_url: null, notes: null, linked_time_entry_id: null,
          legacy_time_entry_id: null, legacy_readonly: false,
        });
      });
      return json({ operation_cycle: cycleWithTasks(cycle), created: true }, 201);
    }
    const cycleMatch = path.match(/^\/tax_practice\/operation_cycles\/(\d+)$/);
    if (cycleMatch) return json({ operation_cycle: cycleWithTasks(state.cycles.find((cycle) => cycle.id === Number(cycleMatch[1])) as Json) });
    if (path === '/tax_practice/operation_tasks') return json({ operation_tasks: state.cycleTasks, meta: { page: 1, per_page: 50, total: state.cycleTasks.length } });
    const completeMatch = path.match(/^\/tax_practice\/operation_tasks\/(\d+)\/complete$/);
    if (completeMatch) {
      const task = state.cycleTasks.find((item) => item.id === Number(completeMatch[1])) as Json;
      const proof = (body().operation_task ?? {}) as Json;
      const open = (task.dependency_task_ids as number[]).some((id) => state.cycleTasks.find((item) => item.id === id)?.status !== 'done');
      if (open) return json({ error: 'Validation failed', code: 'dependencies_incomplete' }, 422);
      if (task.evidence_required && !proof.evidence_note && !proof.proof_url) return json({ error: 'Validation failed', code: 'evidence_required' }, 422);
      Object.assign(task, { status: 'done', completed_at: '2026-12-08T01:00:00Z', completed_by_id: 3, ...proof });
      const allDone = state.cycleTasks.filter((item) => item.practice_operation_cycle_id === task.practice_operation_cycle_id).every((item) => item.status === 'done');
      return json({ operation_task: task, cycle_status: allDone ? 'completed' : 'active' });
    }

    // Daily Task Board (p2.09 contract).
    if (path === '/tax_practice/daily_tasks' && method === 'GET') {
      const date = url.searchParams.get('date') as string;
      const tasks = state.daily.filter((task) => task.task_date === date);
      return json({ daily_tasks: tasks, meta: { from: date, to: date, scope: url.searchParams.get('scope') ?? 'firm', today: date }, statuses: [], done_statuses: [], priorities: [] });
    }
    if (path === '/tax_practice/daily_tasks' && method === 'POST') {
      const input = body().daily_task as Json;
      const created = {
        id: nextId++, done: false, position: state.daily.length * 10, created_by_id: 3, completed_at: null, completed_by_id: null,
        tax_client_name: input.tax_client_id ? 'Example Trading LLC' : null, practice_service_type_id: null, copied_from_id: null,
        created_at: '2026-12-08T00:00:00Z', updated_at: '2026-12-08T00:00:00Z', ...input,
      };
      state.daily.push(created);
      return json({ daily_task: created }, 201);
    }
    if (path === '/tax_practice/daily_tasks/copy_to_date') {
      const input = body();
      const copies = (input.task_ids as number[]).map((id) => {
        const source = state.daily.find((task) => task.id === id) as Json;
        return { ...source, id: nextId++, task_date: input.target_date, status: 'not_started', copied_from_id: id };
      });
      state.daily.push(...copies);
      return json({ daily_tasks: copies, created_count: copies.length, skipped_ids: [] }, 201);
    }

    // Transmittals (p2.10 contract).
    if (path === '/tax_practice/transmittals' && method === 'GET') {
      return json({ transmittals: state.transmittals, meta: { page: 1, per_page: 50, total: state.transmittals.length } });
    }
    if (path === '/tax_practice/transmittals' && method === 'POST') {
      const input = body().transmittal as Json;
      const items = (input.items as Json[]) ?? [];
      const created = {
        id: nextId++, transmittal_number: `TR-2026-${String(state.transmittals.length + 1).padStart(4, '0')}`, status: 'draft', tax_client_id: 12,
        client_display_name: 'Example Trading LLC', tax_return_id: input.tax_return_id ?? null,
        tax_return: input.tax_return_id ? { id: 72, tax_year: 2026, return_type: 'business', form_type: '1120' } : null,
        transmittal_date: input.transmittal_date, item_count: items.length, items_total_cents: 0, recipient_name: input.recipient_name ?? null,
        sent_at: null, acknowledged_at: null, created_by: { id: 3, name: 'Example Preparer' }, editable: true, created_at: '2026-12-08T00:00:00Z',
        updated_at: '2026-12-08T00:00:00Z', items, notes: input.notes ?? null, recipient_email: input.recipient_email ?? null,
      };
      state.transmittals.push(created);
      return json({ transmittal: created }, 201);
    }
    const transmittalMatch = path.match(/^\/tax_practice\/transmittals\/(\d+)(\/transition|\/pdf)?$/);
    if (transmittalMatch) {
      const record = state.transmittals.find((item) => item.id === Number(transmittalMatch[1])) as Json;
      if (transmittalMatch[2] === '/pdf') {
        return route.fulfill({
          status: 200, body: '%PDF-1.4 fictional', contentType: 'application/pdf',
          headers: {
            'Content-Disposition': `attachment; filename="${String(record.transmittal_number)}.pdf"`, 'Cache-Control': 'private, no-store',
            'Access-Control-Expose-Headers': 'Content-Disposition',
          },
        });
      }
      if (transmittalMatch[2] === '/transition') {
        const previous = record.status;
        Object.assign(record, { status: body().status, editable: false, sent_at: '2026-12-08T02:00:00Z' });
        return json({ transmittal: record, previous_status: previous });
      }
      return json({ transmittal: record });
    }

    // Tax audit log (#981).
    if (path === '/tax_practice/audit_logs') {
      const outcome = url.searchParams.get('outcome');
      const entries = [
        audit(1),
        audit(2, { action: 'api/v1/tax_practice/returns#index', outcome: 'denied', http_status: 403, event_category: 'security', reason: 'Tax admin role required', actor_name: 'Example Staff', tax_client_id: null, tax_client_name: null }),
        audit(3, { action: 'api/v1/tax_practice/tax_transmittals#pdf', event_category: 'download' }),
      ].filter((entry) => !outcome || entry.outcome === outcome);
      return json({ audit_logs: entries, meta: { per_page: 50, has_more: false, next_cursor: null, time_zone: 'Pacific/Guam' }, filter_options: {} });
    }
    if (path === '/tax_practice/audit_logs/export') {
      return route.fulfill({
        status: 200, body: 'id,occurred_at\n2,2026-12-08T00:15:00.000Z\n', contentType: 'text/csv',
        headers: {
          'Content-Disposition': 'attachment; filename="tax-audit-log-20261208-1015-chst.csv"', 'Cache-Control': 'private, no-store',
          'Access-Control-Expose-Headers': 'Content-Disposition',
        },
      });
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return state;
}

async function horizontalOverflow(page: Page): Promise<number> {
  return page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
}

/** Visible buttons, links, radios and checkboxes' tap areas in main shorter than 44px (phone tap targets). */
async function smallTargets(page: Page, selector = 'main button, main [role="radio"], main a[href], nav[aria-label] a'): Promise<string[]> {
  return page.locator(selector).evaluateAll((elements) => elements
    .filter((element) => (element as HTMLElement).offsetParent !== null)
    .filter((element) => getComputedStyle(element).display !== 'inline')
    .filter((element) => (element as HTMLElement).offsetHeight < 44)
    .map((element) => `${element.textContent?.trim() || element.getAttribute('aria-label')} (${(element as HTMLElement).offsetHeight}px)`));
}

async function expectFooterOnScreen(page: Page, dialogName: string, buttonName: string, viewportHeight: number): Promise<void> {
  const dialog = page.getByRole('dialog', { name: dialogName });
  await expect(dialog).toBeVisible();
  const box = await dialog.getByRole('button', { name: buttonName }).boundingBox();
  expect(box && box.y + box.height).toBeLessThanOrEqual(viewportHeight);
  const dialogBox = await dialog.boundingBox();
  expect(dialogBox && dialogBox.height).toBeLessThanOrEqual(viewportHeight - 32);
}

async function expectStickyTable(page: Page, name: string): Promise<void> {
  const table = page.getByRole('table', { name });
  const sticky = await table.evaluate((element) => ({
    head: getComputedStyle(element.querySelector('thead th') as Element).position,
    first: getComputedStyle(element.querySelector('tbody td') as Element).position,
  }));
  expect(sticky).toEqual({ head: 'sticky', first: 'sticky' });
}

test('landscape printing includes every Daily tasks row and the final column', async ({ page, browserName }) => {
  test.skip(browserName !== 'chromium', 'Only Chromium exports print PDFs in Playwright');
  await page.setViewportSize({ width: 1056, height: 816 });
  const state = await mockApi(page);
  const titles = Array.from({ length: 32 }, (_, index) => `Sample task ${String(index + 1).padStart(2, '0')}`);
  state.daily = titles.map((title, index) => ({
    id: index + 1, title, task_date: '2026-12-08', position: index,
    priority: index === titles.length - 1 ? 'urgent' : 'normal', status: 'not_started', done: false,
    assigned_to_name: 'Example Preparer', reviewed_by_name: 'Example Reviewer',
  }));
  await page.route('**/api/v1/release_notes/unread_count', (route) => route.fulfill({
    json: { unread_count: 1, has_unread: true, major_note: { id: 1, title: 'Sample release banner', what_changed: 'Example update' } },
  }));
  await page.goto('/tax/daily-tasks?date=2026-12-08&scope=firm');
  const table = page.getByRole('table', { name: 'Daily tasks' });
  await expect(table.locator('tbody tr')).toHaveCount(titles.length);
  const banner = page.getByTestId('major-release-banner');
  await expect(banner).toBeVisible();

  await page.emulateMedia({ media: 'print' });
  const shell = page.getByTestId('app-shell');
  const tableBox = await table.boundingBox();
  const shellBox = await shell.boundingBox();
  if (!tableBox || !shellBox) throw new Error('The Daily tasks table must be visible in print.');
  expect(shellBox.y + shellBox.height).toBeGreaterThanOrEqual(tableBox.y + tableBox.height);
  await expect(banner).toBeHidden();

  const bytes = await page.pdf({ format: 'Letter', landscape: true });
  const { getDocument } = await import('pdfjs-dist/legacy/build/pdf.mjs');
  const loading = getDocument({ data: new Uint8Array(bytes), useSystemFonts: true });
  try {
    const pdf = await loading.promise;
    expect(pdf.numPages).toBeGreaterThan(1);
    const content = [];
    for (let index = 1; index <= pdf.numPages; index += 1) {
      const printedPage = await pdf.getPage(index);
      const viewport = printedPage.getViewport({ scale: 1 });
      expect(viewport.width).toBeGreaterThan(viewport.height);
      const text = await printedPage.getTextContent();
      content.push(text.items.flatMap((item) => 'str' in item ? [item.str] : []).join(' '));
    }
    const printed = content.join(' ');
    for (const title of titles) expect(printed).toContain(title);
    expect(printed).toContain('Due and priority');
    expect(printed).toContain('Urgent');
    expect(printed).not.toContain('Sample release banner');
  } finally {
    await loading.destroy();
  }
});

for (const viewport of VIEWPORTS) {
  const phone = viewport.width < 640;

  test.describe(`Tax operations at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width: viewport.width, height: viewport.height });
    });

    test('J2: a monthly template with two dependent tasks, assigned, generated and completed with proof; payroll stays read-only', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/operations?view=templates');
      await expect(page.getByRole('heading', { name: 'Recurring work', exact: true })).toBeVisible();
      if (phone) await page.getByRole('button', { name: /open navigation/i }).click();
      await expect(page.getByRole('navigation', { name: 'Main menu' }).getByRole('link', { name: 'Recurring work', exact: true })).toHaveAttribute('aria-current', 'page');
      if (phone) await page.getByRole('button', { name: 'Close navigation' }).click();
      await expect(page.getByText('Migrated history · read-only').first()).toBeVisible();

      await page.getByRole('button', { name: 'New template' }).click();
      await expectFooterOnScreen(page, 'New template', 'Create template', viewport.height);
      const templateDialog = page.getByRole('dialog', { name: 'New template' });
      await expect(templateDialog.getByLabel('Kind of work').locator('option', { hasText: 'Payroll' })).toHaveCount(0);
      await templateDialog.getByLabel('Template name').fill('Monthly GRT and bookkeeping');
      await templateDialog.getByRole('button', { name: 'Create template' }).click();
      await expect(page.getByRole('heading', { name: 'Monthly GRT and bookkeeping' })).toBeVisible();

      await page.getByRole('button', { name: 'Add a task' }).click();
      await expectFooterOnScreen(page, 'Add a task to Monthly GRT and bookkeeping', 'Add task', viewport.height);
      let taskDialog = page.getByRole('dialog', { name: 'Add a task to Monthly GRT and bookkeeping' });
      await taskDialog.getByLabel('Task', { exact: true }).fill('Reconcile bank accounts');
      await taskDialog.getByLabel('Days (blank for none)').fill('5');
      await taskDialog.getByRole('checkbox', { name: /Needs proof to complete/ }).check();
      await taskDialog.getByRole('button', { name: 'Add task' }).click();
      await expect(page.getByText('Reconcile bank accounts was added.')).toBeVisible();
      await page.getByRole('button', { name: 'Add a task' }).click();
      taskDialog = page.getByRole('dialog', { name: 'Add a task to Monthly GRT and bookkeeping' });
      await taskDialog.getByLabel('Task', { exact: true }).fill('File the GRT return');
      await taskDialog.getByRole('checkbox', { name: 'Reconcile bank accounts' }).check();
      await taskDialog.getByRole('button', { name: 'Add task' }).click();
      await expect(page.getByRole('list', { name: 'Template tasks' }).getByText('Waits on: Reconcile bank accounts')).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page)).toEqual([]);

      await page.goto('/tax/operations?view=assignments');
      const legacy = page.getByRole('list', { name: 'Client assignments' }).locator('li').filter({ hasText: 'Payroll checklist (history)' });
      await expect(legacy.getByText('Migrated history · read-only')).toBeVisible();
      await expect(legacy.getByRole('button', { name: 'Generate' })).toHaveCount(0);
      await page.getByRole('button', { name: 'Assign a template' }).click();
      await expectFooterOnScreen(page, 'Assign a template to a client', 'Assign template', viewport.height);
      const assignDialog = page.getByRole('dialog', { name: 'Assign a template to a client' });
      await assignDialog.getByRole('combobox', { name: 'Client' }).click();
      await page.getByRole('option', { name: 'Example Trading LLC' }).click();
      await expect(assignDialog.getByLabel('Template').locator('option', { hasText: 'Payroll checklist' })).toHaveCount(0);
      await assignDialog.getByLabel('Template').selectOption({ label: 'Monthly GRT and bookkeeping · Monthly' });
      await assignDialog.getByRole('button', { name: 'Assign template' }).click();
      await expect(page.getByText('Example Trading LLC now gets this checklist.')).toBeVisible();

      const ours = page.getByRole('list', { name: 'Client assignments' }).locator('li').filter({ hasText: 'Monthly GRT and bookkeeping' });
      await ours.getByRole('button', { name: 'Generate' }).click();
      await expect(page.getByText('Checklist generated for Example Trading LLC.')).toBeVisible();
      await page.getByRole('link', { name: 'Open December 2026' }).click();
      await expect(page.getByRole('heading', { name: 'December 2026' })).toBeVisible();

      const tasks = page.getByRole('list', { name: 'Checklist tasks' });
      const filing = tasks.locator('li').filter({ hasText: 'File the GRT return' });
      await expect(filing.getByRole('option', { name: 'Done (finish earlier steps first)' })).toBeDisabled();
      await expect(filing.getByText('Finish Reconcile bank accounts first; then this task can be completed.')).toBeVisible();
      await page.getByLabel('Status of Reconcile bank accounts').selectOption('done');
      await expectFooterOnScreen(page, 'Complete Reconcile bank accounts', 'Mark complete', viewport.height);
      const proof = page.getByRole('dialog', { name: 'Complete Reconcile bank accounts' });
      await proof.getByLabel('Proof note').fill('December statement reconciled');
      await proof.getByLabel('Link to the proof (optional)').fill('https://example.test/proof/december');
      await proof.getByRole('button', { name: 'Mark complete' }).click();
      await expect(page.getByText('Proof: December statement reconciled')).toBeVisible();
      await expect(filing.getByRole('option', { name: 'Done (mark complete)' })).toBeEnabled();
      expect(state.cycleTasks[0]).toMatchObject({ status: 'done', evidence_note: 'December statement reconciled', proof_url: 'https://example.test/proof/december' });
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page, 'main button:not([disabled]), main [role="radio"], main a[href]')).toEqual([]);
    });

    test('J2: the Daily Task Board notes Guam time plainly; a task is added and copied to the next day', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/daily-tasks?scope=firm');
      await expect(page.getByText(/All dates and times are Guam time\./)).toBeVisible();
      await expect(page.getByText('Board date', { exact: true })).toBeVisible();
      await expect(page.getByRole('button', { name: /open navigation/i })).toHaveCount(phone ? 1 : 0);
      await page.getByRole('button', { name: 'Add a task' }).first().click();
      await expectFooterOnScreen(page, 'Add a task', 'Add task', viewport.height);
      const dialog = page.getByRole('dialog', { name: 'Add a task' });
      await dialog.getByLabel('Task', { exact: true }).fill('Call example client about the missing W-2');
      await dialog.getByLabel('Priority').selectOption('high');
      await dialog.getByRole('combobox', { name: /^Client/ }).click();
      await page.getByRole('option', { name: 'Example Trading LLC' }).click();
      await dialog.getByLabel('Return (optional)').selectOption('72');
      await dialog.getByRole('button', { name: 'Add task' }).click();
      await expect(page.getByText('Call example client about the missing W-2 was added.')).toBeVisible();
      const today = state.daily[0].task_date as string;
      const board = phone ? page.getByRole('list', { name: 'Daily tasks' }) : page.getByRole('table', { name: 'Daily tasks' });
      await expect(board.getByRole('link', { name: 'Example Trading LLC' })).toHaveAttribute('href', '/tax/clients/12');
      await expect(board.getByRole('link', { name: 'Open return' })).toHaveAttribute('href', '/tax/returns/72');
      if (!phone) await expectStickyTable(page, 'Daily tasks');

      await board.getByRole('checkbox', { name: 'Select Call example client about the missing W-2' }).check();
      await page.getByRole('button', { name: 'Copy to another date' }).click();
      await expectFooterOnScreen(page, 'Copy 1 task to another date', 'Copy tasks', viewport.height);
      await page.getByRole('dialog', { name: 'Copy 1 task to another date' }).getByRole('button', { name: 'Copy tasks' }).click();
      await expect(page.getByText(/Copied 1 task to/)).toBeVisible();
      expect(state.daily.map((task) => task.task_date)).toEqual([today, addDays(today, 1)]);
      await page.getByRole('button', { name: /Go to/ }).click();
      await expect(page).toHaveURL(new RegExp(`date=${addDays(today, 1)}`));
      await expect(board.getByText('Call example client about the missing W-2', { exact: true })).toBeVisible();
      await page.reload();
      await expect(board.getByText('Call example client about the missing W-2', { exact: true })).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page)).toEqual([]);
    });

    test('J2: a numbered TR transmittal linked to the return is created, downloaded as a PDF file and marked sent', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/transmittals');
      await expect(page.getByRole('heading', { name: 'Transmittals', exact: true })).toBeVisible();
      await page.getByRole('button', { name: 'New transmittal' }).click();
      await expectFooterOnScreen(page, 'New transmittal', 'Create draft', viewport.height);
      const dialog = page.getByRole('dialog', { name: 'New transmittal' });
      await dialog.getByRole('combobox', { name: /^Client/ }).click();
      await page.getByRole('option', { name: 'Example Trading LLC' }).click();
      await dialog.getByLabel('Return (optional)').selectOption('72');
      await dialog.getByLabel('Name', { exact: true }).fill('2026 Form 1120 (signed copy)');
      await dialog.getByRole('button', { name: 'Create draft' }).click();
      await expect(page.getByRole('heading', { name: 'TR-2026-0001' })).toBeVisible();
      await expect(page.getByRole('link', { name: '2026 Business · Form 1120' })).toHaveAttribute('href', '/tax/returns/72');
      expect(state.transmittals[0]).toMatchObject({ tax_return_id: 72, items: [{ kind: 'document', title: '2026 Form 1120 (signed copy)', quantity: 1 }] });

      const downloadPromise = page.waitForEvent('download');
      await page.getByRole('button', { name: 'Download PDF' }).click();
      const download = await downloadPromise;
      expect(download.suggestedFilename()).toBe('TR-2026-0001.pdf');
      expect(download.url()).toMatch(/^blob:/);

      await page.getByRole('button', { name: 'Mark as sent' }).click();
      await page.getByRole('dialog', { name: 'Mark TR-2026-0001 as sent?' }).getByRole('button', { name: 'Mark as sent' }).click();
      await expect(page.getByText(/is marked sent. Its contents are now locked/)).toBeVisible();
      await expect(page.getByRole('button', { name: 'Edit' })).toHaveCount(0);
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page)).toEqual([]);

      await page.getByRole('link', { name: 'All transmittals' }).click();
      if (!phone) await expectStickyTable(page, 'Transmittals');
      await expect((phone ? page.getByRole('list', { name: 'Transmittals' }) : page.getByRole('table', { name: 'Transmittals' })).getByText('TR-2026-0001')).toBeVisible();
    });

    test('J3: a Tax admin filters refused attempts in the Tax audit log and exports it as a recorded download', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/audit-logs');
      await expect(page.getByRole('heading', { name: 'Tax audit log' })).toBeVisible();
      if (!phone) {
        await expect(page.getByRole('columnheader', { name: 'When', exact: true })).toBeVisible();
        await expectStickyTable(page, 'Audit entries');
      }
      const entries = phone ? page.getByRole('list', { name: 'Audit entries' }) : page.getByRole('table', { name: 'Audit entries' });
      await expect(entries.getByText('Downloaded transmittal PDF')).toBeVisible();
      await page.getByRole('button', { name: 'Refused attempts' }).click();
      await expect(page).toHaveURL(/outcome=denied/);
      await expect(entries.getByText('Tax admin role required')).toBeVisible();
      await expect(entries.getByText('Downloaded transmittal PDF')).toHaveCount(0);
      await expect.poll(() => state.requests.some((entry) => entry.startsWith('GET /tax_practice/audit_logs?') && entry.includes('outcome=denied'))).toBe(true);

      const downloadPromise = page.waitForEvent('download');
      await page.getByRole('button', { name: 'Export CSV' }).click();
      const download = await downloadPromise;
      expect(download.suggestedFilename()).toBe('tax-audit-log-20261208-1015-chst.csv');
      await expect(page.getByText(/The export itself is now in the audit log/)).toBeVisible();
      await expect.poll(() => state.requests.some((entry) => entry.startsWith('GET /tax_practice/audit_logs/export?') && entry.includes('outcome=denied') && entry.includes('export_format=csv'))).toBe(true);
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page)).toEqual([]);
    });

    test('J3: Tax employees see no audit log tab and an admin-only notice, with no audit log request', async ({ page }) => {
      const state = await mockApi(page, { taxRole: 'employee' });
      await page.goto('/tax/transmittals');
      if (phone) await page.getByRole('button', { name: /open navigation/i }).click();
      const more = page.getByRole('navigation', { name: 'Main menu' }).getByRole('group', { name: 'More', exact: true });
      await expect(more.getByRole('link', { name: 'Transmittals' })).toBeVisible();
      await expect(more.getByRole('link', { name: 'Audit log' })).toHaveCount(0);
      await expect(more.getByRole('link', { name: 'Practice settings' })).toHaveCount(0);
      await page.goto('/tax/audit-logs');
      await expect(page.getByRole('heading', { name: 'This page is for Tax admins' })).toBeVisible();
      await expect(page.getByRole('button', { name: /Export/ })).toHaveCount(0);
      expect(state.requests.filter((entry) => entry.includes('/audit_logs'))).toEqual([]);
      expect(await horizontalOverflow(page)).toBe(0);

      await page.goto('/tax/settings');
      await expect(page.getByRole('heading', { name: 'This page is for Tax admins' })).toBeVisible();
      expect(state.requests.filter((entry) => entry.includes('/settings'))).toEqual([]);
    });

    test('J3: Payroll-only staff can’t open Tax transmittals and no Tax request is sent', async ({ page }) => {
      const state = await mockApi(page, { taxStaff: false });
      await page.goto('/tax/transmittals');
      await expect(page.getByRole('heading', { name: 'You don’t have Tax Practice access yet' })).toBeVisible();
      await expect(page.getByText('TR-2026')).toHaveCount(0);
      expect(state.requests).toEqual([]);
      expect(await horizontalOverflow(page)).toBe(0);
    });
  });
}

import { expect, test, type Page, type Route } from '@playwright/test';

// Piece 2e, then p2.49: a view-only login can message the firm in words, and
// is offered nothing else the server refuses it. The firm's phone and email
// stay beside Messages. Every API call is mocked with a made-up firm and restaurant.
//
// The sweep opens every client page as a view-only login (the sidebar's own
// links included, so a new page is covered too) and fails on any control the
// server refuses a viewer: a message box outside Messages, a file picker, or a
// button that sends, saves, uploads, approves or changes something.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to evidence/view-only-access/
// (CAPTURE_PREFIX=before- with this spec run against main's screens only
// takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/view-only-access';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';
const COMPANY = 'Harbor Finch Kitchen';
const PHONE = '(671) 555-0142';
const EMAIL = 'payroll@tasa-books.example';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

type Level = 'viewer' | 'manager';
type Contact = { support_phone: string | null; support_email: string | null };
const BOTH: Contact = { support_phone: PHONE, support_email: EMAIL };
const NONE: Contact = { support_phone: null, support_email: null };

const company = (level: Level, practice = false) => ({
  id: 97, organization_id: 4, organization_name: FIRM, name: COMPANY, active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['manual_entry'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  client_payroll_approval_required: true, client_view_only: level === 'viewer', employee_portal_enabled: true,
  // The server sends a viewer workspace_can_write: false (CompaniesController#company_write_allowed?).
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: level !== 'viewer', workspace_write_permissions: null,
  // A practice copy: the client's own sandbox, where a manager may edit employee details.
  ...(practice ? { payroll_environment: 'migration_rehearsal', test_workspace: true, test_workspace_purpose: 'sandbox', practice_portal: true } : {}),
});

const review = {
  id: 91, revision: 2, status: 'pending', published_at: '2026-12-29T01:30:00Z', checksum_short: 'aaaaaaaaaaaa',
  acknowledgement: 'I approve this exact payroll review revision for processing.', notification_status: null,
};
const payPeriod = (level: Level) => ({
  id: 702, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31',
  status: 'approved', run_purpose: 'regular', employee_count: 2, total_gross: '2120.00', total_net: '1790.00',
  client_payroll_approval_required: true, payroll_review: review, payroll_review_history: [review],
  can_decide_payroll_review: level === 'manager', payroll_items: [],
});
const listRow = {
  key: 'native:702', record_type: 'native', id: 702, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31',
  status: 'approved', client_review_status: 'pending', can_decide_payroll_review: false, run_purpose: 'regular', employee_count: 2,
  total_gross: '2120.00', total_net: '1790.00', source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone payroll', locked: true },
};
// A payday with no conversation yet: main invites "Start this period's conversation".
const filesPeriod = {
  ref: '9', id: 9, start_date: '2026-12-14', end_date: '2026-12-27', label: '', pay_date: '2026-12-31', accepts_files: true, opens_on: '2026-12-27',
  status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: true, current_revision: null, last_submitted_at: null,
  status_changed_at: null, review_pay_period_id: null, client_payroll_status: null, client_state: 'waiting_for_files', pay_date_expected: false,
  thread_id: null, schedule_note: '', allowed_actions: ['submit', 'message'], drafts: [], history: [], standing_changes: [], submissions: [],
};
const request = {
  id: 3, thread_id: 8, title: 'Rosa’s Dec 20 timesheet', category: 'payroll_source', employee_id: 801, employee_name: 'Rosa Taitano',
  payroll_submission_period_label: 'Dec 14–27, 2026', due_on: '2026-12-29', status: 'requested', status_label: 'Waiting for the file',
  created_at: '2026-12-28T00:00:00Z', lock_version: 0,
};
const thread = {
  id: 8, company_id: 97, subject: 'Why is Rosa’s overtime high?', status: 'open', created_by_id: 51, created_by_name: 'Wren Example',
  unread: false, open_file_request_count: 1, created_at: '2026-12-28T00:00:00Z', updated_at: '2026-12-28T01:00:00Z',
  messages: [
    { id: 9, thread_id: 8, body: 'Rosa shows 12 overtime hours. Can you check her Dec 20 shift?', author_id: 51, author_name: 'Wren Example',
      author_audience: 'client', created_at: '2026-12-28T00:00:00Z' },
    { id: 10, thread_id: 8, kind: 'file_request', body: 'Please send her timesheet for Dec 20.', author_name: 'Tess Example',
      author_audience: 'staff', created_at: '2026-12-28T01:00:00Z', file_request: request },
  ],
};
// A conversation with no file request: nothing to answer, so its footer is where who to call goes.
const quietThread = {
  id: 12, company_id: 97, subject: 'Is the Dec 31 pay date firm?', status: 'open', created_by_id: 51, created_by_name: 'Wren Example',
  unread: false, open_file_request_count: 0, created_at: '2026-12-27T00:00:00Z', updated_at: '2026-12-27T01:00:00Z',
  messages: [
    { id: 13, thread_id: 12, body: 'Is Dec 31 still the pay date with the holiday?', author_id: 51, author_name: 'Wren Example',
      author_audience: 'client', created_at: '2026-12-27T00:00:00Z' },
    { id: 14, thread_id: 12, body: 'Yes, Dec 31 stays.', author_name: 'Tess Example', author_audience: 'staff', created_at: '2026-12-27T01:00:00Z' },
  ],
};
const employee = {
  id: 801, first_name: 'Rosa', last_name: 'Taitano', full_name: 'Rosa Taitano', employment_type: 'hourly', status: 'active',
  pay_rate: '14.00', pay_frequency: 'biweekly', payment_method: 'paper_check', department_id: null, company_id: 97, hire_date: '2025-03-01',
};
const document = {
  id: 4, title: 'December timesheets', category: 'payroll_source', file_name: 'december.txt', content_type: 'text/plain', file_size: 33,
  uploaded_by_id: 51, uploaded_by_name: 'Wren Example', visible_to_client: true, shared_by_staff: false, created_at: '2026-12-28T01:00:00Z',
  preview_status: 'not_required', preview_available: true,
};
const changeRequest = {
  id: 31, employee_name: 'Rosa Taitano', status: 'pending', request_kind: 'update', requested_by_name: 'Wren Example',
  created_at: '2026-12-27T01:00:00Z', request_notes: 'New address.', review_notes: null,
  original_values: { address_line1: '1 Old Road' }, proposed_changes: { address_line1: '2 New Road' },
};

async function mockClient(page: Page, { level = 'viewer', contact = BOTH, practice = false }: { level?: Level; contact?: Contact; practice?: boolean } = {}): Promise<void> {
  // Anything else a screen loads answers empty.
  await page.route('**/api/v1/**', (route) => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', (route) => json(route, { user: {
    id: level === 'viewer' ? 52 : 51, email: `${level}@harborfinch.example`, name: level === 'viewer' ? 'Ola Example' : 'Wren Example',
    role: 'client', client_access_level: level, organization_id: 4, organization_name: FIRM, company_id: 97, company_name: COMPANY,
    home_company_id: 97, assigned_company_ids: [97], capabilities: [], company_capabilities: { 97: [] },
  }, roles: { staff: false, client: true, employee_links_count: 0 } }));
  await page.route('**/api/v1/companies', (route) => json(route, {
    companies: [company(level, practice)], can_manage_clients: false, can_view_client_management: false, can_switch_company: false,
    billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/firm_contact', (route) => json(route, { firm_name: FIRM, company_name: COMPANY, ...contact }));
  await page.route('**/api/v1/client/pay_periods**', (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/client/pay_periods')) {
      return json(route, { pay_periods: [listRow], meta: { current_page: 1, per_page: 100, total_count: 1, total_pages: 1, statuses: {}, sources: {}, years: [2026] } });
    }
    if (path.endsWith('/client/pay_periods/702')) return json(route, { pay_period: payPeriod(level) });
    return json(route, { error: 'Not found' }, 404);
  });
  await page.route('**/api/v1/client/payroll_submission_periods', (route) => json(route, { data: [filesPeriod], meta: { derives_from_schedule: true } }));
  await page.route('**/api/v1/client/payroll_submission_periods/*', (route) => json(route, { data: filesPeriod }));
  await page.route('**/api/v1/client/portal_threads**', (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/unread_count')) return json(route, { count: 0 });
    if (path.endsWith('/client/portal_threads')) return json(route, { data: [thread, quietThread], meta: { total_count: 2 } });
    return json(route, { data: /\/portal_threads\/12(\/|$)/.test(path) ? quietThread : thread });
  });
  await page.route('**/api/v1/client/documents**', (route) => json(route, { data: [document], meta: { total_count: 1 } }));
  await page.route(/\/api\/v1\/client\/employees(\?.*)?$/, (route) => json(route, { data: [employee], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 } }));
  await page.route('**/api/v1/client/employee_change_requests**', (route) =>
    json(route, new URL(route.request().url()).pathname.endsWith('/31') ? { data: changeRequest } : { data: practice ? [] : [changeRequest] }));
  await page.route('**/api/v1/client/employees/801', (route) => json(route, { data: employee }));
  await page.route('**/api/v1/client/pay_stubs/employee/801', (route) => json(route, { pay_stubs: [] }));
  // A practice copy here starts empty, so the sweep also reads the empty states.
  await page.route('**/api/v1/client/departments**', (route) => json(route, { data: practice ? [] : [{ id: 3, company_id: 97, name: 'Kitchen', active: true,
    employee_count: 1, created_at: '2026-01-01T00:00:00Z', updated_at: '2026-01-01T00:00:00Z' }] }));
  // The rest answer the way the server answers a viewer: read flags off.
  const viewer = level === 'viewer';
  await page.route('**/api/v1/client/forms_tracker/97', (route) => json(route, { data: {
    company_id: 97, rows: [{ employee_id: 801, name: 'Rosa Taitano', form: 'w4', status: 'missing', status_label: 'Missing', due_on: null,
      next_action: 'Send W-4 invite, print a code, sign in person, or upload paper', request_line: null, has_email: true, masked_email: 'r••••@example.test',
      app_state: 'not_invited', no_email: false, never_received: false, redo_needed: false, send_block: null, open_request_on: null,
      default_selected: false, wording: 'please_complete', search: null }],
    counts: { w4: 1, w9: 0, missing: 1, no_email: 0, never_received: 0, redo_needed: 0, open_request: 0, by_status: {} },
    setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: true, online_w4_open: false, w4_form_year: 2027,
    max_batch_size: 50, daily_remaining: 200,
    permissions: { view_only: viewer, can_send: !viewer, can_record_search: !viewer, can_change_setting: !viewer, can_print_codes: false, staff: false },
  } }));
  await page.route('**/api/v1/client/employee_app_rollout/97', (route) => json(route, { data: {
    enabled: true, can_manage_invites: !viewer, can_print_codes: false, max_wave_size: 25, max_batch_size: 5000,
    counts: { ready_to_invite: 1, invited: 0, active: 0, needs_contact_details: 0, locked: 0, former: 0 },
    candidates: [], todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }, lock_alert: null,
    people: [{ id: 801, name: 'Rosa Taitano', email: 'rosa@example.test', contact_revision: '2026-12-01T00:00:00Z', state: 'not_invited',
      access_id: null, email_problem: null, email_review_required: false, invite_expires_at: null, invite_expired: false, invite_delivery: null,
      reset_pending: false, can_invite: !viewer, can_resend: false, needs_attention: false, own_record: false }],
    invite_batch: null,
  } }));
  await page.route('**/api/v1/client/employee_app_settings**', (route) => json(route, { data: {
    company_id: 97, company_name: COMPANY, branding: { display_name: null, app_name: null, primary_color: null, accent_color: null,
      show_main_phone: true, logo: null, external_logo_url: null },
    main_phone: null, subdomain: { slug: 'harborfinch', host: 'harborfinch.example.test' }, help_contacts: [], max_help_contacts: 5, logo_limits: { max_bytes: 1048576, content_types: ['image/png'] },
    can_edit: !viewer,
  } }));
  await page.route('**/api/v1/client/support_access_logs**', (route) => json(route, { events: [] }));
  await page.route('**/api/v1/release_notes', (route) => json(route, { release_notes: [], earlier_changes: [], unread_count: 0,
    pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 0, has_more: false } }));
  await page.route('**/api/v1/release_notes?**', (route) => json(route, { release_notes: [], earlier_changes: [], unread_count: 0,
    pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 0, has_more: false } }));
  await page.route('**/api/v1/notification_settings', (route) => json(route, { data: {
    email_delivery_enabled: true, digest_time_label: '5:00 PM Guam time', recent_alerts: [],
    categories: [{ key: 'portal_replies', label: 'Replies from your payroll team', description: 'When the firm writes back.',
      delivery_mode: 'immediate', default_mode: 'immediate' }],
  } }));
}

// Names of controls that change something, which the server refuses a viewer.
const WRITE_CONTROL = new RegExp('^(new conversation|hide new conversation|start conversation|send( message| the file| requested files| payroll files| it)?|reply|'
  + 'write a message instead|upload.*|choose (the )?file|add( .*)?|new( .*)?|save( .*)?|approve( .*)?|request changes|request a change|ask for a login change|'
  + 'delete|remove|archive|edit( .*)?|invite( .+)?|terminate|rehire|someone.s leaving|mark (as )?resolved|resolve|reopen|ask again|withdraw|accept|'
  + 'send .*files.*)$', 'i');
// On Messages a viewer writes and sends words, so these are theirs there.
const MESSAGE_CONTROL = /^control "(new conversation|hide new conversation|send)"$|^textarea box$/i;
// Words that invite a viewer to do what only a manager can.
const INVITATION = new RegExp([
  'send a file your payroll team asked for', 'Write a message or attach', 'You send the file below',
  // Page descriptions and empty states that tell a viewer to do the work.
  'Send timesheets', 'Manage employees', 'Upload and store', "Manage your company's departments", 'Get started by creating',
  'To ask for a change', 'When you add an employee', 'Review address requests', 'Add and update employee', 'Store company and employee',
].join('|'));
// The viewer's own preferences and sign-in, which the server lets them change.
const OWN_SETTINGS = ['/app/notifications', '/app/account-security'];

async function refusedControls(page: Page): Promise<string[]> {
  return page.evaluate((source) => {
    const pattern = new RegExp(source, 'i');
    const visible = (node: Element) => {
      const box = (node as HTMLElement).getBoundingClientRect();
      const style = getComputedStyle(node);
      return box.width > 0 && box.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
    };
    const name = (node: Element) => (node.getAttribute('aria-label') || (node as HTMLElement).innerText || '').replace(/\s+/g, ' ').trim();
    const found: string[] = [];
    for (const node of Array.from(document.querySelectorAll('main button, main a, main [role="button"], header button, header a'))) {
      if (!visible(node) || (node as HTMLButtonElement).disabled) continue;
      const label = name(node);
      if (pattern.test(label)) found.push(`control "${label}"`);
    }
    for (const node of Array.from(document.querySelectorAll('main textarea, main [contenteditable="true"], main input[type="file"]'))) {
      // A hidden file input opens from a button, which is caught above when it's enabled.
      if (node instanceof HTMLInputElement && (node.disabled || !visible(node))) continue;
      if ((node as HTMLTextAreaElement).disabled) continue;
      if (visible(node)) found.push(node instanceof HTMLInputElement ? 'file picker' : `${node.tagName.toLowerCase()} box`);
    }
    return found;
  }, WRITE_CONTROL.source);
}

const CLIENT_PAGES = [
  '/app', '/messages', '/messages?thread_id=8', '/documents', '/change-requests', '/reports', '/missing-check', '/payroll-files', '/payroll-files/9',
  '/companies/97/pay-runs', '/companies/97/pay-runs/702', '/companies/97/employees', '/companies/97/employees/801',
  '/companies/97/employees/contact-details', '/companies/97/employees/forms', '/departments', '/companies/97/policies',
  '/companies/97/credentials', '/companies/97/employee-app', '/companies/97/employee-app/rollout', '/companies/97/employee-app/status',
  '/companies/97/website', '/support-access', '/team-access', '/app/whats-new', '/app/notifications', '/app/account-security',
];

async function sidebarLinks(page: Page): Promise<string[]> {
  const desktop = page.locator('aside, nav').first();
  await desktop.waitFor();
  const hrefs = await page.locator('nav a[href^="/"], aside a[href^="/"]').evaluateAll((links) =>
    links.map((link) => link.getAttribute('href') ?? ''));
  return hrefs.filter((href) => href && !href.startsWith('/login'));
}

test.describe('A view-only login is never offered what the server refuses', () => {
  test.use({ viewport: { width: 1280, height: 900 }, timezoneId: 'Pacific/Guam', colorScheme: 'light' });
  test.skip(!after, 'Main still offers these; the before run only takes pictures.');

  for (const practice of [false, true]) test(`every client page, including every sidebar link${practice ? ', on a practice copy' : ''}`, async ({ page }) => {
    test.setTimeout(240_000);
    await mockClient(page, { practice });
    await page.goto('/app');
    await expect(page.getByText(`Your login can look and send messages, but not change anything. A manager at ${COMPANY} can.`)).toBeVisible();
    const pages = Array.from(new Set([...CLIENT_PAGES, ...(await sidebarLinks(page))]));
    expect(pages.length).toBeGreaterThan(CLIENT_PAGES.length - 1);

    const problems: string[] = [];
    let crash = '';
    page.on('pageerror', (error) => { crash ||= error.message; });
    page.on('console', (message) => { if (message.type() === 'error' && !/Failed to load resource|WebSocket/.test(message.text())) crash ||= message.text().slice(0, 300); });
    for (const path of pages) {
      crash = '';
      await page.goto(path);
      await page.waitForLoadState('networkidle');
      // A page that didn't open proves nothing: it fails the sweep too.
      if (!(await page.locator('main').isVisible()) || await page.getByRole('heading', { name: 'Something went wrong' }).isVisible()) {
        const shown = (await page.locator('body').innerText()).replace(/\s+/g, ' ').slice(0, 200);
        problems.push(`${path}: did not open${crash ? ` (${crash})` : ''} [${shown}]`);
        continue;
      }
      const text = await page.locator('main').innerText();
      const invitation = text.match(INVITATION);
      if (invitation) problems.push(`${path}: says "${invitation[0]}"`);
      if (process.env.DUMP_CONTROLS === '1') {
        const names = await page.locator('main').evaluate((main) => Array.from(main.querySelectorAll('button, a, input, select, textarea'))
          .filter((node) => (node as HTMLElement).offsetParent !== null && !(node as HTMLButtonElement).disabled)
          .map((node) => `${node.tagName.toLowerCase()}:${(node.getAttribute('aria-label') || (node as HTMLElement).innerText || node.getAttribute('placeholder') || node.getAttribute('type') || '').replace(/\s+/g, ' ').trim().slice(0, 60)}`));
        console.log(`CONTROLS ${path} :: ${Array.from(new Set(names)).join(' | ')}`);
      }
      if (OWN_SETTINGS.some((own) => path.startsWith(own))) continue;
      for (const control of await refusedControls(page)) {
        if (path.startsWith('/messages') && MESSAGE_CONTROL.test(control)) continue;
        problems.push(`${path}: ${control}`);
      }
    }
    expect(problems, problems.join('\n')).toEqual([]);
  });
});

for (const viewport of VIEWPORTS) {
  test.describe(`Who to call at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });
    const phone = viewport.width < 1024;

    async function expectContact(scope: ReturnType<Page['locator']>): Promise<void> {
      await expect(scope.getByText(PHONE)).toBeVisible();
      await expect(scope.getByText(EMAIL)).toBeVisible();
      await expect(scope.getByRole('link', { name: `Call ${FIRM}` })).toHaveAttribute('href', 'tel:6715550142');
      await expect(scope.getByRole('link', { name: `Email ${FIRM}` })).toHaveAttribute('href', `mailto:${EMAIL}`);
    }

    test('a viewer starts a conversation and answers one by keyboard, in words only', async ({ page }) => {
      const sent: { path: string; body: Record<string, unknown> }[] = [];
      await mockClient(page);
      await page.route('**/api/v1/client/portal_threads**', async (route) => {
        if (route.request().method() !== 'POST' || /mark_read/.test(route.request().url())) return route.fallback();
        sent.push({ path: new URL(route.request().url()).pathname, body: route.request().postDataJSON() as Record<string, unknown> });
        return json(route, { data: quietThread }, 201);
      });
      await page.goto('/messages');
      await expect(page.getByRole('button', { name: /Why is Rosa’s overtime high/ }).first()).toBeVisible();
      await shot(page, 'viewer-messages', viewport.width);
      if (after) {
        // Said once, at the top: what this login can do, and who does the rest.
        await expect(page.getByText(/can look and send messages, but not change anything/)).toHaveCount(1);
        await expect(page.getByText('Ask a question or reply. A manager at your company sends any files.')).toBeVisible();
        await expectContact(page.getByTestId('who-to-call'));
        if (phone) {
          await page.getByRole('button', { name: 'New conversation' }).focus();
          await page.keyboard.press('Enter');
        }
        const form = page.locator('#portal-new-conversation');
        const box = form.getByRole('textbox', { name: /^Message / });
        await box.focus();
        await page.keyboard.type('Is the office open on Friday?');
        await expect(form.getByRole('button', { name: /attach|file/i })).toHaveCount(0);
        await shot(page, 'viewer-new-message', viewport.width);
        await page.keyboard.press('Tab');
        await expect(form.getByRole('button', { name: 'Send', exact: true })).toBeFocused();
        await page.keyboard.press('Enter');
        await expect.poll(() => sent.length).toBe(1);
        expect(sent[0]).toMatchObject({ path: '/api/v1/client/portal_threads', body: { body: 'Is the office open on Friday?' } });

        await page.goto('/messages?thread_id=12');
        await expect(page.getByText('Yes, Dec 31 stays.')).toBeVisible();
        const reply = page.getByPlaceholder(/^Reply /);
        await reply.focus();
        await page.keyboard.type('Thank you.');
        await shot(page, 'viewer-conversation', viewport.width);
        await page.keyboard.press('Tab');
        await page.keyboard.press('Enter');
        await expect.poll(() => sent.length).toBe(2);
        expect(sent[1]).toMatchObject({ path: '/api/v1/client/portal_threads/12/messages', body: { body: 'Thank you.' } });
        for (const { body } of sent) expect(body).not.toHaveProperty('document_ids');
        expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      } else {
        await page.getByRole('button', { name: /Is the Dec 31 pay date firm/ }).first().click();
        await expect(page.getByText('Yes, Dec 31 stays.')).toBeVisible();
        await shot(page, 'viewer-conversation', viewport.width);
      }
    });

    test('a viewer reads a file request: a manager sends the file, the viewer can still answer in words', async ({ page }) => {
      await mockClient(page);
      await page.goto('/messages?thread_id=8');
      const card = page.getByRole('region', { name: /File request: Rosa’s Dec 20 timesheet/ });
      await expect(card).toBeVisible();
      if (after) {
        await expect(card.getByText(`A manager at ${COMPANY} sends requested files.`)).toBeVisible();
        await expect(page.getByPlaceholder(/^Reply /)).toBeVisible();
        await expect(page.locator('main input[type="file"]')).toHaveCount(0);
        await expect(page.getByRole('button', { name: /Choose the file|Send the file|Upload and attach|Choose existing file/ })).toHaveCount(0);
      }
      await card.scrollIntoViewIfNeeded();
      await shot(page, 'viewer-file-request', viewport.width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    });

    test('a viewer’s payday page and draft payroll lead to a message, never to approving', async ({ page }) => {
      await mockClient(page);
      await page.goto('/payroll-files/9');
      const messages = page.locator('section[aria-labelledby="period-conversation-link"]');
      await expect(messages).toBeVisible();
      await messages.scrollIntoViewIfNeeded();
      await shot(page, 'viewer-payday', viewport.width);
      if (after) {
        await messages.getByRole('link', { name: /Start this period’s conversation in Messages/ }).click();
        await expect(page).toHaveURL(/\/messages\?/);
        await expect(page.locator('#portal-new-conversation').getByRole('textbox', { name: /^Message / })).toBeVisible();
      }

      await page.goto('/companies/97/pay-runs/702');
      await expect(page.getByRole('heading', { name: 'Draft payroll' })).toBeVisible();
      if (after) {
        await expect(page.getByText(`A manager at ${COMPANY} approves this payroll or asks for a change.`)).toBeVisible();
        await expect(page.getByRole('link', { name: `Send ${FIRM} a message` })).toHaveAttribute('href', /^\/messages/);
        await expect(page.getByRole('button', { name: /Approve this payroll|Request changes/ })).toHaveCount(0);
      }
      await page.getByRole('heading', { name: 'Draft payroll' }).scrollIntoViewIfNeeded();
      await shot(page, 'viewer-draft-payroll', viewport.width);
      if (phone) expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    });

    test('a manager still writes in Messages, with the phone and email small, for when it’s urgent', async ({ page }) => {
      await mockClient(page, { level: 'manager' });
      await page.goto('/messages');
      await expect(page.getByRole('button', { name: /Why is Rosa’s overtime high/ }).first()).toBeVisible();
      if (after) {
        const line = page.getByTestId('who-to-call');
        await expect(line).toHaveCount(1);
        await expect(line).toContainText(`Urgent? Call or email ${FIRM}:`);
        await expectContact(line);
        await expect(page.getByText(/but not change anything/)).toHaveCount(0);
        // The new-message form has its own Send (the reply box has another).
        if (!phone) {
          const newMessage = page.locator('#portal-new-conversation');
          await expect(newMessage.getByRole('textbox', { name: /^Message / })).toBeVisible();
          await expect(newMessage.getByRole('button', { name: 'Send', exact: true })).toBeVisible();
        }
      }
      await shot(page, 'manager-messages', viewport.width);

      await page.goto('/payroll-files/9');
      await expect(page.getByText(/Start this period’s conversation in Messages/)).toBeVisible();
      if (after) await expect(page.getByTestId('who-to-call')).toHaveCount(0);
    });
  });
}

// The firm's own settings: who sees the number, the one reminder when there is
// none, and saving it. New in this change, so there is no "before" picture.
async function mockFirmAdmin(page: Page, saved: Record<string, unknown>[]): Promise<void> {
  let contact: Contact = NONE;
  await page.route('**/api/v1/**', (route) => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 } }));
  await page.route('**/api/v1/auth/me', (route) => json(route, { user: {
    id: 61, email: 'owner@tasa-books.example', name: 'Example Firm Admin', role: 'org_admin', organization_id: 4, organization_name: FIRM,
    company_id: 97, company_name: COMPANY, assigned_company_ids: [97],
    capabilities: ['payroll_operations', 'manage_organization', 'manage_organization_modules', 'manage_client_administration', 'manage_client_configuration'],
    company_capabilities: {},
  }, roles: { staff: true, client: false, employee_links_count: 0 } }));
  await page.route('**/api/v1/companies', (route) => json(route, {
    companies: [{ id: 97, name: COMPANY, pay_frequency: 'biweekly', active: true, payroll_environment: 'live', demo: false, organization_id: 4, organization_name: FIRM }],
    current_company_id: 97, can_switch_company: true, can_manage_clients: true, can_view_client_management: true,
  }));
  await page.route('**/api/v1/admin/platform/catalog', (route) => json(route, {
    modules: { version: 1, modules: [], switches: [] },
    plans: { version: 1, plans: [], default_plan_key: 'base', company_addons: [], organization_addons: [] },
    enforcement_modes: ['advisory', 'enforced'], payer_types: ['firm', 'client'], organization_limit_keys: [], company_limit_keys: [],
  }));
  await page.route('**/api/v1/admin/organizations/4/entitlements', (route) => json(route, {
    organization_id: 4, organization_name: FIRM, legacy: false, version: 1, effective_on: '2026-12-01', enforcement_mode: 'advisory',
    enabled_module_keys: [], module_keys: [], implied_module_keys: [], seasonal_seats_active_until: null,
    limits: { client_limit: null, staff_seat_limit: null, seasonal_seat_limit: 0, custom_domain_limit: 1 },
    capacity: {
      live_payroll_clients: { count: 1, limit: null, unlimited: true, over_limit: false },
      staff_seats: { count: 2, regular_limit: null, seasonal_limit: 0, seasonal_seats_active_until: null, seasonal_boost_active: false, capacity: null, unlimited: true, over_limit: false },
      custom_domain_limit: 1,
    },
    companies: [],
  }));
  await page.route('**/api/v1/admin/organizations/4/module_switches**', (route) => json(route, {
    organization_id: 4, organization_name: FIRM, enforcement_mode: 'advisory', module_switches: [],
  }));
  await page.route('**/api/v1/admin/organizations/4/config_defaults', (route) => json(route, {
    organization_id: 4, organization_name: FIRM, as_of: '2026-12-31', current_version: null, effective: null,
    scheduled: [], history: [], catalog: { version: 1, options: [], provenance_labels: [] }, inheriting_company_count: 0,
  }));
  await page.route('**/api/v1/admin/organizations/4/support_contact', async (route) => {
    if (route.request().method() === 'PATCH') {
      const input = route.request().postDataJSON() as Contact;
      saved.push({ ...input, organization: route.request().headers()['x-organization-id'] });
      contact = input;
    }
    await json(route, { organization_id: 4, organization_name: FIRM, ...contact });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`The firm sets who clients call at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });
    test.skip(!after, 'New in this change; main has no such setting.');

    test('a firm admin is reminded once that clients have no number, then saves a phone and email', async ({ page }) => {
      const saved: Record<string, unknown>[] = [];
      await mockFirmAdmin(page, saved);
      await page.goto('/settings/organization-package');
      const reminder = page.getByText('Your clients have no number to call.');
      await expect(reminder).toHaveCount(1);
      await expect(reminder).toBeVisible();
      await shot(page, 'firm-settings-reminder', viewport.width);

      await page.getByRole('link', { name: 'Add them under Who clients call' }).click();
      await expect(page).toHaveURL(/tab=client-contact/);
      await expect(page.getByText(/see beside Messages, for urgent questions/)).toBeVisible();
      await page.getByLabel('Phone number').fill(PHONE);
      await page.getByLabel('Email').fill(EMAIL);
      await page.getByRole('button', { name: 'Save' }).click();
      await expect(page.getByText(/Saved\. Your clients see this phone number and email/)).toBeVisible();
      expect(saved).toEqual([{ support_phone: PHONE, support_email: EMAIL, expected: { support_phone: null, support_email: null }, organization: '4' }]);
      await expect(page.getByText('Your clients have no number to call.')).toHaveCount(0);
      // Let the toast finish sliding in, so the picture isn't half faded.
      if (process.env.CAPTURE_EVIDENCE === '1') await page.waitForTimeout(800);
      await shot(page, 'firm-settings-saved', viewport.width, true);
    });
  });
}

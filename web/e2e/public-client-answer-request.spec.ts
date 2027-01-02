import { expect, test, type Page, type Route } from '@playwright/test';

// Lane 2b, answering a request from the firm (issue #1578), at 390 and
// 1280 px, every API call mocked with a made-up firm and restaurant. Replays
// round-0 jobs F1 and F2: the home page mentions the request, one upload
// button with Send in view, "did they get it?", and a wrong file sent again.
// The staff side: no file type chosen for them, and Enter never sends.
//
// CAPTURE_EVIDENCE=1 writes screenshots to docs/evidence/client-requests/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/client-requests';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png` });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const doc = (id: number, name: string) => ({
  id, title: name, file_name: name, content_type: 'application/pdf', file_size: 20480, category: 'payroll_source',
  created_at: '2026-12-28T00:30:00Z', visible_to_client: true, shared_by_staff: false, uploaded_by_id: 41,
  preview_status: 'not_required', preview_available: false, scan_status: 'clean',
});

const baseRequest = {
  id: 7, thread_id: 41, title: 'Signed timesheet for the Dec 20 catering shift', category: 'payroll_source', employee_id: null, employee_name: null,
  payroll_submission_period_id: null, payroll_submission_period_label: null, due_on: '2026-12-30', requested_by_name: 'Dafne Example',
  request_message_id: 50, created_at: '2026-12-26T01:00:00Z', lock_version: 0,
};

// What the conversation holds after `sent` files: 0, 1 (sent), 2 (sent again).
function conversation(sent: number) {
  const responses = [
    { id: 51, at: '2026-12-28T00:33:00Z', file: 'timesheet-dec-13.pdf', docId: 301 },
    { id: 52, at: '2026-12-28T00:41:00Z', file: 'timesheet-dec-20.pdf', docId: 302 },
  ].slice(0, sent);
  const last = responses[responses.length - 1];
  const request = {
    ...baseRequest,
    status: sent ? 'responded' : 'requested', status_label: sent ? 'File sent, waiting for Cornerstone' : 'Waiting for the file',
    last_response_message_id: last?.id ?? null, responded_at: last?.at ?? null, responded_by_name: last ? 'Wren Example' : null,
  };
  return {
    id: 41, company_id: 97, subject: 'File request: catering shift', status: 'open', created_by_id: 9, created_by_name: 'Dafne Example',
    unread: false, created_at: '2026-12-26T01:00:00Z', updated_at: last?.at ?? '2026-12-26T01:00:00Z', last_message_at: last?.at ?? '2026-12-26T01:00:00Z',
    open_file_request_count: 1,
    messages: [
      { id: 50, thread_id: 41, kind: 'file_request', body: 'Please send the signed timesheet for the catering shift.', author_id: 9, author_name: 'Dafne Example',
        author_audience: 'staff', created_at: '2026-12-26T01:00:00Z', documents: [], file_request: request },
      ...responses.map(response => ({ id: response.id, thread_id: 41, kind: 'file_response', body: null, author_id: 41, author_name: 'Wren Example',
        author_audience: 'client', created_at: response.at, documents: [doc(response.docId, response.file)], file_request: request })),
    ],
  };
}

async function mockClient(page: Page, state: { sent: number; responses: string[] }): Promise<void> {
  // Anything else the screens load answers empty. Registered first, so the routes below win.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  // The firm's payroll dashboard is off for this client; the request still shows.
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: {
    enabled: false, next_payday: null,
    open_file_requests: state.sent ? [] : [{ id: 7, title: baseRequest.title, due_on: '2026-12-30', thread_id: 41, employee_name: null, payroll_submission_period_label: null, requested_at: baseRequest.created_at }],
  } }));
  await page.route('**/api/v1/client/portal_threads**', route => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/unread_count')) return json(route, { data: { unread_count: 0 } });
    if (path.endsWith('/activity')) return json(route, { data: [], meta: {} });
    if (path.endsWith('/mark_read')) return json(route, { data: conversation(state.sent) });
    if (path.endsWith('/41')) return json(route, { data: conversation(state.sent) });
    return json(route, { data: [conversation(state.sent)], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25, unread_count: 0 } });
  });
  let nextDoc = 301;
  await page.route('**/api/v1/client/documents', route => {
    if (route.request().method() !== 'POST') return json(route, { data: [], meta: {} });
    const id = nextDoc++;
    return json(route, { data: [doc(id, id === 301 ? 'timesheet-dec-13.pdf' : 'timesheet-dec-20.pdf')] }, 201);
  });
  await page.route('**/api/v1/client/portal_file_requests/7/respond', route => {
    state.responses.push(route.request().postData() ?? '');
    state.sent += 1;
    const thread = conversation(state.sent);
    return json(route, { data: thread.messages[0].file_request, message: thread.messages[thread.messages.length - 1] }, 201);
  });
}

const pdf = (name: string) => ({ name, mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') });

for (const viewport of VIEWPORTS) {
  test.describe(`Answer a request at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('the home page names the request; one upload button, Send in view; sent; a wrong file sent again', async ({ page }) => {
      const state = { sent: 0, responses: [] as string[] };
      await mockClient(page, state);

      // F1: the home page mentions the request, by when, with a button to it.
      await page.goto('/app');
      if (after) {
        const card = page.getByRole('region', { name: `${FIRM} asked for a file` });
        await expect(card).toBeVisible();
        await expect(card).toContainText('Needed by Dec 30, 2026');
        await card.scrollIntoViewIfNeeded();
      }
      await expect(page.locator('[data-feedback-portal] [role="alert"]')).toHaveCount(0);
      await shot(page, 'home', viewport.width);

      // The request: one upload button, and Send in view once the file is chosen.
      if (after) {
        await page.getByRole('link', { name: `Send the file: ${baseRequest.title}` }).click();
        await expect(page).toHaveURL(/\/messages\?thread_id=41&request=7/);
      } else {
        await page.goto('/messages?thread_id=41');
        await page.getByRole('button', { name: 'Upload requested file' }).click();
      }
      if (!after) {
        await shot(page, 'answer', viewport.width);
        return;
      }
      const answer = page.getByRole('region', { name: `${FIRM} asked for: ${baseRequest.title}` });
      await expect(answer).toBeVisible();
      await expect(answer.getByRole('heading')).toBeFocused();
      const conversationPane = answer.locator('xpath=../..');
      await expect(conversationPane.getByRole('button', { name: 'Choose the file' })).toHaveCount(1);
      await expect(conversationPane.getByRole('button', { name: /Upload and attach|Choose existing file/ })).toHaveCount(0);
      await answer.locator('input[type="file"]').setInputFiles(pdf('timesheet-dec-13.pdf'));
      const send = answer.getByRole('button', { name: 'Send', exact: true });
      await expect(send).toBeInViewport();
      await shot(page, 'answer', viewport.width);

      // F1, F2: did they get it? Only what the app knows.
      await send.click();
      await expect(answer).toContainText('Sent Dec 28, 10:33 AM Guam time.');
      await expect(answer).not.toContainText(/opened|waiting for Cornerstone/);
      expect(state.responses).toHaveLength(1);
      await answer.scrollIntoViewIfNeeded();
      await shot(page, 'sent', viewport.width);

      // F2: the wrong file. Send a different one; the older one is marked Replaced.
      await answer.getByRole('button', { name: 'Wrong file? Send a different one' }).click();
      await expect(answer).toContainText('The file you send now replaces the one you sent Dec 28, 10:33 AM Guam time.');
      await answer.locator('input[type="file"]').setInputFiles(pdf('timesheet-dec-20.pdf'));
      await expect(answer.getByRole('button', { name: 'Send', exact: true })).toBeInViewport();
      await answer.getByRole('button', { name: 'Send', exact: true }).click();
      await expect(answer).toContainText('Sent Dec 28, 10:41 AM Guam time.');
      const older = page.locator('[data-message-id="51"]');
      await expect(older).toContainText('Replaced');
      await expect(older).toContainText('timesheet-dec-13.pdf');
      await expect(page.locator('[data-message-id="52"]')).not.toContainText('Replaced');
      expect(state.responses).toHaveLength(2);
      await older.scrollIntoViewIfNeeded();
      await shot(page, 'replaced', viewport.width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    });

    test('staff ask for a file: no type chosen for them, and Enter never sends', async ({ page }) => {
      const posts: string[] = [];
      await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25, derives_from_schedule: false }, stats: {} }));
      await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
      await page.route('**/api/v1/auth/me', route => json(route, { user: {
        id: 9, email: 'dafne@tasa.example', name: 'Dafne Example', role: 'accountant', organization_id: 4, organization_name: FIRM,
        company_id: 97, company_name: company.name, assigned_company_ids: [97],
      } }));
      await page.route('**/api/v1/companies', route => json(route, {
        companies: [company], can_manage_clients: true, can_view_client_management: true, can_switch_company: true, billing_company_ids: [], current_company_id: 97,
      }));
      await page.route('**/api/v1/admin/portal_file_requests', route => { posts.push(route.request().postData() ?? ''); return json(route, { error: 'not in this test' }, 500); });

      await page.goto('/companies/97/client-messages');
      await page.getByRole('button', { name: 'Request a file' }).first().click();
      const dialog = page.getByRole('dialog', { name: 'Request a file' });
      await expect(dialog).toBeVisible();
      const type = dialog.getByLabel('Type of file');
      if (after) await expect(type).toHaveValue('');
      await dialog.getByLabel('File needed').fill('Signed timesheet for the Dec 20 catering shift');
      await dialog.getByLabel('File needed').press('Enter');
      if (after) {
        await expect(dialog).toBeVisible();
        expect(posts).toHaveLength(0);
        await dialog.getByRole('button', { name: 'Send request' }).click();
        await expect(dialog.getByText('Choose a file type.')).toBeVisible();
        expect(posts).toHaveLength(0);
      }
      await shot(page, 'staff-request', viewport.width);
    });
  });
}

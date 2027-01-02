// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FormsTracker, FormsTrackerRow } from '@/services/onboarding-forms-api';

const auth = vi.hoisted(() => ({ isClient: true, viewOnly: false }));
const company = vi.hoisted(() => ({ current: { id: 7, name: 'Harbor Synthetic Co' } as Record<string, unknown> }));
const api = vi.hoisted(() => ({
  get: vi.fn(),
  preview: vi.fn(),
  batch: vi.fn(),
  cancelBatch: vi.fn(),
  sendW4Invite: vi.fn(),
  recordSearch: vi.fn(),
  updateSetting: vi.fn(),
  blankForms: vi.fn(),
}));
const stepUp = vi.hoisted(() => ({ send: vi.fn() }));

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isClient: auth.isClient, user: { id: 1 } }) }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeCompany: company.current, activeOrganizationName: company.current.organization_name }),
}));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => auth.viewOnly }));
vi.mock('@/hooks/useLiveRefresh', () => ({ useLiveRefresh: vi.fn() }));
vi.mock('@/lib/useStepUpRequest', () => ({
  useStepUpRequest: () => stepUp.send,
  stepUpErrorMessage: (_body: unknown, fallback: string) => fallback,
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => stepUp.send }));
vi.mock('@/services/onboarding-forms-api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/onboarding-forms-api')>()),
  onboardingFormsApi: () => api,
}));

const { FormsTrackerPage } = await import('./FormsTrackerPage');
const { useLiveRefresh } = await import('@/hooks/useLiveRefresh');

function row(overrides: Partial<FormsTrackerRow>): FormsTrackerRow {
  return {
    employee_id: 1, name: 'Avery Synthetic', form: 'w4', status: 'missing', status_label: 'Missing', due_on: null,
    next_action: 'Send W-4 invite, print a code, sign in person, or upload paper', request_line: null, has_email: true,
    masked_email: 'a••••@example.test', app_state: 'not_invited', no_email: false, never_received: true, redo_needed: false,
    send_block: null, open_request_on: null, default_selected: true, wording: 'please_complete', search: null,
    ...overrides,
  };
}

function tracker(overrides: Partial<FormsTracker> = {}): FormsTracker {
  const rows = [
    row({}),
    row({ employee_id: 2, name: 'Blake Synthetic', status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper',
      never_received: false, default_selected: false, wording: 'optional_update' }),
    row({ employee_id: 3, name: 'Casey Synthetic', has_email: false, masked_email: null, no_email: true, send_block: 'Add email first',
      default_selected: false }),
    row({ employee_id: 4, name: 'Drew Synthetic Contractor', form: 'w9', status: 'missing_no_tin', status_label: 'Missing — no TIN',
      never_received: false, default_selected: false, wording: null, send_block: 'W-9 requests are sent from the employee page' }),
  ];
  return {
    company_id: 7, rows,
    counts: { w4: 3, w9: 1, missing: 3, no_email: 1, never_received: 2, redo_needed: 0, open_request: 0, by_status: {} },
    setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: true, online_w4_open: false, w4_form_year: 2027,
    max_batch_size: 50, daily_remaining: 200,
    permissions: { view_only: false, can_send: true, can_record_search: true, can_change_setting: true, can_print_codes: false, staff: false },
    ...overrides,
  };
}

const reviewer: FormsTracker['permissions'] = {
  view_only: false, can_send: true, can_record_search: true, can_change_setting: true, can_print_codes: false, staff: false,
};

function renderPage() {
  return render(<MemoryRouter><FormsTrackerPage /></MemoryRouter>);
}

describe('FormsTrackerPage', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    auth.isClient = true;
    auth.viewOnly = false;
    company.current = { id: 7, name: 'Harbor Synthetic Co' };
  });
  afterEach(cleanup);

  it('shows statuses, keeps the filters on one scrolling line, and preselects the Missing W-4s', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    renderPage();

    expect(await screen.findByText('Avery Synthetic')).toBeTruthy();
    expect(screen.getByText('On file elsewhere — find or upload the paper')).toBeTruthy();
    const chips = screen.getByTestId('forms-filter-chips');
    const line = within(chips).getByRole('group', { name: 'Filter forms' });
    expect(line.className).toContain('flex-nowrap');
    expect(line.className).toContain('overflow-x-auto');
    expect(within(chips).getByRole('button', { name: /No W-4 ever received\s*2/ })).toBeTruthy();
    expect(screen.getByText(/No W-4 ever received: 2/)).toBeTruthy();
    expect(screen.getByText('1 picked for a W-4 invite')).toBeTruthy();
    expect((screen.getByLabelText('Select Casey Synthetic for a W-4 invite') as HTMLInputElement).disabled).toBe(true);
    expect(screen.getByText(/Online W-4 signing isn't on for this company yet/)).toBeTruthy();
    expect(vi.mocked(useLiveRefresh)).toHaveBeenCalledWith(expect.objectContaining({ intervalMs: 15_000 }));
  });

  it('says when the selection counted in the bar is hidden by the current filter, and Show all brings it back', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Avery Synthetic');
    expect(screen.queryByTestId('hidden-selected-count')).toBeNull();

    // The W-9 tab shows none of the selected W-4 rows: the bar still counts Avery, and says so.
    await user.click(within(screen.getByTestId('forms-filter-chips')).getByRole('button', { name: /^W-9/ }));
    expect(screen.queryByText('Avery Synthetic')).toBeNull();
    expect(screen.getByTestId('hidden-selected-count').textContent).toMatch(/^It isn’t shown in this view\./);

    // Some selected rows visible, some not.
    await user.click(within(screen.getByTestId('forms-filter-chips')).getByRole('button', { name: /^All/ }));
    await user.click(screen.getByLabelText('Select Blake Synthetic for a W-4 invite'));
    await user.type(screen.getByPlaceholderText(/Search/i), 'Blake');
    expect(screen.getByTestId('hidden-selected-count').textContent).toMatch(/^1 of them isn’t shown in this view\./);

    await user.click(within(screen.getByTestId('hidden-selected-count')).getByRole('button', { name: 'Show all' }));
    expect(screen.getByText('Avery Synthetic')).toBeTruthy();
    expect(screen.queryByTestId('hidden-selected-count')).toBeNull();
  });

  it.each([
    [0, /no W-4 on record yet, for example new hires who haven't turned one in\. Send a W-4 invite or record their paper W-4\./, /no paper was found/],
    [2, /no W-4 on record, and no paper was found\. Staff at your payroll firm decide their withholding case by case\./, /new hires/],
    [1, /For 1 of them, a search found no paper W-4.*The other employee hasn't turned one in yet\./, /and no paper was found|The others/],
  ])('words the No W-4 ever received card for %i searched of 2', async (searched, shown, hidden) => {
    const base = tracker();
    api.get.mockResolvedValue({ data: { ...base, counts: { ...base.counts, never_received_searched: searched } } });
    renderPage();

    const heading = await screen.findByText(/No W-4 ever received: 2/);
    const detail = heading.nextElementSibling as HTMLElement;
    expect(detail.textContent).toMatch(shown);
    expect(detail.textContent).not.toMatch(hidden);
    expect(detail.textContent).toContain('Nothing changes automatically.');
  });

  it('dates a paper search on the Guam business day', async () => {
    api.get.mockResolvedValue({ data: tracker({ rows: [row({ employee_id: 9, name: 'Dana Synthetic', status: 'missing_no_paper_found',
      status_label: 'Missing — no paper found',
      search: { id: 1, reason: 'Checked the files', recorded_at: '2026-12-21T14:30:00Z', recorded_by: 'Cornerstone' } })] }) });
    renderPage();

    expect(await screen.findByText(/Cornerstone looked for the signed paper W-4 on Dec 22, 2026 and/)).toBeTruthy();
  });

  it('filters to the no-email pile', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    renderPage();
    await screen.findByText('Avery Synthetic');

    await userEvent.click(screen.getByRole('button', { name: /No email/ }));
    expect(screen.getAllByTestId('forms-row')).toHaveLength(1);
    expect(screen.getByText('Casey Synthetic')).toBeTruthy();
    expect(screen.getByText('Add email first')).toBeTruthy();
  });

  it('previews a bulk send with exclusions and starts it with a step-up request', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.preview.mockResolvedValue({ data: {
      recipients: [{ employee_id: 1, name: 'Avery Synthetic', masked_email: 'a••••@example.test', wording: 'please_complete', status_label: 'Missing' }],
      excluded: [{ employee_id: 3, name: 'Casey Synthetic', reason: 'Add email first' }],
      max_size: 50, daily_remaining: 200, online_open: false,
    } });
    stepUp.send.mockResolvedValue(new Response(JSON.stringify({ data: { id: 9 } }), { status: 202 }));
    renderPage();
    await screen.findByText('Avery Synthetic');

    await userEvent.click(screen.getByRole('button', { name: /Review and send W-4 invites/ }));
    expect(await screen.findByText('Will be sent (1)')).toBeTruthy();
    expect(screen.getByText('Left out (1)')).toBeTruthy();
    expect(api.preview).toHaveBeenCalledWith([1]);

    await userEvent.click(screen.getByRole('button', { name: 'Send 1 invites' }));
    await waitFor(() => expect(stepUp.send).toHaveBeenCalledWith(expect.objectContaining({ employee_ids: [1] })));
    expect(await screen.findByText(/Sending 1 W-4 invites/)).toBeTruthy();
  });

  it('records Searched, not found with a reason', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.recordSearch.mockResolvedValue({ data: {} });
    renderPage();
    await screen.findByText('Blake Synthetic');

    const blake = screen.getAllByTestId('forms-row').find((item) => item.textContent?.includes('Blake Synthetic'));
    await userEvent.click(within(blake as HTMLElement).getByRole('button', { name: 'I looked and can’t find it' }));
    await userEvent.click(screen.getByRole('button', { name: 'Record' }));
    expect(screen.getByText('Say where you looked.')).toBeTruthy();
    await userEvent.type(screen.getByLabelText('Where did you look?'), 'Office files and the prior processor box');
    await userEvent.click(screen.getByRole('button', { name: 'Record' }));
    await waitFor(() => expect(api.recordSearch).toHaveBeenCalledWith(2, 'w4', 'Office files and the prior processor box'));
  });

  it('shows a client viewer a read-only list with no actions', async () => {
    auth.viewOnly = true;
    const readOnly = tracker({ permissions: { view_only: true, can_send: false, can_record_search: false, can_change_setting: false,
      can_print_codes: false, staff: false } });
    readOnly.rows = readOnly.rows.map(({ employee_id, name, form, status, status_label, due_on }) => ({ employee_id, name, form, status, status_label, due_on }));
    api.get.mockResolvedValue({ data: readOnly });
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.queryByRole('checkbox')).toBeNull();
    expect(screen.queryByRole('button', { name: /Send W-4 invite/ })).toBeNull();
    expect(screen.queryByText(/Ask everyone for a new form/)).toBeNull();
    expect(screen.queryByRole('button', { name: /Print blank/ })).toBeNull();
  });

  it('says "Signed, ready to review" once, and shows a returned W-4 in plain words', async () => {
    api.get.mockResolvedValue({ data: tracker({ rows: [
      row({ send_block: 'Signed, ready to review', request_line: 'Signed, ready to review', default_selected: false }),
      row({ employee_id: 2, name: 'Blake Synthetic', request_line: 'W-4 returned, send again' }),
    ] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.getAllByText(/Signed, ready to review/)).toHaveLength(1);
    expect(screen.getByText(/W-4 returned, send again/)).toBeTruthy();
  });

  it('ignores a slower, older load that finishes after a newer one', async () => {
    let finishOld: (value: { data: FormsTracker }) => void = () => {};
    api.get
      .mockResolvedValueOnce({ data: tracker() })
      .mockImplementationOnce(() => new Promise((resolve) => { finishOld = resolve; }))
      .mockResolvedValueOnce({ data: tracker({ rows: [row({ name: 'Newer Synthetic' })] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    const refresh = vi.mocked(useLiveRefresh).mock.calls.at(-1)?.[0].onRefresh as () => Promise<void>;

    const older = refresh();
    await refresh();
    await screen.findByText('Newer Synthetic');
    await act(async () => {
      finishOld({ data: tracker({ rows: [row({ name: 'Older Synthetic' })] }) });
      await older;
    });

    expect(screen.getByText('Newer Synthetic')).toBeTruthy();
    expect(screen.queryByText('Older Synthetic')).toBeNull();
  });

  it('stops counting someone whose row became blocked after they were selected', async () => {
    api.get
      .mockResolvedValueOnce({ data: tracker() })
      .mockResolvedValueOnce({ data: tracker({ rows: [row({ send_block: 'Signed, ready to review', default_selected: false })] }) });
    renderPage();
    expect(await screen.findByText('1 picked for a W-4 invite')).toBeTruthy();

    const refresh = vi.mocked(useLiveRefresh).mock.calls.at(-1)?.[0].onRefresh as () => Promise<void>;
    await refresh();
    // Nobody is ticked any more, so the send bar goes away.
    await waitFor(() => expect(screen.queryByText(/picked for a W-4 invite/)).toBeNull());
    expect(screen.queryByRole('button', { name: /Review and send W-4 invites/ })).toBeNull();
  });

  it('says when a blank-form packet holds only the first 100 people', async () => {
    const contractors = Array.from({ length: 101 }, (_, index) => row({ employee_id: 100 + index, name: `Contractor ${index}`,
      form: 'w9', status: 'missing_no_tin', default_selected: false, send_block: 'W-9 requests are sent from the employee page' }));
    api.get.mockResolvedValue({ data: tracker({ rows: contractors, permissions: { view_only: false, can_send: true,
      can_record_search: true, can_change_setting: true, can_print_codes: true, staff: true } }) });
    api.blankForms.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'blank.pdf' });
    URL.createObjectURL = vi.fn(() => 'blob:synthetic');
    URL.revokeObjectURL = vi.fn();
    renderPage();
    await screen.findByText('Contractor 0');

    await userEvent.click(screen.getByRole('button', { name: /Print blank W-9s/ }));
    await waitFor(() => expect(api.blankForms).toHaveBeenCalled());
    expect(api.blankForms.mock.calls[0][1]).toHaveLength(100);
    expect(await screen.findByText(/first 100 of 101 people.*filter or name search to print the rest/)).toBeTruthy();
  });

  it('keeps a single-send dialog open until its send finishes', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.sendW4Invite.mockImplementation(() => new Promise(() => {}));
    renderPage();
    await screen.findByText('Avery Synthetic');

    await userEvent.click(screen.getAllByRole('button', { name: 'Send W-4 invite' })[0]);
    const dialog = await screen.findByRole('dialog');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send invite' }));
    await userEvent.keyboard('{Escape}');

    expect(screen.getByRole('dialog')).toBeTruthy();
    expect(within(screen.getByRole('dialog')).getByRole('button', { name: 'Cancel' }).hasAttribute('disabled')).toBe(true);
  });

  it('warns when a cancelled batch left an invite it could not revoke', async () => {
    const batch = { id: 9, status: 'cancelled' as const, started_at: '2026-12-20T00:00:00Z', finished_at: '2026-12-20T00:05:00Z',
      started_by: 'Cornerstone',
      counts: { selected: 1, excluded: 0, sent: 1, queued: 0, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 1 },
      excluded: [], results: [{ employee_id: 1, name: 'Avery Synthetic', status: 'revoke_failed' }] };
    api.get.mockResolvedValue({ data: tracker({ batch }) });
    renderPage();
    await screen.findAllByText(/Avery Synthetic/);

    expect(screen.getByText(/1 invite couldn't be revoked after the cancel/)).toBeTruthy();
    expect(screen.getByText(/Revoke it from the employee page/)).toBeTruthy();
  });

  it('says which invites a cancel is still closing', async () => {
    const batch = { id: 9, status: 'cancelled' as const, started_at: '2026-12-20T00:00:00Z', finished_at: '2026-12-20T00:05:00Z',
      started_by: 'Cornerstone',
      counts: { selected: 1, excluded: 0, sent: 1, queued: 0, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_pending: 1, revoke_failed: 0 },
      excluded: [], results: [{ employee_id: 1, name: 'Avery Synthetic', status: 'revoke_pending' }] };
    api.get.mockResolvedValue({ data: tracker({ batch }) });
    renderPage();
    await screen.findAllByText(/Avery Synthetic/);

    expect(screen.getByText(/Closing 1 invite after the cancel/)).toBeTruthy();
    expect(screen.getByText(/retries on its own until it's closed/)).toBeTruthy();
    expect(screen.queryByText(/couldn't be revoked/)).toBeNull();
  });

  it('shows no batch or write controls when the server says view only (Sign in as)', async () => {
    const batch = { id: 9, status: 'running' as const, started_at: '2026-12-20T00:00:00Z', finished_at: null, started_by: 'Cornerstone',
      counts: { selected: 1, excluded: 0, sent: 0, queued: 1, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 0 }, excluded: [], results: [] };
    api.get.mockResolvedValue({ data: tracker({ batch, permissions: { view_only: true, can_send: false, can_record_search: false,
      can_change_setting: false, can_print_codes: false, staff: true } }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.queryByRole('button', { name: /Cancel/ })).toBeNull();
    expect(screen.queryByText(/Sending W-4 invites/)).toBeNull();
    expect(screen.queryByRole('checkbox')).toBeNull();
    expect(screen.queryByText(/Ask everyone for a new form/)).toBeNull();
    expect(screen.queryByRole('button', { name: /Print blank/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Review and send/ })).toBeNull();
  });

  it('lets a manager ask a done worker for a new form when Ask everyone is on', async () => {
    const data = tracker({ setting: { redo_all: true, redo_all_since: '2026-12-20T00:00:00Z' } });
    data.rows = [row({ employee_id: 9, name: 'Devon Synthetic', status: 'signed_in_app', status_label: 'Signed in the app',
      never_received: false, redo_needed: true, wording: 'redo_requested', default_selected: true })];
    api.get.mockResolvedValue({ data });
    renderPage();
    await screen.findByText('Devon Synthetic');

    expect(screen.getByRole('button', { name: 'Send W-4 invite' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'I looked and can’t find it' })).toBeNull();
  });

  it('turns on asking everyone for a new form', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.updateSetting.mockResolvedValue({ data: { redo_all: true, redo_all_since: '2026-12-21T00:00:00Z' } });
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.getByText(/If they don't complete one, their current withholding stays the same/)).toBeTruthy();
    // After the change, the rows suggest Blake too, and the selection follows.
    const after = tracker({ setting: { redo_all: true, redo_all_since: '2026-12-21T00:00:00Z' } });
    after.rows = after.rows.map((item) => (item.employee_id === 2 ? { ...item, redo_needed: true, default_selected: true } : item));
    api.get.mockResolvedValue({ data: after });
    expect(screen.getByText('1 picked for a W-4 invite')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Turn on' }));
    await waitFor(() => expect(api.updateSetting).toHaveBeenCalledWith(true));
    expect(await screen.findByText('2 picked for a W-4 invite')).toBeTruthy();
  });

  it('counts only requests still waiting on the worker, and never a row as both open and done', async () => {
    api.get.mockResolvedValue({ data: tracker({ rows: [
      row({ request_line: 'Sent Dec 18', open_request_on: '2026-12-18', awaiting_worker: true, default_selected: false }),
      row({ employee_id: 2, name: 'Blake Synthetic', status: 'paper_on_file', status_label: 'Paper on file', never_received: false,
        request_line: 'Paper received', awaiting_worker: false, default_selected: false }),
      row({ employee_id: 3, name: 'Casey Synthetic', request_line: 'Request cancelled', awaiting_worker: false }),
      row({ employee_id: 5, name: 'Emery Synthetic', request_line: 'Signed, ready to review', send_block: 'Signed, ready to review',
        open_request_on: '2026-12-18', awaiting_worker: false, review_id: 41, default_selected: false }),
      // An earlier W-4 is on file, but a newer optional request is still open: open, not done.
      row({ employee_id: 6, name: 'Finley Synthetic', status: 'signed_in_app', status_label: 'Signed in the app', never_received: false,
        wording: 'optional_update', request_line: 'Sent Dec 18', open_request_on: '2026-12-18', awaiting_worker: true, default_selected: false }),
    ] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    const chips = screen.getByTestId('forms-filter-chips');
    expect(within(chips).getByRole('button', { name: /Open request\s*2/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /Done\s*1/ })).toBeTruthy();
    await userEvent.click(within(chips).getByRole('button', { name: /Open request/ }));
    expect(screen.getAllByTestId('forms-row').map((item) => item.textContent)).toEqual([
      expect.stringContaining('Avery Synthetic'), expect.stringContaining('Finley Synthetic'),
    ]);
    await userEvent.click(within(chips).getByRole('button', { name: /Done/ }));
    expect(screen.getAllByTestId('forms-row')).toHaveLength(1);
    expect(screen.getByText('Blake Synthetic')).toBeTruthy();
  });

  it('opens a signed W-4 or W-9 in its review screen instead of asking for paper', async () => {
    auth.isClient = false;
    api.get.mockResolvedValue({ data: tracker({ permissions: { ...reviewer, can_review_w4: true, can_review_w9: true }, rows: [
      row({ status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper', never_received: false,
        next_action: 'Review the signed W-4', request_line: 'Signed, ready to review', send_block: 'Signed, ready to review',
        review_id: 41, default_selected: false }),
      row({ employee_id: 4, name: 'Drew Synthetic Contractor', form: 'w9', status: 'ready_to_review', status_label: 'Ready to review',
        never_received: false, next_action: 'Review', request_line: 'Signed, ready to review', review_id: 52, default_selected: false,
        wording: null, send_block: 'W-9 requests are sent from the employee page' }),
    ] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.queryByText('On file elsewhere — find or upload the paper')).toBeNull();
    expect(screen.queryByRole('button', { name: 'I looked and can’t find it' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Upload paper' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Review W-4' }).getAttribute('href')).toBe('/companies/7/employees/w4-reviews/41');
    expect(screen.getByRole('link', { name: 'Review W-9' }).getAttribute('href')).toBe('/companies/7/employees/w9-reviews/52');
    // W-9 rows have no W-4 invite checkbox; the bar still counts W-4 invites only.
    expect(screen.getAllByRole('checkbox')).toHaveLength(1);
    expect(screen.queryByLabelText('Select Drew Synthetic Contractor for a W-4 invite')).toBeNull();
  });

  const signedRows = () => [
    row({ status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper', never_received: false,
      next_action: 'Review the signed W-4', request_line: 'Signed, ready to review', send_block: 'Signed, ready to review',
      review_id: 41, default_selected: false }),
    row({ employee_id: 4, name: 'Drew Synthetic Contractor', form: 'w9', status: 'ready_to_review', status_label: 'Ready to review',
      never_received: false, next_action: 'Review', request_line: 'Signed, ready to review', review_id: 52, default_selected: false,
      wording: null, send_block: 'W-9 requests are sent from the employee page' }),
  ];

  it('shows Review only for the forms the server says this person can review', async () => {
    // A client manager whose company turned W-9 review off for managers.
    api.get.mockResolvedValue({ data: tracker({ permissions: { ...reviewer, can_review_w4: true, can_review_w9: false }, rows: signedRows() }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    expect(screen.getByRole('link', { name: 'Review W-4' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Review W-9' })).toBeNull();
  });

  it('shows no Review while the client gate is off, and still no paper prompt for a signed form', async () => {
    api.get.mockResolvedValue({ data: tracker({ permissions: { ...reviewer, can_review_w4: false, can_review_w9: false }, rows: signedRows() }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    expect(screen.queryByRole('link', { name: /^Review W-/ })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Upload paper' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'I looked and can’t find it' })).toBeNull();
    // Not told to review what they can't open.
    expect(screen.getAllByText('Your payroll firm is checking this. Nothing for you to do.')).toHaveLength(2);
    expect(screen.queryByText('Review the signed W-4')).toBeNull();
    // The W-4 badge says staff have it, once, and never "No W-4 ever received".
    expect(screen.getAllByText('Signed, waiting for review')).toHaveLength(1);
    const w4Row = screen.getAllByTestId('forms-row').find((item) => item.textContent?.includes('Avery Synthetic')) as HTMLElement;
    expect(within(w4Row).queryByText(/Signed, ready to review/)).toBeNull();
    expect(within(w4Row).queryByText('No W-4 ever received')).toBeNull();
    expect(screen.queryByText(/^Review$/)).toBeNull();
  });

  it('keeps a signed W-4 awaiting review out of Done, though an earlier W-4 is on file, and lists it under Ready to review', async () => {
    const reviewing = { never_received: false, request_line: 'Signed, ready to review', send_block: 'Signed, ready to review',
      next_action: 'Review the signed W-4', default_selected: false, wording: 'optional_update' as const };
    api.get.mockResolvedValue({ data: tracker({ permissions: { ...reviewer, can_review_w4: true, can_review_w9: true }, rows: [
      row({ ...reviewing, status: 'paper_on_file', status_label: 'Paper on file', review_id: 41 }),
      row({ ...reviewing, employee_id: 2, name: 'Blake Synthetic', status: 'signed_in_app', status_label: 'Signed in the app', review_id: 42 }),
      row({ employee_id: 3, name: 'Casey Synthetic', status: 'paper_on_file', status_label: 'Paper on file', never_received: false,
        default_selected: false }),
    ] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    const chips = screen.getByTestId('forms-filter-chips');
    expect(within(chips).getByRole('button', { name: /Done\s*1/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /Ready to review\s*2/ })).toBeTruthy();

    await userEvent.click(within(chips).getByRole('button', { name: /Done/ }));
    expect(screen.getAllByTestId('forms-row')).toHaveLength(1);
    expect(screen.getByText('Casey Synthetic')).toBeTruthy();

    await userEvent.click(within(chips).getByRole('button', { name: /Ready to review/ }));
    const listed = screen.getAllByTestId('forms-row');
    expect(listed).toHaveLength(2);
    for (const item of listed) {
      expect(within(item).getByText('Signed, needs your review')).toBeTruthy();
      expect(within(item).getByRole('link', { name: 'Review W-4' })).toBeTruthy();
    }
  });

  it('offers Send again for an open optional request though an earlier W-4 is on file', async () => {
    api.get.mockResolvedValue({ data: tracker({ rows: [
      row({ status: 'paper_on_file', status_label: 'Paper on file', never_received: false, wording: 'optional_update',
        request_line: 'Sent Dec 18', open_request_on: '2026-12-18', awaiting_worker: true, default_selected: false }),
      row({ employee_id: 3, name: 'Casey Synthetic', status: 'paper_on_file', status_label: 'Paper on file', never_received: false,
        default_selected: false }),
    ] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    const open = screen.getAllByTestId('forms-row').find((item) => item.textContent?.includes('Avery Synthetic'))!;
    expect(within(open).getByRole('button', { name: 'Send again' })).toBeTruthy();
    // Done with nothing open: no send.
    const done = screen.getAllByTestId('forms-row').find((item) => item.textContent?.includes('Casey Synthetic'))!;
    expect(within(done).queryByRole('button', { name: /Send/ })).toBeNull();
  });

  it('lets a staff accountant who cannot send invites still review, with no send controls', async () => {
    auth.isClient = false;
    api.get.mockResolvedValue({ data: tracker({
      permissions: { view_only: false, can_send: false, can_record_search: false, can_change_setting: false, can_print_codes: false,
        staff: true, can_review_w4: true, can_review_w9: true },
      rows: [...signedRows(), row({ employee_id: 9, name: 'Finley Synthetic' })],
    }) });
    renderPage();
    await screen.findByText('Finley Synthetic');
    expect(screen.getByRole('link', { name: 'Review W-4' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Review W-9' })).toBeTruthy();
    expect(screen.queryByRole('checkbox')).toBeNull();
    expect(screen.queryByRole('button', { name: /Send W-4 invite|Send again/ })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Upload paper' })).toBeNull();
    expect(screen.queryByText(/picked for a W-4 invite/)).toBeNull();
    // Not a view-only session: names still open the worker's page.
    expect(screen.getByRole('link', { name: 'Finley Synthetic' })).toBeTruthy();
  });

  it('counts a fresh W-9 link as open, not done, though a W-9 is on file, and done once answered', async () => {
    const w9 = { form: 'w9' as const, never_received: false, wording: null, default_selected: false,
      send_block: 'W-9 requests are sent from the employee page' };
    const rows = (awaiting: boolean) => [
      row({ ...w9, employee_id: 4, name: 'Drew Synthetic Contractor', status: 'paper_w9_on_file', status_label: 'Paper W-9 on file',
        request_line: awaiting ? 'W-9 link sent Dec 20' : null, awaiting_worker: awaiting }),
      row({ ...w9, employee_id: 5, name: 'Emery Synthetic Contractor', status: 'signed_electronically', status_label: 'Signed electronically' }),
    ];
    api.get.mockResolvedValue({ data: tracker({ rows: rows(true) }) });
    const { unmount } = renderPage();
    await screen.findByText('Drew Synthetic Contractor');
    let chips = screen.getByTestId('forms-filter-chips');
    expect(within(chips).getByRole('button', { name: /Open request\s*1/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /Done\s*1/ })).toBeTruthy();
    await userEvent.click(within(chips).getByRole('button', { name: /Done/ }));
    expect(screen.getAllByTestId('forms-row')).toHaveLength(1);
    expect(screen.getByText('Emery Synthetic Contractor')).toBeTruthy();
    unmount();

    // A new W-9 answered the link: no longer open, done again.
    api.get.mockResolvedValue({ data: tracker({ rows: rows(false) }) });
    renderPage();
    await screen.findByText('Drew Synthetic Contractor');
    chips = screen.getByTestId('forms-filter-chips');
    expect(within(chips).getByRole('button', { name: /Open request\s*0/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /Done\s*2/ })).toBeTruthy();
  });

  it('counts an unanswered redo request as open, not done, though an earlier W-4 is on file', async () => {
    api.get.mockResolvedValue({ data: tracker({ setting: { redo_all: true, redo_all_since: '2026-12-01' }, rows: [
      row({ status: 'paper_on_file', status_label: 'Paper on file', never_received: false, redo_needed: true, wording: 'redo_requested',
        request_line: 'Sent Dec 20', open_request_on: '2026-12-20', awaiting_worker: true, default_selected: false }),
    ] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    const chips = screen.getByTestId('forms-filter-chips');
    expect(within(chips).getByRole('button', { name: /Open request\s*1/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /Needs new form/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /Done\s*0/ })).toBeTruthy();
    expect(screen.getByText('New form requested')).toBeTruthy();
  });

  describe('a paper W-4 from the list', () => {
    it('offers the paper W-4 entry on each W-4 row a client manager can enter, with whose turn it is', async () => {
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, employee_lifecycle_mode: 'approval_first', organization_name: 'Tasa Bookkeeping' };
      api.get.mockResolvedValue({ data: tracker() });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      const entry = within(avery).getByRole('link', { name: 'They gave me a paper W-4 for Avery Synthetic' });
      expect(entry.getAttribute('href')).toMatch(/^\/companies\/7\/employees\/1\/edit\?paper_w4=1&return_to=.*#employee-tax$/);
      expect(within(avery).getByTestId('forms-row-turn').textContent).toBe('Your turn.');
      // The entry replaces "Upload paper" on a W-4 row; the W-9 row keeps it.
      expect(within(avery).queryByRole('link', { name: 'Upload paper' })).toBeNull();
      const blake = screen.getByText('Blake Synthetic').closest('li') as HTMLElement;
      expect(within(blake).getByRole('link', { name: 'They gave me a paper W-4 for Blake Synthetic' })).toBeTruthy();
      expect(within(blake).getByRole('button', { name: 'I looked and can’t find it' })).toBeTruthy();
      expect(within(screen.getByText('Drew Synthetic Contractor').closest('li') as HTMLElement).queryByRole('link', { name: /paper W-4/ })).toBeNull();
    });

    it('tells a client to upload a photo or scan when digital W-4s are off', async () => {
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: false, organization_name: 'Tasa Bookkeeping' };
      api.get.mockResolvedValue({ data: tracker() });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      expect(within(avery).queryByRole('link', { name: /They gave me a paper W-4/ })).toBeNull();
      expect(within(avery).getByTestId('paper-w4-upload-hint').textContent).toContain('Take a photo or scan it and upload it; Tasa Bookkeeping enters it.');
    });

    it.each([
      ['approval-first, can’t be written to', { employee_lifecycle_mode: 'approval_first', workspace_can_write: false }],
      ['approval-first practice copy, closed', { employee_lifecycle_mode: 'approval_first', test_workspace: true, practice_portal: true, test_workspace_read_only: true }],
      ['client-managed, can’t be written to', { employee_lifecycle_mode: 'client_managed', workspace_can_write: false }],
      ['client-managed, view-only mode', { employee_lifecycle_mode: 'client_managed', client_view_only: true }],
    ])('offers no paper W-4 entry or upload hint where Edit employee would be read-only (%s)', async (_label, mode) => {
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, organization_name: 'Tasa Bookkeeping', ...mode };
      api.get.mockResolvedValue({ data: tracker() });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      expect(within(avery).queryByRole('link', { name: /They gave me a paper W-4/ })).toBeNull();
      expect(within(avery).queryByTestId('paper-w4-upload-hint')).toBeNull();
      expect(within(avery).queryByRole('link', { name: 'Upload paper' })).toBeNull();
    });

    it('offers it in a client-managed company that can be written to', async () => {
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, employee_lifecycle_mode: 'client_managed', organization_name: 'Tasa Bookkeeping' };
      api.get.mockResolvedValue({ data: tracker() });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      expect(within(avery).getByRole('link', { name: 'They gave me a paper W-4 for Avery Synthetic' })).toBeTruthy();
    });

    it('says a bounced W-4 link is the sender’s to fix, not “waiting on them”', async () => {
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, employee_lifecycle_mode: 'approval_first', organization_name: 'Tasa Bookkeeping' };
      const open = 'Waiting on them. Send again if they need a new link; the old one stops working.';
      api.get.mockResolvedValue({ data: tracker({ rows: [
        row({ employee_id: 1, name: 'Avery Synthetic', awaiting_worker: true, w4_turn: 'not_delivered', request_line: 'Bounced', next_action: open }),
        row({ employee_id: 2, name: 'Blake Synthetic', awaiting_worker: true, w4_turn: 'link', request_line: 'W-4 link sent Dec 19', next_action: open }),
      ] }) });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      expect(within(avery).getByTestId('forms-row-turn').textContent).toBe('The email didn’t reach them. Fix the address and send it again.');
      expect(within(avery).queryByText(open)).toBeNull();
      const blake = screen.getByText('Blake Synthetic').closest('li') as HTMLElement;
      expect(within(blake).getByTestId('forms-row-turn').textContent).toBe('Their turn: they have the W-4 link.');
      expect(within(blake).getByText(open)).toBeTruthy();
    });

    it('doesn’t say “waiting on them” while their sign-up is locked', async () => {
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, employee_lifecycle_mode: 'approval_first', organization_name: 'Tasa Bookkeeping' };
      const open = 'Waiting on them. Send again if they need a new link; the old one stops working.';
      const locked = 'Sign-up is locked. Unlock it from their employee page first.';
      api.get.mockResolvedValue({ data: tracker({ rows: [
        row({ employee_id: 1, name: 'Avery Synthetic', awaiting_worker: true, w4_turn: null, next_action: open, send_block: locked }),
        row({ employee_id: 2, name: 'Blake Synthetic', status: 'paper_on_file', w4_turn: 'not_emailed' }),
      ] }) });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      expect(within(avery).getByTestId('forms-row-turn').textContent).toBe('Your turn.');
      expect(within(avery).getByText(locked)).toBeTruthy();
      expect(within(avery).queryByText(open)).toBeNull();
      // A good W-4 is on file and this row has no Send button, so it asks for nothing.
      const blake = screen.getByText('Blake Synthetic').closest('li') as HTMLElement;
      expect(within(blake).queryByTestId('forms-row-turn')).toBeNull();
      expect(within(blake).queryByRole('button', { name: /Send/ })).toBeNull();
    });

    it('offers it to firm staff too', async () => {
      auth.isClient = false;
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, active: true };
      api.get.mockResolvedValue({ data: tracker({ permissions: { ...reviewer, staff: true } }) });
      renderPage();
      const avery = (await screen.findByText('Avery Synthetic')).closest('li') as HTMLElement;
      expect(within(avery).getByRole('link', { name: 'They gave me a paper W-4 for Avery Synthetic' })).toBeTruthy();
    });

    it('shows a viewer neither the entry nor the upload hint', async () => {
      auth.viewOnly = true;
      company.current = { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true };
      api.get.mockResolvedValue({ data: tracker({ permissions: { view_only: true, can_send: false, can_record_search: false,
        can_change_setting: false, can_print_codes: false, staff: false } }) });
      renderPage();
      await screen.findByText('Avery Synthetic');
      expect(screen.queryByRole('link', { name: /They gave me a paper W-4/ })).toBeNull();
      expect(screen.queryByTestId('paper-w4-upload-hint')).toBeNull();
      expect(screen.queryByTestId('forms-row-turn')).toBeNull();
    });
  });
});

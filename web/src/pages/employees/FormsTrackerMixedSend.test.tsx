// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FormsTracker, FormsTrackerRow } from '@/services/onboarding-forms-api';

const api = vi.hoisted(() => ({
  get: vi.fn(),
  preview: vi.fn(),
  previewW9: vi.fn(),
  batch: vi.fn(),
  cancelBatch: vi.fn(),
  sendW4Invite: vi.fn(),
  recordSearch: vi.fn(),
  updateSetting: vi.fn(),
  blankForms: vi.fn(),
}));
const stepUp = vi.hoisted(() => ({ send: vi.fn() }));

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isClient: true, user: { id: 1 } }) }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeCompany: { id: 7, name: 'Harbor Synthetic Co' } }),
}));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => false }));
vi.mock('@/hooks/useLiveRefresh', () => ({ useLiveRefresh: vi.fn() }));
vi.mock('@/lib/useStepUpRequest', () => ({
  useStepUpRequest: () => stepUp.send,
  stepUpErrorMessage: (body: unknown, fallback: string) => (body as { error?: string } | null)?.error ?? fallback,
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => stepUp.send }));
vi.mock('@/services/onboarding-forms-api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/onboarding-forms-api')>()),
  onboardingFormsApi: () => api,
}));

const { FormsTrackerPage } = await import('./FormsTrackerPage');

function row(overrides: Partial<FormsTrackerRow>): FormsTrackerRow {
  return {
    employee_id: 1, name: 'Avery Synthetic', form: 'w4', status: 'missing', status_label: 'Missing',
    due_on: null, next_action: null, request_line: null, has_email: true,
    masked_email: 'a••••@example.test', app_state: 'not_invited', no_email: false, never_received: false, redo_needed: false,
    send_block: null, open_request_on: null, default_selected: true, wording: 'please_complete', search: null, w4_route: 'link',
    ...overrides,
  };
}

function tracker(overrides: Partial<FormsTracker> = {}): FormsTracker {
  const rows = [
    row({}),
    row({ employee_id: 2, name: 'Jordan Synthetic', masked_email: 'j••••@example.test', w4_route: 'app' }),
    row({ employee_id: 11, name: 'Reese Synthetic Contractor', form: 'w9', status: 'missing_no_tin', status_label: 'Missing — no TIN',
      masked_email: 'r••••@example.test', wording: 'w9_required', w4_route: null }),
  ];
  return {
    company_id: 7, rows,
    counts: { w4: 2, w9: 1, missing: 3, no_email: 0, never_received: 0, redo_needed: 0, open_request: 0, by_status: {} },
    setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: false, online_w4_open: true, w4_link_enabled: true,
    w4_form_year: 2027, max_batch_size: 50, daily_remaining: 200, daily_remaining_w9: 200, w9_unavailable: null,
    permissions: { view_only: false, can_send: true, can_send_w9: true, can_record_search: true, can_change_setting: true,
      can_print_codes: false, staff: false },
    ...overrides,
  };
}

const w4Preview = {
  recipients: [
    { employee_id: 1, name: 'Avery Synthetic', masked_email: 'a••••@example.test', wording: 'please_complete', status_label: 'Missing', route: 'link' },
    { employee_id: 2, name: 'Jordan Synthetic', masked_email: 'j••••@example.test', wording: 'please_complete', status_label: 'Missing', route: 'app' },
  ],
  excluded: [], max_size: 50, daily_remaining: 200, form_kind: 'w4',
};
const w9Preview = {
  recipients: [
    { employee_id: 11, name: 'Reese Synthetic Contractor', masked_email: 'r••••@example.test', wording: 'w9_required', status_label: 'Missing — no TIN' },
  ],
  excluded: [{ employee_id: 13, name: 'Quinn Synthetic Contractor', reason: 'Add email first' }],
  max_size: 50, daily_remaining: 200, form_kind: 'w9', email_confirmation_required: true, confirmation_key: 'b'.repeat(64),
};

function renderPage() {
  return render(<MemoryRouter><FormsTrackerPage /></MemoryRouter>);
}

async function openMixedReview() {
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Reese Synthetic Contractor');
  await user.click(screen.getByRole('button', { name: 'Select missing W-9s (1)' }));
  await user.click(screen.getByRole('button', { name: 'Review and send 3 invites' }));
  const dialog = await screen.findByRole('dialog');
  await within(dialog).findByText('W-4 for employees (2)');
  return { user, dialog };
}

describe('FormsTrackerPage sending W-4s and W-9s together', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    api.get.mockResolvedValue({ data: tracker() });
    api.preview.mockResolvedValue({ data: w4Preview });
    api.previewW9.mockResolvedValue({ data: w9Preview });
  });
  afterEach(cleanup);

  it('offers one review for a mixed selection in place of the two single-form buttons', async () => {
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Reese Synthetic Contractor');
    expect(screen.getByRole('button', { name: 'Review and send W-4 invites' })).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Select missing W-9s (1)' }));
    expect(screen.getByRole('button', { name: 'Review and send 3 invites' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Review and send W-4 invites' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Review and send W-9 invites' })).toBeNull();
  });

  it('says who gets an emailed link and who uses the app, and needs the W-9 email check', async () => {
    const { dialog } = await openMixedReview();
    expect(api.preview).toHaveBeenCalledWith([1, 2]);
    expect(api.previewW9).toHaveBeenCalledWith([11]);
    expect(within(dialog).getByText('a••••@example.test · Emailed link')).toBeTruthy();
    expect(within(dialog).getByText('j••••@example.test · Employee app')).toBeTruthy();
    expect(within(dialog).getByText('W-9 for contractors (1)')).toBeTruthy();
    expect(within(dialog).getByText('Add email first')).toBeTruthy();
    expect((within(dialog).getByRole('button', { name: 'Send 3 invites' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('starts the W-4s, waits for them to finish, then starts the W-9s with the preview key', async () => {
    stepUp.send
      .mockResolvedValueOnce(new Response(JSON.stringify({ data: { id: 21, status: 'running' } }), { status: 202 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ data: { id: 22, status: 'running' } }), { status: 202 }));
    api.batch.mockResolvedValueOnce({ data: { id: 21, status: 'running' } }).mockResolvedValue({ data: { id: 21, status: 'finished' } });
    const { user, dialog } = await openMixedReview();

    await user.click(within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }));
    await user.click(within(dialog).getByRole('button', { name: 'Send 3 invites' }));

    expect(await screen.findByText('Sending 2 W-4 invites and 1 W-9 invite. This page updates as they go out.', undefined, { timeout: 8000 }))
      .toBeTruthy();
    expect(stepUp.send).toHaveBeenNthCalledWith(1, expect.objectContaining({ employee_ids: [1, 2] }));
    expect(stepUp.send.mock.calls[0][0]).not.toHaveProperty('form_kind');
    expect(api.batch).toHaveBeenCalledWith(21, expect.any(AbortSignal));
    expect(stepUp.send).toHaveBeenNthCalledWith(2, expect.objectContaining({
      employee_ids: [11], form_kind: 'w9', email_binding_confirmed: true, confirmation_key: 'b'.repeat(64),
    }));
  }, 15_000);

  it('sends nothing more when the W-4 start is refused', async () => {
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify({ error: 'Too many invites today.' }), { status: 422 }));
    const { user, dialog } = await openMixedReview();

    await user.click(within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }));
    await user.click(within(dialog).getByRole('button', { name: 'Send 3 invites' }));

    expect(await within(dialog).findByText('Too many invites today. Nothing was sent.')).toBeTruthy();
    expect(stepUp.send).toHaveBeenCalledTimes(1);
    expect(api.batch).not.toHaveBeenCalled();
  });

  it('keeps the page up and offers Try again when the tracker reload after an unclear start fails', async () => {
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify({ error: 'Internal error' }), { status: 500 }));
    const { user, dialog } = await openMixedReview();
    // The dialog's refresh (and the reload when it closes) fail; the next reload works.
    api.get.mockRejectedValueOnce(new Error('Network error')).mockRejectedValueOnce(new Error('Network error'))
      .mockResolvedValue({ data: tracker() });

    await user.click(within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }));
    await user.click(within(dialog).getByRole('button', { name: 'Send 3 invites' }));
    expect(await within(dialog).findByText(/We couldn't tell whether the W-4 invites started/)).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Try again' })).toBeTruthy();

    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    const alert = await screen.findByText('Could not reload the forms tracker: Network error');
    // The rows stay on screen behind the error.
    expect(screen.getByText('Reese Synthetic Contractor')).toBeTruthy();
    await user.click(within(alert.parentElement as HTMLElement).getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.queryByText(/Could not reload the forms tracker/)).toBeNull());
  });

  it('says the W-4s went out when the W-9 start is refused', async () => {
    stepUp.send
      .mockResolvedValueOnce(new Response(JSON.stringify({ data: { id: 21, status: 'running' } }), { status: 202 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: 'The list changed.' }), { status: 422 }));
    api.batch.mockResolvedValue({ data: { id: 21, status: 'finished' } });
    const { user, dialog } = await openMixedReview();

    await user.click(within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }));
    await user.click(within(dialog).getByRole('button', { name: 'Send 3 invites' }));

    await waitFor(() => expect(within(dialog).getByText(/2 W-4 invites went out\. The W-9 invites did not start: The list changed\./))
      .toBeTruthy(), { timeout: 8000 });
    expect(within(dialog).getByRole('button', { name: 'Close' })).toBeTruthy();
  }, 15_000);
});

describe('FormsTrackerPage W-4 routes and paused sends', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    api.preview.mockResolvedValue({ data: w4Preview });
    api.previewW9.mockResolvedValue({ data: w9Preview });
  });
  afterEach(cleanup);

  it('keeps the W-4 card under the W-9 card, so who the W-4s missed stays in view', async () => {
    const counts = { selected: 2, excluded: 1, sent: 2, queued: 0, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 0 };
    api.get.mockResolvedValue({ data: tracker({
      batch: { id: 22, form_kind: 'w9', status: 'finished', started_at: '2026-12-23T01:00:00Z', finished_at: '2026-12-23T01:01:00Z',
        started_by: 'Morgan Synthetic', counts: { ...counts, selected: 1, sent: 1, excluded: 0 }, excluded: [], results: [] },
      other_batch: { id: 21, form_kind: 'w4', status: 'finished', started_at: '2026-12-23T00:00:00Z', finished_at: '2026-12-23T00:01:00Z',
        started_by: 'Morgan Synthetic', counts, excluded: [{ employee_id: 3, name: 'Casey Synthetic', reason: 'Add email first' }],
        results: [] },
    }) });
    renderPage();
    expect(await screen.findByText('W-9 invites sent')).toBeTruthy();
    expect(screen.getByText('W-4 invites sent')).toBeTruthy();
    expect(screen.getByText('Casey Synthetic')).toBeTruthy();
    expect(screen.queryAllByRole('button', { name: 'Cancel batch' })).toHaveLength(0);
  });

  it('says why sending is paused while a batch runs', async () => {
    api.get.mockResolvedValue({ data: tracker({ batch: {
      id: 21, form_kind: 'w4', status: 'running', started_at: '2026-12-23T00:00:00Z', finished_at: null, started_by: 'Morgan Synthetic',
      counts: { selected: 2, excluded: 0, sent: 1, queued: 1, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 0 },
      excluded: [], results: [],
    } }) });
    renderPage();
    expect(await screen.findByText('You can send more once these invites finish.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Review and send W-4 invites' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it.each([
    ['link', 'It is a one-time link to their W-4. They confirm a code sent to that email and sign, no login needed.'],
    ['app', 'It opens their W-4 in the employee app.'],
    [undefined, 'It asks them to complete their W-4.'],
  ] as const)('the single-send dialog describes a %s route', async (route, sentence) => {
    const user = userEvent.setup();
    api.get.mockResolvedValue({ data: tracker({ rows: [row({ w4_route: route })] }) });
    renderPage();
    await screen.findByText('Avery Synthetic');
    await user.click(screen.getByRole('button', { name: 'Send W-4 invite' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(new RegExp(sentence.replace(/[.]/g, '\\.')))).toBeTruthy();
    if (route !== 'link') expect(within(dialog).queryByText(/one-time link/)).toBeNull();
  });

  async function openW4Review() {
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Avery Synthetic');
    await user.click(screen.getByRole('button', { name: 'Review and send W-4 invites' }));
    const dialog = await screen.findByRole('dialog');
    await within(dialog).findByText(/Will be sent/);
    return dialog;
  }

  it('the W-4 review labels each route and says the list is mixed', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    const dialog = await openW4Review();
    expect(within(dialog).getByText(/The list shows who gets an emailed link and who signs in the employee app\./)).toBeTruthy();
    // The route is a prediction made at review time.
    expect(within(dialog).getByText(/This is checked again when you send/)).toBeTruthy();
    expect(within(dialog).getByText('a••••@example.test · Please complete · Emailed link')).toBeTruthy();
    expect(within(dialog).getByText('j••••@example.test · Please complete · Employee app')).toBeTruthy();
  });

  it('the W-4 review says when every invite goes to the app', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.preview.mockResolvedValue({ data: { ...w4Preview, recipients: w4Preview.recipients.map((r) => ({ ...r, route: 'app' })) } });
    const dialog = await openW4Review();
    expect(within(dialog).getByText(/Each gets an invite to sign in the employee app\./)).toBeTruthy();
    expect(within(dialog).queryByText(/Emailed link|one-time link/)).toBeNull();
  });

  it('the W-4 review makes no route claim when the server did not say', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.preview.mockResolvedValue({ data: { ...w4Preview, recipients: w4Preview.recipients.map((r) => ({ ...r, route: undefined })) } });
    const dialog = await openW4Review();
    expect(within(dialog).getByText('a••••@example.test · Please complete')).toBeTruthy();
    expect(within(dialog).queryByText(/Emailed link|Employee app|one-time link|employee app/)).toBeNull();
  });
});

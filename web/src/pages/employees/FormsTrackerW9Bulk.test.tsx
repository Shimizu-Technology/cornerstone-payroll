// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FormsBatch, FormsTracker, FormsTrackerRow } from '@/services/onboarding-forms-api';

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
  stepUpErrorMessage: (_body: unknown, fallback: string) => fallback,
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => stepUp.send }));
vi.mock('@/services/onboarding-forms-api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/onboarding-forms-api')>()),
  onboardingFormsApi: () => api,
}));

const { FormsTrackerPage } = await import('./FormsTrackerPage');

function contractor(overrides: Partial<FormsTrackerRow>): FormsTrackerRow {
  return {
    employee_id: 11, name: 'Jordan Synthetic Contractor', form: 'w9', status: 'missing_no_tin', status_label: 'Missing — no TIN',
    due_on: null, next_action: 'Send a W-9 invite, or upload a paper W-9. Blocks 1099s.', request_line: null, has_email: true,
    masked_email: 'j••••@example.test', app_state: 'not_invited', no_email: false, never_received: false, redo_needed: false,
    send_block: null, open_request_on: null, default_selected: true, wording: 'w9_required', search: null,
    ...overrides,
  };
}

function tracker(overrides: Partial<FormsTracker> = {}): FormsTracker {
  const rows = [
    contractor({}),
    contractor({ employee_id: 12, name: 'Morgan Synthetic Contractor', masked_email: 'm••••@example.test' }),
    contractor({ employee_id: 13, name: 'Riley Synthetic Contractor', has_email: false, masked_email: null, no_email: true,
      send_block: 'Add email first', default_selected: false }),
    contractor({ employee_id: 14, name: 'Sam Synthetic Contractor', status: 'signed_electronically', status_label: 'Signed electronically',
      send_block: 'W-9 already on file', default_selected: false }),
  ];
  return {
    company_id: 7, rows,
    counts: { w4: 0, w9: 4, missing: 3, no_email: 1, never_received: 0, redo_needed: 0, open_request: 0, by_status: {} },
    setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: true, online_w4_open: true, w4_form_year: 2027,
    max_batch_size: 50, daily_remaining: 200, daily_remaining_w9: 200, w9_unavailable: null,
    permissions: { view_only: false, can_send: true, can_send_w9: true, can_record_search: true, can_change_setting: true,
      can_print_codes: false, staff: false },
    ...overrides,
  };
}

function renderPage() {
  return render(<MemoryRouter><FormsTrackerPage /></MemoryRouter>);
}

describe('FormsTrackerPage bulk W-9 invites', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });
  afterEach(cleanup);

  it('selects contractors who can get a W-9 invite, and says why the others cannot', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    const user = userEvent.setup();
    renderPage();

    await screen.findByText('Jordan Synthetic Contractor');
    // Nothing is selected for W-9 until the sender picks: no surprise sends.
    expect(screen.getByTestId('w9-selected-count').textContent).toContain('0 for a W-9 invite');
    const review = screen.getByRole('button', { name: 'Review and send W-9 invites' }) as HTMLButtonElement;
    expect(review.disabled).toBe(true);
    expect((screen.getByLabelText('Select Riley Synthetic Contractor for a W-9 invite') as HTMLInputElement).disabled).toBe(true);
    expect(screen.getByText('Add email first')).toBeTruthy();
    // A W-9 that's on file isn't nagged about.
    expect(screen.queryByText('W-9 already on file')).toBeNull();

    await user.click(screen.getByRole('button', { name: 'Select missing W-9s (2)' }));
    expect(screen.getByTestId('w9-selected-count').textContent).toContain('2 for a W-9 invite');
    expect(review.disabled).toBe(false);
    await user.click(screen.getByLabelText('Select Morgan Synthetic Contractor for a W-9 invite'));
    expect(screen.getByTestId('w9-selected-count').textContent).toContain('1 for a W-9 invite');
  });

  it('needs the email confirmation, then starts the batch with the preview key after the two-step check', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    api.previewW9.mockResolvedValue({
      data: {
        recipients: [
          { employee_id: 11, name: 'Jordan Synthetic Contractor', masked_email: 'j••••@example.test', wording: 'w9_required', status_label: 'Missing — no TIN' },
          { employee_id: 12, name: 'Morgan Synthetic Contractor', masked_email: 'm••••@example.test', wording: 'w9_required', status_label: 'Missing — no TIN' },
        ],
        excluded: [{ employee_id: 99, name: 'Quinn Synthetic', reason: 'W-9 link already sent Dec 20. Open request.' }],
        max_size: 50, daily_remaining: 198, form_kind: 'w9', email_confirmation_required: true, confirmation_key: 'a'.repeat(64),
      },
    });
    stepUp.send.mockResolvedValue(new Response(JSON.stringify({ data: { id: 5 } }), { status: 202 }));
    const user = userEvent.setup();
    renderPage();

    await screen.findByText('Jordan Synthetic Contractor');
    await user.click(screen.getByRole('button', { name: 'Select missing W-9s (2)' }));
    await user.click(screen.getByRole('button', { name: 'Review and send W-9 invites' }));

    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByText('Will be sent (2)')).toBeTruthy();
    expect(within(dialog).getByText('j••••@example.test')).toBeTruthy();
    expect(within(dialog).getByText('W-9 link already sent Dec 20. Open request.')).toBeTruthy();
    expect(within(dialog).getByText(/198 bulk W-9 sends left today/)).toBeTruthy();
    expect(api.previewW9).toHaveBeenCalledWith([11, 12]);

    const send = within(dialog).getByRole('button', { name: 'Send 2 W-9 invites' }) as HTMLButtonElement;
    expect(send.disabled).toBe(true);
    await user.click(within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }));
    expect(send.disabled).toBe(false);
    await user.click(send);

    await waitFor(() => expect(stepUp.send).toHaveBeenCalledWith(expect.objectContaining({
      employee_ids: [11, 12], form_kind: 'w9', email_binding_confirmed: true, confirmation_key: 'a'.repeat(64),
    })));
    expect(await screen.findByText('Sending 2 W-9 invites. This page updates as they go out.')).toBeTruthy();
  });

  it('shows no W-9 selection to someone who may not send W-9 invites', async () => {
    const base = tracker();
    api.get.mockResolvedValue({ data: { ...base, permissions: { ...base.permissions, can_send_w9: false } } });
    renderPage();

    await screen.findByText('Jordan Synthetic Contractor');
    expect(screen.queryByLabelText('Select Jordan Synthetic Contractor for a W-9 invite')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Review and send W-9 invites' })).toBeNull();
    expect(screen.queryByTestId('w9-selected-count')).toBeNull();
  });

  it('says once why W-9 invites are off, instead of on every row', async () => {
    const reason = "Digital W-9 isn't turned on for this company. Upload a paper W-9.";
    const base = tracker();
    api.get.mockResolvedValue({ data: { ...base, w9_unavailable: reason,
      rows: base.rows.map((item) => ({ ...item, send_block: reason, default_selected: false })) } });
    renderPage();

    expect(await screen.findByText(new RegExp("W-9 invites can't go out from here yet"))).toBeTruthy();
    expect(screen.getAllByText(new RegExp("Digital W-9 isn't turned on"))).toHaveLength(1);
    expect((screen.getByRole('button', { name: 'Review and send W-9 invites' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('titles a W-9 batch as W-9 invites and lets the sender cancel it', async () => {
    const batch: FormsBatch = {
      id: 5, form_kind: 'w9', status: 'running', started_at: '2026-12-22T00:00:00Z', finished_at: null, started_by: 'Pat Synthetic',
      counts: { selected: 2, excluded: 0, sent: 1, queued: 1, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 0 },
      excluded: [], results: [],
    };
    api.get.mockResolvedValue({ data: tracker({ batch,
      rows: [contractor({ request_line: 'Sending…', awaiting_worker: true, open_request_on: '2026-12-22', default_selected: false })] }) });
    api.cancelBatch.mockResolvedValue({ data: { ...batch, status: 'cancelled' } });
    const user = userEvent.setup();
    renderPage();

    expect(await screen.findByText('Sending W-9 invites')).toBeTruthy();
    expect(screen.getByText('Sending…')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Review and send W-9 invites' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Cancel batch' }));
    expect(api.cancelBatch).toHaveBeenCalledWith(5);
  });
  it('hides cancel on a W-9 batch from someone who may send W-4s but not W-9s, and says how to replace a link left open', async () => {
    const batch: FormsBatch = {
      id: 6, form_kind: 'w9', status: 'running', started_at: '2026-12-22T00:00:00Z', finished_at: null, started_by: 'Pat Synthetic',
      counts: { selected: 1, excluded: 0, sent: 0, queued: 0, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 1 },
      excluded: [], results: [{ employee_id: 11, name: 'Jordan Synthetic Contractor', status: 'revoke_failed', message: null }],
    } as unknown as FormsBatch;
    const base = tracker();
    api.get.mockResolvedValue({ data: { ...base, batch, permissions: { ...base.permissions, can_send_w9: false } } });
    renderPage();

    expect(await screen.findByText('Sending W-9 invites')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Cancel batch' })).toBeNull();
    expect(screen.getByText(/Send a new one from the employee page to replace it\./)).toBeTruthy();
  });

  it('names the select button for redoing everyone, and says why an open link cannot be picked', async () => {
    api.get.mockResolvedValue({ data: tracker({
      setting: { redo_all: true, redo_all_since: '2026-12-01' },
      rows: [contractor({}), contractor({ employee_id: 12, name: 'Morgan Synthetic Contractor', open_request_on: '2026-12-20',
        default_selected: false })],
    }) });
    renderPage();

    expect(await screen.findByRole('button', { name: 'Select W-9s to send (1)' })).toBeTruthy();
    const open = screen.getByLabelText('Select Morgan Synthetic Contractor for a W-9 invite') as HTMLInputElement;
    expect(open.disabled).toBe(true);
    expect(open.title).toBe('W-9 link already open');
  });

  it('asks for the email check again when a refused send brings a new review', async () => {
    api.get.mockResolvedValue({ data: tracker() });
    const review = (key: string) => ({
      data: {
        recipients: [{ employee_id: 11, name: 'Jordan Synthetic Contractor', masked_email: 'j••••@example.test', wording: 'w9_required',
          status_label: 'Missing — no TIN' }],
        excluded: [], max_size: 50, daily_remaining: 200, form_kind: 'w9', email_confirmation_required: true, confirmation_key: key,
      },
    });
    let resolveSecond: (value: ReturnType<typeof review>) => void = () => {};
    api.previewW9.mockResolvedValueOnce(review('1.first'))
      .mockReturnValueOnce(new Promise((resolve) => { resolveSecond = resolve; }));
    stepUp.send.mockResolvedValue(new Response(JSON.stringify({ error: 'changed' }), { status: 422 }));
    const user = userEvent.setup();
    renderPage();

    await screen.findByText('Jordan Synthetic Contractor');
    await user.click(screen.getByLabelText('Select Jordan Synthetic Contractor for a W-9 invite'));
    await user.click(screen.getByRole('button', { name: 'Review and send W-9 invites' }));
    const dialog = await screen.findByRole('dialog');
    const confirm = await within(dialog).findByRole('checkbox', { name: /the email shown is theirs/ }) as HTMLInputElement;
    await user.click(confirm);
    await user.click(within(dialog).getByRole('button', { name: 'Send 1 W-9 invite' }));

    await waitFor(() => expect(api.previewW9).toHaveBeenCalledTimes(2));
    expect(api.previewW9).toHaveBeenLastCalledWith([11]);
    // Until the fresh review arrives, nothing can be ticked or sent.
    expect(await within(dialog).findByText('Checking the list and addresses again…')).toBeTruthy();
    const box = within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }) as HTMLInputElement;
    expect(box.checked).toBe(false);
    expect(box.disabled).toBe(true);
    expect((within(dialog).getByRole('button', { name: 'Send 1 W-9 invite' }) as HTMLButtonElement).disabled).toBe(true);
    expect(within(dialog).getByText('Could not start the W-9 invites.')).toBeTruthy();

    resolveSecond(review('2.second'));
    await waitFor(() => expect(within(dialog).queryByText('Checking the list and addresses again…')).toBeNull());
    const fresh = within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }) as HTMLInputElement;
    expect(fresh.disabled).toBe(false);
    expect(fresh.checked).toBe(false);
  });
});

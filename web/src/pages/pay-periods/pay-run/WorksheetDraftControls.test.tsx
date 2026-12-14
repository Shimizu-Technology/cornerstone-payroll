// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { useCallback, useMemo, useState } from 'react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PayPeriod, PayRunWorksheetDraftPayload, PayRunWorksheetDraftState } from '@/types';
import { WorksheetDraftPromptDialog } from '@/components/payroll/WorksheetDraftPromptDialog';
import { requestWorksheetDraftConfirmation } from '@/services/worksheet-draft-prompt';
import { WORKSHEET_DRAFT_AUTOSAVE_MS, useWorksheetDraft } from './useWorksheetDraft';
import { WorksheetDraftBar, WorksheetDraftGuardDialog } from './WorksheetDraftControls';

const api = vi.hoisted(() => ({ saveWorksheetDraft: vi.fn(), discardWorksheetDraft: vi.fn() }));

vi.mock('@/services/api', () => {
  class ApiError extends Error {
    status: number;
    data?: unknown;
    constructor(message: string, status: number, _details?: unknown, data?: unknown) {
      super(message);
      this.status = status;
      this.data = data;
    }
  }
  return { ApiError, payPeriodsApi: api };
});

const { ApiError } = await import('@/services/api');

const basePeriod = {
  id: 12, company_id: 7, status: 'draft', worksheet_revision: 3, worksheet_draft_enabled: true, worksheet_draft: null,
} as unknown as PayPeriod;

const savedState = (lockVersion: number, payload: unknown): PayRunWorksheetDraftState => ({
  worksheet_revision: 3, worksheet_draft_enabled: true,
  worksheet_draft: { payload: payload as never, lock_version: lockVersion, pending: true, updated_by_name: 'Worksheet Admin', updated_at: new Date().toISOString(), base_calculation_fingerprint: 'fingerprint' },
});

function Harness({ period = basePeriod, onReload = vi.fn(), onDiscarded = vi.fn() }: { period?: PayPeriod; onReload?: () => void; onDiscarded?: () => void }) {
  const [payPeriod, setPayPeriod] = useState(period);
  const [hours, setHours] = useState(0);
  const payload = useMemo<PayRunWorksheetDraftPayload>(() => ({
    employees: Object.fromEntries(hours ? [ [ '30', { hours: { regular: hours, overtime: 0 } } ] ] : []), additional_employee_ids: [],
  }), [hours]);
  const onServerState = useCallback((state: PayRunWorksheetDraftState) => setPayPeriod((current) => ({ ...current, ...state })), []);
  const draft = useWorksheetDraft({ payPeriod, editable: true, calculating: false, payload, onServerState });
  return <>
    <button type="button" onClick={() => setHours((current) => current + 8)}>Add hours</button>
    {draft.enabled && <WorksheetDraftBar draft={draft} busy={false} onReload={onReload}
      onDiscard={async () => { if (await draft.discard()) onDiscarded(); }} />}
  </>;
}

const status = () => screen.getByTestId('worksheet-draft-status');

describe('worksheet draft autosave', () => {
  beforeEach(() => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    api.saveWorksheetDraft.mockReset();
    api.discardWorksheetDraft.mockReset();
  });
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
  });

  it('autosaves after the edits settle, with the versions this tab last saw', async () => {
    api.saveWorksheetDraft.mockImplementation(async (_id: number, body: { payload: unknown }) => savedState(api.saveWorksheetDraft.mock.calls.length, body.payload));
    render(<Harness />);
    expect(status().textContent).toBe('Edits save automatically');

    fireEvent.click(screen.getByRole('button', { name: 'Add hours' }));
    expect(status().textContent).toBe('Unsaved changes');
    act(() => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS - 100); });
    expect(api.saveWorksheetDraft).not.toHaveBeenCalled();
    await act(async () => { vi.advanceTimersByTime(200); });
    await waitFor(() => expect(status().textContent).toBe('Saved just now'));
    expect(api.saveWorksheetDraft).toHaveBeenCalledWith(12, {
      payload: { employees: { '30': { hours: { regular: 8, overtime: 0 } } }, additional_employee_ids: [] },
      expected_lock_version: null, expected_worksheet_revision: 3,
    });

    fireEvent.click(screen.getByRole('button', { name: 'Add hours' }));
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS + 50); });
    await waitFor(() => expect(api.saveWorksheetDraft).toHaveBeenCalledTimes(2));
    expect(api.saveWorksheetDraft.mock.calls[1][1]).toMatchObject({ expected_lock_version: 1, expected_worksheet_revision: 3 });
  });

  it('saves at once from Save draft without moving or resizing the button (UI-07)', async () => {
    api.saveWorksheetDraft.mockImplementation(async (_id: number, body: { payload: unknown }) => savedState(1, body.payload));
    render(<Harness />);
    fireEvent.click(screen.getByRole('button', { name: 'Add hours' }));
    const save = screen.getByRole('button', { name: /Save draft/ });
    const region = status();
    expect(save.className).toContain('min-h-11');
    expect(region.className).toContain('min-h-11');

    fireEvent.click(save);
    expect(api.saveWorksheetDraft).toHaveBeenCalledTimes(1);
    await waitFor(() => expect(status().textContent).toBe('Saved just now'));
    // The same nodes stay in place; the label is still rendered.
    expect(screen.getByRole('button', { name: /Save draft/ })).toBe(save);
    expect(status()).toBe(region);
    expect(save.textContent).toContain('Save draft');
  });

  it('stops autosave on a conflict and offers to reload the other operator’s saved values', async () => {
    const onReload = vi.fn();
    api.saveWorksheetDraft.mockRejectedValue(new ApiError('Changed', 409, undefined, {
      code: 'worksheet_draft_conflict', current_lock_version: 5, current_worksheet_revision: 4,
      updated_by_name: 'Second Operator', updated_at: '2026-12-07T03:04:00Z',
    }));
    render(<Harness onReload={onReload} />);
    fireEvent.click(screen.getByRole('button', { name: 'Add hours' }));
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS + 50); });

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Someone else changed this worksheet');
    expect(alert.textContent).toContain('Second Operator saved changes');
    expect(status().textContent).toBe('Not saved');
    expect((screen.getByRole('button', { name: /Save draft/ }) as HTMLButtonElement).disabled).toBe(true);

    fireEvent.click(screen.getByRole('button', { name: 'Add hours' }));
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS * 2); });
    expect(api.saveWorksheetDraft).toHaveBeenCalledTimes(1);

    fireEvent.click(within(alert).getByRole('button', { name: 'Reload saved values' }));
    expect(onReload).toHaveBeenCalledTimes(1);
  });

  it('discards only after confirmation, checking the draft and revision versions', async () => {
    const onDiscarded = vi.fn();
    api.discardWorksheetDraft.mockResolvedValue({ worksheet_revision: 4, worksheet_draft_enabled: true, worksheet_draft: null });
    const period = { ...basePeriod, worksheet_draft: savedState(2, { employees: { '30': { bonus: 5 } }, additional_employee_ids: [] }).worksheet_draft } as PayPeriod;
    render(<Harness period={period} onDiscarded={onDiscarded} />);

    fireEvent.click(screen.getByRole('button', { name: 'Discard draft' }));
    const dialog = await screen.findByRole('dialog');
    expect(dialog.textContent).toContain('Discard the saved draft?');
    expect(api.discardWorksheetDraft).not.toHaveBeenCalled();
    fireEvent.click(within(dialog).getByRole('button', { name: /Discard draft/ }));
    await waitFor(() => expect(onDiscarded).toHaveBeenCalled());
    expect(api.discardWorksheetDraft).toHaveBeenCalledWith(12, { expected_lock_version: 2, expected_worksheet_revision: 3 });
  });

  it('stays invisible and never saves while payroll.firm_ops is off', async () => {
    render(<Harness period={{ ...basePeriod, worksheet_draft_enabled: false } as PayPeriod} />);
    expect(screen.queryByTestId('worksheet-draft-bar')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Add hours' }));
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS * 3); });
    expect(api.saveWorksheetDraft).not.toHaveBeenCalled();
  });

  it('keeps unsaved true while a divergent autosave is in flight and reconciles after it finishes', async () => {
    let resolveFirst: ((state: PayRunWorksheetDraftState) => void) | undefined;
    api.saveWorksheetDraft
      .mockImplementationOnce(() => new Promise<PayRunWorksheetDraftState>((resolve) => { resolveFirst = resolve; }))
      .mockImplementationOnce(async (_id: number, body: { payload: unknown }) => savedState(2, body.payload));

    function RevertHarness() {
      const [payPeriod, setPayPeriod] = useState(basePeriod);
      const [hours, setHours] = useState(0);
      const payload = useMemo<PayRunWorksheetDraftPayload>(() => ({
        employees: Object.fromEntries(hours ? [ [ '30', { hours: { regular: hours, overtime: 0 } } ] ] : []), additional_employee_ids: [],
      }), [hours]);
      const onServerState = useCallback((state: PayRunWorksheetDraftState) => setPayPeriod((current) => ({ ...current, ...state })), []);
      const draft = useWorksheetDraft({ payPeriod, editable: true, calculating: false, payload, onServerState });
      return <>
        <span data-testid="unsaved-flag">{String(draft.unsaved)}</span>
        <button type="button" onClick={() => setHours(16)}>Set 16</button>
        <button type="button" onClick={() => setHours(0)}>Revert 0</button>
      </>;
    }

    render(<RevertHarness />);
    fireEvent.click(screen.getByRole('button', { name: 'Set 16' }));
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS + 50); });
    expect(api.saveWorksheetDraft).toHaveBeenCalledTimes(1);

    // Revert back to 0 while the PATCH for 16 is still in flight.
    fireEvent.click(screen.getByRole('button', { name: 'Revert 0' }));
    expect(screen.getByTestId('unsaved-flag').textContent).toBe('true');

    await act(async () => {
      resolveFirst?.(savedState(1, { employees: { '30': { hours: { regular: 16, overtime: 0 } } }, additional_employee_ids: [] }));
    });
    expect(screen.getByTestId('unsaved-flag').textContent).toBe('true');

    // Follow-up autosave reconciles the reverted payload to the server.
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS + 50); });
    await waitFor(() => expect(api.saveWorksheetDraft).toHaveBeenCalledTimes(2));
    expect(api.saveWorksheetDraft.mock.calls[1][1]).toMatchObject({
      payload: { employees: {}, additional_employee_ids: [] }, expected_lock_version: 1, expected_worksheet_revision: 3,
    });
    await waitFor(() => expect(screen.getByTestId('unsaved-flag').textContent).toBe('false'));
  });

  it('flags a conflict instead of adopting remote lock versions when a clean tab refreshes without rebuilding inputs', async () => {
    const initial = { ...basePeriod, worksheet_draft: savedState(1, { employees: { '30': { hours: { regular: 8, overtime: 0 } } }, additional_employee_ids: [] }).worksheet_draft } as PayPeriod;
    const remote = { ...basePeriod, worksheet_draft: savedState(2, { employees: { '30': { hours: { regular: 24, overtime: 0 } } }, additional_employee_ids: [] }).worksheet_draft } as PayPeriod;

    function RemoteHarness({ period }: { period: PayPeriod }) {
      const [payPeriod, setPayPeriod] = useState(period);
      const payload = useMemo<PayRunWorksheetDraftPayload>(() => ({
        employees: { '30': { hours: { regular: 8, overtime: 0 } } }, additional_employee_ids: [],
      }), []);
      const onServerState = useCallback((state: PayRunWorksheetDraftState) => setPayPeriod((current) => ({ ...current, ...state })), []);
      const draft = useWorksheetDraft({ payPeriod: period, editable: true, calculating: false, payload, onServerState });
      return <>
        <span data-testid="status">{draft.status}</span>
        <span data-testid="lock">{String(draft.expectedVersions().expected_draft_lock_version)}</span>
        <span data-testid="ignored">{payPeriod.id}</span>
      </>;
    }

    const { rerender } = render(<RemoteHarness period={initial} />);
    expect(screen.getByTestId('status').textContent).toBe('saved');
    expect(screen.getByTestId('lock').textContent).toBe('1');

    rerender(<RemoteHarness period={remote} />);
    await waitFor(() => expect(screen.getByTestId('status').textContent).toBe('conflict'));
    expect(screen.getByTestId('lock').textContent).toBe('1');
  });

  it('adopts the bumped revision cleanly without conflict after own Unapprove marks reloaded', async () => {
    api.saveWorksheetDraft.mockImplementation(async (_id: number, body: { payload: unknown }) => ({
      ...savedState(1, body.payload),
      worksheet_revision: 4,
    }));
    const approved = { ...basePeriod, status: 'approved', worksheet_revision: 3, worksheet_draft: null } as unknown as PayPeriod;
    const unapproved = { ...basePeriod, status: 'calculated', worksheet_revision: 4, worksheet_draft: null } as unknown as PayPeriod;

    function UnapproveHarness() {
      const [payPeriod, setPayPeriod] = useState(approved);
      const [hours, setHours] = useState(0);
      const editable = ['draft', 'calculated'].includes(payPeriod.status);
      const payload = useMemo<PayRunWorksheetDraftPayload>(() => ({
        employees: Object.fromEntries(hours ? [ [ '30', { hours: { regular: hours, overtime: 0 } } ] ] : []), additional_employee_ids: [],
      }), [hours]);
      const onServerState = useCallback((state: PayRunWorksheetDraftState) => setPayPeriod((current) => ({ ...current, ...state })), []);
      const draft = useWorksheetDraft({ payPeriod, editable, calculating: false, payload, onServerState });
      return <>
        <span data-testid="status">{draft.status}</span>
        <button type="button" onClick={() => { setPayPeriod(unapproved); draft.markReloaded(null); }}>Unapprove</button>
        <button type="button" onClick={() => setHours(8)}>Edit hours</button>
      </>;
    }

    render(<UnapproveHarness />);
    expect(screen.getByTestId('status').textContent).toBe('off');
    fireEvent.click(screen.getByRole('button', { name: 'Unapprove' }));
    await waitFor(() => expect(screen.getByTestId('status').textContent).toBe('idle'));

    fireEvent.click(screen.getByRole('button', { name: 'Edit hours' }));
    await act(async () => { vi.advanceTimersByTime(WORKSHEET_DRAFT_AUTOSAVE_MS + 50); });
    await waitFor(() => expect(api.saveWorksheetDraft).toHaveBeenCalledTimes(1));
    expect(api.saveWorksheetDraft).toHaveBeenCalledWith(12, {
      payload: { employees: { '30': { hours: { regular: 8, overtime: 0 } } }, additional_employee_ids: [] },
      expected_lock_version: null,
      expected_worksheet_revision: 4,
    });
  });
});

describe('pending-draft guard and draft prompts', () => {
  afterEach(cleanup);

  it('shows conflict feedback and Reload saved values inside the guard dialog when discard conflicts', () => {
    const onReload = vi.fn();
    render(<WorksheetDraftGuardDialog
      action="Approval"
      canCalculate
      busy={false}
      conflict={{
        error: 'Changed',
        current_lock_version: 2,
        current_worksheet_revision: 4,
        updated_by_name: 'Second Operator',
        updated_at: null,
      }}
      onCalculate={vi.fn()}
      onDiscard={vi.fn().mockResolvedValue(undefined)}
      onReload={onReload}
      onClose={vi.fn()}
    />);
    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent).toContain('Someone else changed this worksheet');
    expect(dialog.textContent).toContain('Second Operator saved changes');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Reload saved values' }));
    expect(onReload).toHaveBeenCalledTimes(1);
  });

  it('pauses an action until staff calculate or discard the draft', async () => {
    const handlers = { onCalculate: vi.fn(), onDiscard: vi.fn().mockResolvedValue(undefined), onClose: vi.fn() };
    const { rerender } = render(<WorksheetDraftGuardDialog action="Approval" canCalculate busy={false} {...handlers} />);
    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent).toContain('Approval is paused');
    expect(dialog.textContent).toContain('saved edits that are not calculated yet');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Calculate payroll' }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    fireEvent.click(within(dialog).getByRole('button', { name: /Discard draft/ }));
    await waitFor(() => expect(handlers.onDiscard).toHaveBeenCalled());
    expect(handlers.onCalculate).toHaveBeenCalled();
    expect(handlers.onClose).toHaveBeenCalled();

    rerender(<WorksheetDraftGuardDialog action="Commit" canCalculate={false} busy={false} {...handlers} />);
    expect(screen.queryByRole('button', { name: 'Calculate payroll' })).toBeNull();
    rerender(<WorksheetDraftGuardDialog action={null} canCalculate busy={false} {...handlers} />);
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('names the overlapping employees and fields before an import replaces draft edits', async () => {
    render(<MemoryRouter><WorksheetDraftPromptDialog /></MemoryRouter>);
    let answer: Promise<boolean> | undefined;
    act(() => {
      answer = requestWorksheetDraftConfirmation({ kind: 'overlap', error: 'Replaces', current_lock_version: 2, current_worksheet_revision: 5,
        updated_by_name: 'Second Operator', updated_at: null, overlapping: [ { employee_id: 30, employee_name: 'Ana Sample', fields: [ 'hours', 'tips' ] } ] });
    });
    const dialog = await screen.findByRole('dialog');
    expect(dialog.textContent).toContain('Replace saved worksheet edits?');
    expect(dialog.textContent).toContain('Ana Sample · hours, tips');
    expect(dialog.textContent).toContain('Second Operator saved them');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Replace those edits' }));
    await expect(answer).resolves.toBe(true);
  });

  it('asks before deleting a run with saved draft edits and keeps it on cancel', async () => {
    render(<MemoryRouter><WorksheetDraftPromptDialog /></MemoryRouter>);
    let answer: Promise<boolean> | undefined;
    act(() => {
      answer = requestWorksheetDraftConfirmation({ kind: 'delete_run', error: 'Pending', current_lock_version: 2, current_worksheet_revision: 5,
        updated_by_name: null, updated_at: null });
    });
    const dialog = await screen.findByRole('dialog');
    expect(dialog.textContent).toContain('Delete this run and its saved worksheet edits?');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Keep the run' }));
    await expect(answer).resolves.toBe(false);
  });
});

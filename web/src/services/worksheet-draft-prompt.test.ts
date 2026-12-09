import { afterEach, describe, expect, it, vi } from 'vitest';
import { registerWorksheetDraftPrompt } from './worksheet-draft-prompt';

vi.hoisted((): void => {
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: { getItem: (): null => null, setItem: (): void => undefined, removeItem: (): void => undefined },
  });
});

import { apiClient, payPeriodsApi } from './api';

const draftState = { current_lock_version: 4, current_worksheet_revision: 9, updated_by_name: 'Second Operator', updated_at: '2026-12-07T03:00:00Z' };

describe('worksheet draft prompts in the API client', () => {
  afterEach(() => vi.restoreAllMocks());

  it('asks before an import replaces saved draft edits, then retries with the confirmed versions', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(Response.json({ code: 'worksheet_draft_overlap', error: 'Replaces draft edits',
        overlapping: [ { employee_id: 3, employee_name: 'Ana Sample', fields: [ 'hours' ] } ], ...draftState }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ applied: [] }));
    const prompt = vi.fn().mockResolvedValue(true);
    const unregister = registerWorksheetDraftPrompt(prompt);
    apiClient.setActiveCompanyId(7);
    try {
      await expect(apiClient.post('/admin/pay_periods/10/apply_timecard_import', { mappings: [] })).resolves.toEqual({ applied: [] });
      expect(prompt).toHaveBeenCalledWith(expect.objectContaining({ kind: 'overlap', updated_by_name: 'Second Operator',
        overlapping: [ { employee_id: 3, employee_name: 'Ana Sample', fields: [ 'hours' ] } ] }));
      expect(JSON.parse(String(fetchMock.mock.calls[1][1]?.body))).toEqual({
        mappings: [], confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 4, expected_worksheet_revision: 9,
      });
    } finally {
      unregister();
    }
  });

  it('keeps the draft and sends nothing more when staff cancel, and prompts only once per request', async () => {
    const overlap = () => Promise.resolve(Response.json({ code: 'worksheet_draft_overlap', overlapping: [], ...draftState }, { status: 409 }));
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(overlap);
    const prompt = vi.fn().mockResolvedValueOnce(false).mockResolvedValueOnce(true);
    const unregister = registerWorksheetDraftPrompt(prompt);
    apiClient.setActiveCompanyId(7);
    try {
      await expect(apiClient.post('/admin/pay_periods/10/apply_import', {})).rejects.toMatchObject({ status: 409, message: 'Kept the saved worksheet draft. Nothing was changed.' });
      expect(fetchMock).toHaveBeenCalledTimes(1);
      await expect(apiClient.post('/admin/pay_periods/10/apply_import', {})).rejects.toMatchObject({ status: 409 });
      expect(fetchMock).toHaveBeenCalledTimes(3);
      expect(prompt).toHaveBeenCalledTimes(2);
    } finally {
      unregister();
    }
  });

  it('asks before deleting a run with saved draft edits and sends the confirmed versions', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(Response.json({ code: 'worksheet_draft_pending', error: 'Pending', ...draftState }, { status: 409 }))
      .mockResolvedValueOnce(new Response(null, { status: 204 }));
    const prompt = vi.fn().mockResolvedValue(true);
    const unregister = registerWorksheetDraftPrompt(prompt);
    apiClient.setActiveCompanyId(7);
    try {
      await expect(payPeriodsApi.delete(10)).resolves.toBeUndefined();
      expect(prompt).toHaveBeenCalledWith(expect.objectContaining({ kind: 'delete_run', current_lock_version: 4 }));
      expect(fetchMock.mock.calls[1][1]?.method).toBe('DELETE');
      expect(JSON.parse(String(fetchMock.mock.calls[1][1]?.body))).toEqual({ expected_lock_version: 4, expected_worksheet_revision: 9 });
    } finally {
      unregister();
    }
  });

  it('leaves pending-draft refusals on other writes, and every draft conflict, to the caller', async () => {
    vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(Response.json({ code: 'worksheet_draft_pending', error: 'Approval is paused', ...draftState }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ code: 'worksheet_draft_conflict', error: 'Changed', ...draftState }, { status: 409 }));
    const prompt = vi.fn();
    const unregister = registerWorksheetDraftPrompt(prompt);
    try {
      await expect(apiClient.post('/admin/pay_periods/10/approve')).rejects.toMatchObject({ status: 409, message: expect.stringContaining('Approval is paused') });
      await expect(payPeriodsApi.saveWorksheetDraft(10, { payload: { employees: {}, additional_employee_ids: [] }, expected_lock_version: 1, expected_worksheet_revision: 2 }))
        .rejects.toMatchObject({ status: 409, data: expect.objectContaining({ code: 'worksheet_draft_conflict', current_lock_version: 4 }) });
      expect(prompt).not.toHaveBeenCalled();
    } finally {
      unregister();
    }
  });
});

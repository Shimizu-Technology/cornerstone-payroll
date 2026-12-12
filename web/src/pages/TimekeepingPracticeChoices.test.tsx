// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { timekeepingPracticeChoicesApi, type PracticeChoicesWorkspace } from '@/services/timekeeping-practice-choices';
import TimekeepingPracticeChoices from './TimekeepingPracticeChoices';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

const workspace: PracticeChoicesWorkspace = {
  catalog: {
    revision: 'rev-1', synced_at: '2026-12-05T01:00:00Z', stale: false, status: 'succeeded',
    last_attempted_at: '2026-12-05T01:00:00Z', last_error_code: null, last_error_message: null, counts: {},
  },
  master: { name: 'Cornerstone Tax', note: 'Add, rename, archive and merge clients, categories and tasks in Cornerstone Tax. Payroll only reads them.' },
  choices: [
    { id: '1', kind: 'client', name: 'Internal – Cornerstone', status: 'active', internal: true, category_id: null, merged_into: null, status_effective_at: null, clock_ins: 0 },
    { id: '2', kind: 'client', name: 'Alpha Co', status: 'merged', internal: false, category_id: null, merged_into: { id: '1', name: 'Internal – Cornerstone' }, status_effective_at: '2026-12-01T03:00:00Z', clock_ins: 3 },
    { id: '3', kind: 'category', name: 'Bookkeeping', status: 'active', internal: false, category_id: null, merged_into: null, status_effective_at: null, clock_ins: null },
    { id: '4', kind: 'task', name: 'Bank reconciliation', status: 'archived', internal: false, category_id: '3', merged_into: null, status_effective_at: null, clock_ins: null },
    { id: '6', kind: 'client', name: 'Delta Co', status: 'archived', internal: false, category_id: null, merged_into: null, status_effective_at: null, clock_ins: 0 },
  ],
};

describe('TimekeepingPracticeChoices', () => {
  it('lists the mirrored choices read-only, marking merged and archived ones and where Tax is the place to edit', async () => {
    vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValue(workspace);
    render(<TimekeepingPracticeChoices />);

    expect(await screen.findByRole('heading', { name: 'Client & task choices' })).toBeTruthy();
    expect(screen.getByText(/in Cornerstone Tax\. Payroll only reads them/)).toBeTruthy();
    expect(screen.getByText('Now Internal – Cornerstone')).toBeTruthy();
    expect(screen.getByText('3 clock-ins')).toBeTruthy();
    expect(screen.getByText('Bank reconciliation · Bookkeeping')).toBeTruthy();
    expect(screen.getByText('Merged')).toBeTruthy();
    // Tax archives clients and deactivates tasks and categories.
    expect(screen.getByText('Archived')).toBeTruthy();
    expect(screen.getByText('Deactivated')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /add|rename|archive|delete/i })).toBeNull();
    expect(screen.queryByRole('textbox')).toBeNull();
  });

  it('refreshes from Tax and reports whether anything changed', async () => {
    vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValue(workspace);
    const refresh = vi.spyOn(timekeepingPracticeChoicesApi, 'refresh').mockResolvedValue({
      ...workspace,
      changed: true,
      choices: [...workspace.choices, { id: '5', kind: 'client', name: 'Gamma Co', status: 'active', internal: false, category_id: null, merged_into: null, status_effective_at: null, clock_ins: 0 }],
    });
    render(<TimekeepingPracticeChoices />);

    await userEvent.click(await screen.findByRole('button', { name: 'Refresh now' }));

    expect(refresh).toHaveBeenCalledOnce();
    expect(await screen.findByText('Choices refreshed from Cornerstone Tax.')).toBeTruthy();
    expect(screen.getByText('Gamma Co')).toBeTruthy();
  });

  it('says plainly when Tax could not be reached and keeps the last choices', async () => {
    vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValue({
      ...workspace,
      catalog: { ...workspace.catalog!, status: 'failed', last_error_code: 'tax_network', last_error_message: "Payroll couldn't reach Cornerstone Tax.", stale: true },
    });
    render(<TimekeepingPracticeChoices />);

    expect(await screen.findByText(/did not work: Payroll couldn't reach Cornerstone Tax\./)).toBeTruthy();
    expect(screen.getByText('Out of date')).toBeTruthy();
    expect(screen.getByText('Alpha Co')).toBeTruthy();
  });

  it('explains a company that has not refreshed yet', async () => {
    vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValue({ ...workspace, catalog: null, choices: [] });
    render(<TimekeepingPracticeChoices />);

    expect(await screen.findByText(/Nothing has been refreshed for this company yet/)).toBeTruthy();
    expect(screen.getByText('No clients yet.')).toBeTruthy();
  });

  it('shows the switched-off notice when Phone clock is off', async () => {
    vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockRejectedValue(new ApiError('Not found', 404));
    render(<TimekeepingPracticeChoices />);

    await waitFor(() => expect(screen.getByText(/Time tracking isn't turned on for this company yet/)).toBeTruthy());
  });

  describe('refresh and load problems', () => {
    it('keeps a refresh failure on screen after the list reloads, for a 403 and a 500', async () => {
      for (const [status, message] of [[403, 'You do not have access to refresh client choices.'], [500, 'Something went wrong on our side.']] as const) {
        cleanup();
        vi.restoreAllMocks();
        const getWorkspace = vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValue(workspace);
        vi.spyOn(timekeepingPracticeChoicesApi, 'refresh').mockRejectedValue(new ApiError(message, status));
        render(<TimekeepingPracticeChoices />);

        await userEvent.click(await screen.findByRole('button', { name: 'Refresh now' }));

        expect(await screen.findByText(message)).toBeTruthy();
        // The list was read again after the failure, and the message is still there.
        await waitFor(() => expect(getWorkspace).toHaveBeenCalledTimes(2));
        await waitFor(() => expect(screen.queryByText('Loading client and task choices…')).toBeNull());
        expect(screen.getByText(message)).toBeTruthy();
        expect(screen.getByText('Alpha Co')).toBeTruthy();
      }
    });

    it('does not let a failed reload replace the refresh failure', async () => {
      vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValueOnce(workspace).mockRejectedValueOnce(new ApiError('Could not load the list.', 500));
      vi.spyOn(timekeepingPracticeChoicesApi, 'refresh').mockRejectedValue(new ApiError('Cornerstone Tax did not answer.', 502));
      render(<TimekeepingPracticeChoices />);

      await userEvent.click(await screen.findByRole('button', { name: 'Refresh now' }));

      expect(await screen.findByText('Cornerstone Tax did not answer.')).toBeTruthy();
      await waitFor(() => expect(timekeepingPracticeChoicesApi.getWorkspace).toHaveBeenCalledTimes(2));
      expect(screen.getByText('Cornerstone Tax did not answer.')).toBeTruthy();
      expect(screen.queryByText('Could not load the list.')).toBeNull();
    });

    it('keeps the Refresh button disabled until the recovery reload finishes after a failed refresh', async () => {
      let resolveRecovery!: (value: PracticeChoicesWorkspace) => void;
      const recoveryPromise = new Promise<PracticeChoicesWorkspace>((resolve) => { resolveRecovery = resolve; });
      vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace)
        .mockReturnValueOnce(recoveryPromise);
      vi.spyOn(timekeepingPracticeChoicesApi, 'refresh').mockRejectedValue(new ApiError('Cornerstone Tax did not answer.', 502));
      render(<TimekeepingPracticeChoices />);

      await userEvent.click(await screen.findByRole('button', { name: 'Refresh now' }));

      expect(await screen.findByText('Cornerstone Tax did not answer.')).toBeTruthy();
      expect((screen.getByRole('button', { name: 'Refreshing…' }) as HTMLButtonElement).disabled).toBe(true);

      resolveRecovery(workspace);
      await waitFor(() => expect((screen.getByRole('button', { name: 'Refresh now' }) as HTMLButtonElement).disabled).toBe(false));
    });

    it('says the list is already up to date when nothing changed', async () => {
      vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockResolvedValue(workspace);
      vi.spyOn(timekeepingPracticeChoicesApi, 'refresh').mockResolvedValue({ ...workspace, changed: false });
      render(<TimekeepingPracticeChoices />);

      await userEvent.click(await screen.findByRole('button', { name: 'Refresh now' }));

      expect(await screen.findByText('Already up to date with Cornerstone Tax.')).toBeTruthy();
      expect(screen.queryByText('Choices refreshed from Cornerstone Tax.')).toBeNull();
    });

    it('shows the problem when the list cannot be loaded at first', async () => {
      vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockRejectedValue(new ApiError('The server had a problem.', 500));
      render(<TimekeepingPracticeChoices />);

      expect(await screen.findByText('The server had a problem.')).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Refresh now' })).toBeNull();
    });

    it('tells a company that is not the practice company so, instead of saying Phone clock is off', async () => {
      vi.spyOn(timekeepingPracticeChoicesApi, 'getWorkspace').mockRejectedValue(new ApiError('Not found', 404, undefined, { code: 'practice_company_only' }));
      render(<TimekeepingPracticeChoices />);

      expect(await screen.findByText(/only available to the organization's practice company/)).toBeTruthy();
      expect(screen.queryByText(/Phone clock is switched off/)).toBeNull();
    });
  });
});

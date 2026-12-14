// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  externalWorkforceHistoryApi,
  type WorkforceHistoryIndex,
  type WorkforceMapping,
  type WorkforceMappingPage,
} from '@/services/external-workforce-history';
import ExternalWorkforceHistory from './ExternalWorkforceHistory';

const index: WorkforceHistoryIndex = {
  record_types: ['worker', 'time_entry', 'leave_request'],
  employees: [
    { id: 21, name: 'Ana Cruz', status: 'active' },
    { id: 22, name: 'Ben Santos', status: 'terminated' },
  ],
  snapshots: [
    {
      id: 5,
      source_system: 'aire',
      snapshot_key: 'aire-full-2026-12-07',
      contract_version: 1,
      status: 'completed',
      attempt_count: 2,
      expected_record_count: 3,
      stored_record_count: 3,
      bundle_sha256: 'a'.repeat(64),
      manifest_sha256: 'b'.repeat(64),
      created_at: '2026-12-07T09:00:00Z',
      last_attempt_at: '2026-12-07T09:05:00Z',
      completed_at: '2026-12-07T09:06:00Z',
      verified_at: null,
      last_failure: { code: 'interrupted', detail: 'connection reset', failed_at: '2026-12-07T09:02:00Z' },
    },
  ],
  mapping_counts: { total: 2, by_worker_status: { current: 1, former: 1 }, by_disposition: {}, by_login_link_status: {} },
};

const ana: WorkforceMapping = {
  id: 40,
  lock_version: 0,
  source_system: 'aire',
  source_worker_id: '11',
  source_display_name: 'Ana Cruz',
  source_email: 'ana@harborfinch.test',
  worker_status: 'current',
  worker_record_id: 900,
  snapshot_id: 5,
  disposition: 'proposed',
  disposition_source: 'system',
  proposal_basis: 'email_and_name',
  proposed_employee: { id: 21, name: 'Ana Cruz', status: 'active' },
  candidates: [{ id: 21, name: 'Ana Cruz', status: 'active' }],
  employee: null,
  decision: null,
  login_link: { status: 'unverified', payroll_login_linked: false, by: null, at: null, note: null },
};

const ben: WorkforceMapping = {
  ...ana,
  id: 41,
  source_worker_id: '12',
  source_display_name: 'Ben Santos',
  source_email: null,
  worker_status: 'former',
  disposition: 'unmatched',
  proposal_basis: null,
  proposed_employee: null,
  candidates: [],
};

const page = (mappings: WorkforceMapping[]): WorkforceMappingPage => ({ filter: 'all', page: 1, per_page: 50, total: mappings.length, mappings });

describe('ExternalWorkforceHistory', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    vi.spyOn(externalWorkforceHistoryApi, 'getIndex').mockResolvedValue(index);
  });

  afterEach(() => {
    cleanup();
  });

  it('shows snapshots, retrieves an original record and checks checksums', async () => {
    vi.spyOn(externalWorkforceHistoryApi, 'getMappings').mockResolvedValue(page([ana]));
    const recordsSpy = vi.spyOn(externalWorkforceHistoryApi, 'getRecords').mockResolvedValue({
      snapshot_id: 5,
      page: 1,
      per_page: 50,
      total: 1,
      records: [{ id: 77, record_type: 'time_entry', source_id: '501', payload_sha256: 'c'.repeat(64), payload_bytesize: 40, chunk_index: 1, created_at: '2026-12-07T09:06:00Z' }],
    });
    vi.spyOn(externalWorkforceHistoryApi, 'getRecord').mockResolvedValue({
      record_id: 77,
      snapshot_id: 5,
      source_system: 'aire',
      record_type: 'time_entry',
      source_id: '501',
      chunk_index: 1,
      payload_sha256: 'c'.repeat(64),
      computed_sha256: 'c'.repeat(64),
      payload_bytesize: 40,
      verified: true,
      canonical_payload: '{"hours":"8.00","id":501}',
    });
    const verifySpy = vi.spyOn(externalWorkforceHistoryApi, 'verifySnapshot').mockResolvedValue({
      snapshot_id: 5,
      snapshot_key: 'aire-full-2026-12-07',
      status: 'verified',
      verified: true,
      record_total: 3,
      expected_record_total: 3,
      bundle_sha256: { recorded: 'a'.repeat(64), computed: 'a'.repeat(64) },
      record_failures: [],
    });

    render(<ExternalWorkforceHistory />);

    expect(await screen.findByText('aire-full-2026-12-07')).toBeTruthy();
    expect(screen.getByText(/Imported · 3 of 3 records · 2 attempts/)).toBeTruthy();
    expect(screen.getByText(/Earlier attempt stopped: connection reset/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Browse records/ }));
    await waitFor(() => expect(recordsSpy).toHaveBeenCalledWith(5, { record_type: undefined, source_id: undefined }));
    fireEvent.click(await screen.findByRole('button', { name: 'View original' }));
    const original = await screen.findByLabelText('Original record');
    expect(within(original).getByText(/Matches its checksum/)).toBeTruthy();
    expect(within(original).getByText('{"hours":"8.00","id":501}')).toBeTruthy();

    const verifyButton = screen.getByRole('button', { name: /Check checksums/ });
    fireEvent.click(verifyButton);
    await waitFor(() => expect(verifySpy).toHaveBeenCalledWith(5));
    expect(await screen.findByText('All 3 records match their checksums.')).toBeTruthy();
  });

  it('filters workers and records a decision with a reason, keeping sign-in checks separate', async () => {
    const mappingsSpy = vi.spyOn(externalWorkforceHistoryApi, 'getMappings').mockResolvedValue(page([ana, ben]));
    const decisionSpy = vi.spyOn(externalWorkforceHistoryApi, 'recordDisposition').mockResolvedValue({
      mapping: {
        ...ana,
        lock_version: 1,
        disposition: 'matched',
        disposition_source: 'operator',
        employee: { id: 21, name: 'Ana Cruz', status: 'active' },
        decision: { by: 'Rosa Admin', at: '2026-12-07T10:00:00Z', reason: 'Email and name match' },
      },
    });
    const loginSpy = vi.spyOn(externalWorkforceHistoryApi, 'recordLoginLink');

    render(<ExternalWorkforceHistory />);

    const anaCard = (await screen.findByText('Ana Cruz', { selector: 'p' })).closest('li') as HTMLElement;
    expect(within(anaCard).getByText(/Suggested: Ana Cruz \(same email and name\)/)).toBeTruthy();
    // A current worker without a Payroll sign-in cannot be marked checked.
    expect((within(anaCard).getByRole('button', { name: 'Sign-in checked' }) as HTMLButtonElement).disabled).toBe(true);

    const save = within(anaCard).getByRole('button', { name: 'Save decision' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    fireEvent.change(within(anaCard).getByLabelText('Why'), { target: { value: 'Email and name match' } });
    expect(save.disabled).toBe(false);
    fireEvent.click(save);
    await waitFor(() => expect(decisionSpy).toHaveBeenCalledWith(40, {
      disposition: 'matched',
      employee_id: 21,
      reason: 'Email and name match',
      lock_version: 0,
    }));
    const matched = await screen.findByText('Matched to Ana Cruz');
    // The summary sits below the form, so saving never moves the Save button (UI-07).
    expect(save.compareDocumentPosition(matched) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(loginSpy).not.toHaveBeenCalled();

    const benCard = screen.getByText('Ben Santos', { selector: 'p' }).closest('li') as HTMLElement;
    expect(within(benCard).getByLabelText('Decision')).toBeTruthy();
    expect(within(benCard).getByRole('option', { name: 'Former worker, keep history only' })).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Former' }));
    await waitFor(() => expect(mappingsSpy).toHaveBeenLastCalledWith({ filter: 'former', q: undefined, page: 1 }));
    expect(screen.getByRole('button', { name: 'Former' }).getAttribute('aria-pressed')).toBe('true');
  });

  it('leaves the employee blank for an ambiguous worker until the operator chooses one', async () => {
    const cruz: WorkforceMapping = {
      ...ana,
      id: 42,
      source_worker_id: '13',
      source_display_name: 'Chris Cruz',
      disposition: 'ambiguous',
      proposal_basis: null,
      proposed_employee: null,
      candidates: [
        { id: 21, name: 'Ana Cruz', status: 'active' },
        { id: 22, name: 'Ben Santos', status: 'terminated' },
      ],
    };
    vi.spyOn(externalWorkforceHistoryApi, 'getMappings').mockResolvedValue(page([cruz]));
    const decisionSpy = vi.spyOn(externalWorkforceHistoryApi, 'recordDisposition').mockResolvedValue({
      mapping: { ...cruz, lock_version: 1, disposition: 'matched', disposition_source: 'operator', employee: { id: 22, name: 'Ben Santos', status: 'terminated' } },
    });

    render(<ExternalWorkforceHistory />);

    const card = (await screen.findByText('Chris Cruz', { selector: 'p' })).closest('li') as HTMLElement;
    expect(within(card).getByText(/Possible employees: Ana Cruz, Ben Santos/)).toBeTruthy();
    const employee = within(card).getByLabelText('Payroll employee') as HTMLSelectElement;
    expect(employee.value).toBe('');
    // A reason alone is not enough: matching needs an explicit employee.
    fireEvent.change(within(card).getByLabelText('Why'), { target: { value: 'Checked hire records' } });
    const save = within(card).getByRole('button', { name: 'Save decision' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);

    fireEvent.change(employee, { target: { value: '22' } });
    expect(save.disabled).toBe(false);
    fireEvent.click(save);
    await waitFor(() => expect(decisionSpy).toHaveBeenCalledWith(42, {
      disposition: 'matched',
      employee_id: 22,
      reason: 'Checked hire records',
      lock_version: 0,
    }));
  });

  it('explains a refused save without moving the form', async () => {
    vi.spyOn(externalWorkforceHistoryApi, 'getMappings').mockResolvedValue(page([ben]));
    vi.spyOn(externalWorkforceHistoryApi, 'recordLoginLink').mockRejectedValue(new Error('Describe the mismatch in at least 3 characters.'));

    render(<ExternalWorkforceHistory />);

    const benCard = (await screen.findByText('Ben Santos', { selector: 'p' })).closest('li') as HTMLElement;
    fireEvent.change(within(benCard).getByLabelText('Sign-in note'), { target: { value: 'AIRE login belongs to a manager' } });
    fireEvent.click(within(benCard).getByRole('button', { name: 'Flag a problem' }));
    expect(await screen.findByRole('alert')).toBeTruthy();
    expect(screen.getByRole('alert').textContent).toContain('Describe the mismatch');
  });

  it('pages through workers past the first 50 and shows the sign-in note', async () => {
    const flagged: WorkforceMapping = {
      ...ben,
      login_link: { status: 'mismatch_flagged', payroll_login_linked: false, by: 'Rosa Admin', at: '2026-12-07T10:00:00Z', note: 'AIRE login belongs to a manager' },
    };
    const mappingsSpy = vi.spyOn(externalWorkforceHistoryApi, 'getMappings').mockImplementation(async ({ page = 1 }) => ({
      filter: 'all', page, per_page: 50, total: 120, mappings: page === 1 ? [ana] : page === 2 ? [flagged] : [],
    }));

    render(<ExternalWorkforceHistory />);

    expect(await screen.findByText('Showing 1–1 of 120')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Previous' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    await waitFor(() => expect(mappingsSpy).toHaveBeenLastCalledWith({ filter: 'all', q: undefined, page: 2 }));
    expect(await screen.findByText('Showing 51–51 of 120')).toBeTruthy();
    expect(screen.getByText('AIRE login belongs to a manager')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Previous' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('keeps the newest records answer when an older request finishes last', async () => {
    vi.spyOn(externalWorkforceHistoryApi, 'getMappings').mockResolvedValue(page([ana]));
    const row = (id: number, sourceId: string) => ({
      id, record_type: 'time_entry', source_id: sourceId, payload_sha256: 'c'.repeat(64), payload_bytesize: 40, chunk_index: 0, created_at: '2026-12-07T09:06:00Z',
    });
    const resolvers: Array<(value: Awaited<ReturnType<typeof externalWorkforceHistoryApi.getRecords>>) => void> = [];
    vi.spyOn(externalWorkforceHistoryApi, 'getRecords').mockImplementation(() => new Promise((resolve) => { resolvers.push(resolve); }));

    render(<ExternalWorkforceHistory />);
    await screen.findByText('aire-full-2026-12-07');
    fireEvent.click(screen.getByRole('button', { name: /Browse records/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Find records' }));
    await waitFor(() => expect(resolvers).toHaveLength(2));

    resolvers[1]({ snapshot_id: 5, page: 1, per_page: 50, total: 1, records: [row(2, '222')] });
    expect(await screen.findByText('#222')).toBeTruthy();
    resolvers[0]({ snapshot_id: 5, page: 1, per_page: 50, total: 1, records: [row(1, '111')] });
    await waitFor(() => expect(screen.queryByText('#111')).toBeNull());
    expect(screen.getByText('#222')).toBeTruthy();
  });
});

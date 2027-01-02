// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { clientTimekeepingAssignmentsApi, parseTimeToMinutes, timekeepingAssignmentsApi, type TimekeepingAssignmentsWorkspace, type TimekeepingWorkerDetail } from '@/services/timekeeping-assignments';
import TimekeepingAssignments from './TimekeepingAssignments';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  setClerkImpersonating(false);
});

const workspaceFixture: TimekeepingAssignmentsWorkspace = {
  company_id: 7,
  timezone: 'Pacific/Guam',
  workweek_starts_on_weekday: 0,
  sites: [
    { id: 1, name: 'North Yard', code: 'NY', timezone: 'Pacific/Guam', status: 'active', archived_at: null },
    { id: 11, name: 'South Depot', code: 'SD', timezone: 'Pacific/Guam', status: 'active', archived_at: null },
  ],
  review_groups: [
    { id: 2, name: 'Field Crew A', code: null, status: 'active', archived_at: null },
  ],
  work_categories: [
    { id: 3, name: 'Installation', code: 'INST', status: 'active', archived_at: null },
    { id: 13, name: 'Inspection', code: 'INSP', status: 'active', archived_at: null },
  ],
  schedules: [
    {
      id: 4,
      name: 'Weekday Day',
      timezone: 'Pacific/Guam',
      workdays: [1, 2, 3, 4, 5],
      start_time_minutes: 480,
      end_time_minutes: 1020,
      crosses_midnight: false,
      early_clock_in_minutes: 5,
      status: 'active',
      archived_at: null,
    },
  ],
  workers: [
    {
      employee_id: 55,
      full_name: 'Alex Rivera',
      status: 'active',
      assignment: null,
      evidence_count: 55,
    },
    {
      employee_id: 66,
      full_name: 'Morgan Santos',
      status: 'active',
      assignment: null,
      evidence_count: 0,
    },
  ],
};

const workerADetail: TimekeepingWorkerDetail = {
  employee: { id: 55, full_name: 'Alex Rivera', status: 'active' },
  current_assignment: {
    id: 10,
    employee_id: 55,
    version: 1,
    status: 'active',
    assigned_at: '2026-12-05T08:00:00Z',
    assigned_by_name: 'Manager',
    superseded_at: null,
    schedule: workspaceFixture.schedules[0],
    review_group: workspaceFixture.review_groups[0],
    sites: [{ ...workspaceFixture.sites[0], is_primary: true }],
    work_categories: [workspaceFixture.work_categories[0]],
  },
  assignment_history: [],
  work_choice_evidence: [
    {
      id: 99,
      worker_assignment_id: 12,
      site_id: 1,
      site_name: 'North Yard',
      site_status: 'archived',
      work_category_id: 3,
      work_category_name: 'Installation',
      work_category_status: 'active',
      schedule_id: 4,
      schedule_name: 'Weekday Day',
      schedule_status: 'active',
      review_group_id: 2,
      review_group_name: 'Field Crew A',
      review_group_status: 'active',
      note: 'Historical shift',
      recorded_at: '2026-12-05T08:00:00Z',
      work_date: '2026-12-05',
      timezone: 'Pacific/Guam',
    },
  ],
  work_choice_evidence_pagination: {
    page: 1,
    per_page: 50,
    total_count: 55,
    total_pages: 2,
    has_more: true,
    next_page: 2,
    prev_page: null,
  },
};

const workerBDetail: TimekeepingWorkerDetail = {
  employee: { id: 66, full_name: 'Morgan Santos', status: 'active' },
  current_assignment: {
    id: 20,
    employee_id: 66,
    version: 1,
    status: 'active',
    assigned_at: '2026-12-05T08:00:00Z',
    assigned_by_name: 'Manager',
    superseded_at: null,
    schedule: null,
    review_group: null,
    sites: [{ ...workspaceFixture.sites[1], is_primary: true }],
    work_categories: [workspaceFixture.work_categories[1]],
  },
  assignment_history: [],
  work_choice_evidence: [],
  work_choice_evidence_pagination: {
    page: 1,
    per_page: 50,
    total_count: 0,
    total_pages: 1,
    has_more: false,
    next_page: null,
    prev_page: null,
  },
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

describe('parseTimeToMinutes', () => {
  it('accepts valid HH:MM including midnight and rejects empty or invalid strings', () => {
    expect(parseTimeToMinutes('00:00')).toBe(0);
    expect(parseTimeToMinutes('08:30')).toBe(510);
    expect(parseTimeToMinutes('23:59')).toBe(1439);
    expect(parseTimeToMinutes('')).toBeNull();
    expect(parseTimeToMinutes('24:00')).toBeNull();
    expect(parseTimeToMinutes('bad')).toBeNull();
  });
});

describe('TimekeepingAssignments', () => {
  it('shows reviewers during Sign in as but no assign or revoke, and says why once', async () => {
    setClerkImpersonating(true);
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue({
      ...workspaceFixture,
      can_manage_reviewers: true,
      review_groups: [{ ...workspaceFixture.review_groups[0], reviewers: [{ user_id: 101, user_name: 'Taylor Reed' }] }],
      eligible_reviewers: [{ id: 102, name: 'Casey Cruz', email: '', role: 'manager' }],
    } as TimekeepingAssignmentsWorkspace);

    render(<TimekeepingAssignments />);
    expect(await screen.findByText('Taylor Reed')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: 'Assign reviewer' })).toBeNull();
    expect(screen.queryByRole('button', { name: /^Revoke / })).toBeNull();
    expect(screen.queryByRole('combobox', { name: 'Select reviewer for Field Crew A' })).toBeNull();
    // Ordinary set-up still works.
    expect(screen.getByRole('button', { name: 'Add group' })).toBeTruthy();
  });

  it('clears a selected reviewer when a refreshed catalog drops that candidate', async () => {
    const user = userEvent.setup();
    const removedReviewer = { id: 101, name: 'Taylor Reed', email: '', role: 'manager' };
    const availableReviewer = { id: 102, name: 'Casey Cruz', email: '', role: 'manager' };
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace')
      .mockResolvedValueOnce({ ...workspaceFixture, eligible_reviewers: [removedReviewer, availableReviewer] })
      .mockResolvedValue({ ...workspaceFixture, eligible_reviewers: [availableReviewer] });
    vi.spyOn(timekeepingAssignmentsApi, 'createReviewGroup').mockResolvedValue({
      review_group: { id: 99, name: 'Night Crew', code: null, status: 'active', archived_at: null },
    });
    const assign = vi.spyOn(timekeepingAssignmentsApi, 'assignReviewer');

    render(<TimekeepingAssignments />);
    const reviewerSelect = await screen.findByRole<HTMLSelectElement>('combobox', {
      name: 'Select reviewer for Field Crew A',
    });
    const assignButton = screen.getByRole<HTMLButtonElement>('button', { name: 'Assign reviewer' });
    await user.selectOptions(reviewerSelect, String(removedReviewer.id));
    expect(assignButton.disabled).toBe(false);

    await user.type(screen.getByRole('textbox', { name: 'Review group name' }), 'Night Crew');
    await user.click(screen.getByRole('button', { name: 'Add group' }));
    await waitFor(() => expect(screen.queryByRole('option', { name: 'Taylor Reed (manager)' })).toBeNull());

    expect(reviewerSelect.value).toBe('');
    expect(assignButton.disabled).toBe(true);
    await user.click(assignButton);
    expect(assign).not.toHaveBeenCalled();
  });

  it('prevents out-of-order worker A response from overwriting worker B or saving A choices to B', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);

    const defA = deferred<TimekeepingWorkerDetail>();
    const defB = deferred<TimekeepingWorkerDetail>();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail').mockImplementation((employeeId: number) => (
      employeeId === 55 ? defA.promise : defB.promise
    ));

    const assignSpy = vi.spyOn(timekeepingAssignmentsApi, 'assignWorker').mockResolvedValue({
      assignment: workerBDetail.current_assignment!,
    });

    render(<TimekeepingAssignments />);
    await screen.findByText('Alex Rivera');

    const manageButtons = screen.getAllByRole('button', { name: 'Manage' });
    await user.click(manageButtons[0]); // Worker A
    expect(screen.getByText('Loading worker assignment…')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save worker assignment' })).toBeNull();

    // Switch to Worker B before A resolves.
    await user.click(manageButtons[1]); // Worker B
    expect(screen.getByText('Loading worker assignment…')).toBeTruthy();

    // Worker B resolves first.
    defB.resolve(workerBDetail);
    expect(await screen.findByText('Assign Morgan Santos')).toBeTruthy();

    // Delayed Worker A response resolves late and MUST be ignored.
    defA.resolve(workerADetail);
    await waitFor(() => {
      expect(screen.getByText('Assign Morgan Santos')).toBeTruthy();
    });

    // Saving submits Worker B's choices (site 11, category 13) to Worker B (66), never A's (1, 3).
    await user.click(screen.getByRole('button', { name: 'Save worker assignment' }));
    await waitFor(() => {
      expect(assignSpy).toHaveBeenCalledWith(66, {
        schedule_id: null,
        review_group_id: null,
        site_ids: [11],
        primary_site_id: 11,
        work_category_ids: [13],
        flexible_hours: false,
      });
    });
  });

  it('saves the Flexible hours exemption with the worker assignment', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail').mockResolvedValue({
      ...workerBDetail,
      current_assignment: { ...workerBDetail.current_assignment!, flexible_hours: false },
    });
    const assignSpy = vi.spyOn(timekeepingAssignmentsApi, 'assignWorker').mockResolvedValue({
      assignment: { ...workerBDetail.current_assignment!, flexible_hours: true },
    });

    render(<TimekeepingAssignments />);
    await screen.findByText('Morgan Santos');
    await user.click(screen.getAllByRole('button', { name: 'Manage' })[1]);
    const flexible = await screen.findByRole('checkbox', { name: /Flexible hours/ });
    expect((flexible as HTMLInputElement).checked).toBe(false);
    await user.click(flexible);
    await user.click(screen.getByRole('button', { name: 'Save worker assignment' }));
    await waitFor(() => {
      expect(assignSpy).toHaveBeenCalledWith(66, expect.objectContaining({ flexible_hours: true }));
    });
  });

  it('starts a new worker on the company’s Flexible hours default, and keeps a saved choice', async () => {
    const flexible = async (detail: TimekeepingWorkerDetail) => {
      vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue({ ...workspaceFixture, flexible_hours_default: true });
      vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail').mockResolvedValue(detail);
      const user = userEvent.setup();
      render(<TimekeepingAssignments />);
      await screen.findByText('Morgan Santos');
      await user.click(screen.getAllByRole('button', { name: 'Manage' })[1]);
      const checked = (await screen.findByRole<HTMLInputElement>('checkbox', { name: /Flexible hours/ })).checked;
      cleanup();
      return checked;
    };
    expect(await flexible({ ...workerBDetail, current_assignment: null })).toBe(true);
    expect(await flexible({ ...workerBDetail, current_assignment: { ...workerBDetail.current_assignment!, flexible_hours: false } })).toBe(false);
  });

  it('paginates historical work choice evidence and preserves unsaved draft across unrelated catalog reloads', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);
    const detailPage2: TimekeepingWorkerDetail = {
      ...workerADetail,
      work_choice_evidence: [
        {
          ...workerADetail.work_choice_evidence[0],
          id: 40,
          site_name: 'Legacy Pier',
          work_category_name: 'Old Repair',
        },
      ],
      work_choice_evidence_pagination: {
        page: 2,
        per_page: 50,
        total_count: 55,
        total_pages: 2,
        has_more: false,
        next_page: null,
        prev_page: 1,
      },
    };
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail').mockImplementation((_id, opts) => (
      Promise.resolve(opts?.evidencePage === 2 ? detailPage2 : workerADetail)
    ));
    vi.spyOn(timekeepingAssignmentsApi, 'createReviewGroup').mockResolvedValue({
      review_group: { id: 99, name: 'Night Crew', code: null, status: 'active', archived_at: null },
    });

    render(<TimekeepingAssignments />);
    await screen.findByText('Alex Rivera');

    await user.click(screen.getAllByRole('button', { name: 'Manage' })[0]);
    expect(await screen.findByText('Assign Alex Rivera')).toBeTruthy();

    // Modify unsaved draft: check South Depot.
    const southDepotCheckbox = screen.getByLabelText('South Depot') as HTMLInputElement;
    expect(southDepotCheckbox.checked).toBe(false);
    await user.click(southDepotCheckbox);
    expect(southDepotCheckbox.checked).toBe(true);

    // Unrelated catalog mutation (adding a review group) must NOT wipe the unsaved draft!
    await user.type(screen.getByLabelText('Review group name'), 'Night Crew');
    await user.click(screen.getByRole('button', { name: 'Add group' }));
    expect(await screen.findByText('Review group added.')).toBeTruthy();
    expect((screen.getByLabelText('South Depot') as HTMLInputElement).checked).toBe(true);

    // Paginate historical evidence to page 2 while keeping draft intact.
    expect(screen.getByText('Page 1 of 2 (55 total)')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText(/Legacy Pier \(archived\) · Old Repair/)).toBeTruthy();
    expect((screen.getByLabelText('South Depot') as HTMLInputElement).checked).toBe(true);
  });

  it('refreshes the newly selected worker on their page after a prior catalog save', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);
    const detail = vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail').mockImplementation((employeeId, options) => {
      if (employeeId === 66) return Promise.resolve(workerBDetail);
      if (options?.evidencePage !== 2) return Promise.resolve(workerADetail);
      return Promise.resolve({
        ...workerADetail,
        work_choice_evidence_pagination: {
          page: 2, per_page: 50, total_count: 55, total_pages: 2, has_more: false, next_page: null, prev_page: 1,
        },
      });
    });
    const save = deferred<Awaited<ReturnType<typeof timekeepingAssignmentsApi.createReviewGroup>>>();
    vi.spyOn(timekeepingAssignmentsApi, 'createReviewGroup').mockReturnValue(save.promise);

    render(<TimekeepingAssignments />);
    await screen.findByText('Alex Rivera');
    await user.click(screen.getAllByRole('button', { name: 'Manage' })[0]);
    await user.click(await screen.findByRole('button', { name: 'Next' }));
    await screen.findByText('Page 2 of 2 (55 total)');
    await user.type(screen.getByLabelText('Review group name'), 'Night Crew');
    await user.click(screen.getByRole('button', { name: 'Add group' }));
    await user.click(screen.getAllByRole('button', { name: 'Manage' })[1]);
    await screen.findByText('Assign Morgan Santos');

    save.resolve({
      review_group: { id: 99, name: 'Night Crew', code: null, status: 'active', archived_at: null },
    });
    await waitFor(() => expect(detail.mock.calls.filter(([id]) => id === 66)).toEqual([
      [66, { evidencePage: 1 }],
      [66, { evidencePage: 1 }],
    ]));
  });

  it('reports a saved site whose page reload fails as one warning', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace')
      .mockResolvedValueOnce(workspaceFixture)
      .mockRejectedValueOnce(new Error('Schedules did not load.'));
    vi.spyOn(timekeepingAssignmentsApi, 'createSite').mockResolvedValue({
      site: { id: 12, name: 'East Pier', code: null, timezone: 'Pacific/Guam', status: 'active', archived_at: null },
    } as Awaited<ReturnType<typeof timekeepingAssignmentsApi.createSite>>);

    render(<TimekeepingAssignments />);
    await user.type(await screen.findByRole('textbox', { name: 'Site name' }), 'East Pier');
    await user.click(screen.getByRole('button', { name: 'Add site' }));

    expect(await screen.findByText("Site added. The page couldn't refresh; reload to see the latest.")).toBeTruthy();
    expect(screen.queryByText('Schedules did not load.')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('reports a saved catalog change whose worker detail reload fails as one warning', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail')
      .mockResolvedValueOnce(workerADetail)
      .mockRejectedValueOnce(new Error('Worker detail did not load.'));
    vi.spyOn(timekeepingAssignmentsApi, 'createSite').mockResolvedValue({
      site: { id: 12, name: 'East Pier', code: null, timezone: 'Pacific/Guam', status: 'active', archived_at: null },
    } as Awaited<ReturnType<typeof timekeepingAssignmentsApi.createSite>>);

    render(<TimekeepingAssignments />);
    await screen.findByText('Alex Rivera');
    await user.click(screen.getAllByRole('button', { name: 'Manage' })[0]);
    await screen.findByText('Assign Alex Rivera');
    await user.type(screen.getByRole('textbox', { name: 'Site name' }), 'East Pier');
    await user.click(screen.getByRole('button', { name: 'Add site' }));

    expect(await screen.findByText("Site added. The page couldn't refresh; reload to see the latest.")).toBeTruthy();
    expect(screen.queryByText('Worker detail did not load.')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('describes the page in plain words with no demo wording', async () => {
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);

    render(<TimekeepingAssignments />);
    const subtitle = await screen.findByText(/Set up schedules, sites, review groups, and work categories for your team/);
    expect(subtitle.textContent).not.toMatch(/demo/i);
  });

  it('shows switched-off alert when Phone clock is off', async () => {
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockRejectedValue(
      new ApiError('Phone clock is switched off', 404),
    );

    render(<TimekeepingAssignments />);
    expect(await screen.findByText(/Time tracking isn't turned on for this company yet/i)).toBeTruthy();
  });

  it('renames an active site with inline validation and server error handling', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace')
      .mockResolvedValueOnce(workspaceFixture)
      .mockResolvedValue({
        ...workspaceFixture,
        sites: [
          { ...workspaceFixture.sites[0], name: 'North Yard Main', code: 'NYM' },
          workspaceFixture.sites[1],
        ],
      });
    const updateSpy = vi.spyOn(timekeepingAssignmentsApi, 'updateSite')
      .mockRejectedValueOnce(new ApiError('An active site with that name or code already exists.', 409))
      .mockResolvedValueOnce({
        site: { ...workspaceFixture.sites[0], name: 'North Yard Main', code: 'NYM' },
      });

    render(<TimekeepingAssignments />);
    const row = await screen.findByTestId('site-row-1');
    const renameButton = row.querySelector('button');
    expect(renameButton?.textContent).toBe('Rename');
    await user.click(renameButton!);

    const dialog = await screen.findByRole('dialog');
    const nameInput = dialog.querySelector<HTMLInputElement>('#rename-site-name')!;
    const codeInput = dialog.querySelector<HTMLInputElement>('#rename-site-code')!;
    expect(nameInput.value).toBe('North Yard');
    expect(codeInput.value).toBe('NY');

    // Blank name shows inline validation error without calling API.
    await user.clear(nameInput);
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByRole('alert')).toBeTruthy();
    expect(screen.getByRole('alert').textContent).toContain('Enter a site name.');
    expect(updateSpy).not.toHaveBeenCalled();

    // Server conflict error stays inline in the dialog.
    await user.type(nameInput, 'South Depot');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    await waitFor(() => {
      expect(screen.getByRole('alert').textContent).toContain('An active site with that name or code already exists.');
    });

    // Valid rename closes dialog, shows toast, and reloads list.
    await user.clear(nameInput);
    await user.type(nameInput, 'North Yard Main');
    await user.clear(codeInput);
    await user.type(codeInput, 'NYM');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    await waitFor(() => {
      expect(updateSpy).toHaveBeenLastCalledWith(1, { name: 'North Yard Main', code: 'NYM' });
    });
    expect(await screen.findByText('Renamed site to "North Yard Main".')).toBeTruthy();
    expect(await screen.findByText('North Yard Main (NYM)')).toBeTruthy();
  });

  it('collapses archived sites in ArchivedListSection by default and restores them on click', async () => {
    const user = userEvent.setup();
    const archivedSite = {
      id: 22,
      name: 'Old Warehouse',
      code: 'OW',
      timezone: 'Pacific/Guam',
      status: 'archived' as const,
      archived_at: '2026-12-01T00:00:00Z',
    };
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace')
      .mockResolvedValueOnce({
        ...workspaceFixture,
        sites: [...workspaceFixture.sites, archivedSite],
      })
      .mockResolvedValue({
        ...workspaceFixture,
        sites: [...workspaceFixture.sites, { ...archivedSite, status: 'active', archived_at: null }],
      });
    const unarchiveSpy = vi.spyOn(timekeepingAssignmentsApi, 'unarchiveSite').mockResolvedValue({
      site: { ...archivedSite, status: 'active', archived_at: null },
    });

    render(<TimekeepingAssignments />);
    await screen.findByTestId('site-row-1');

    // Archived site is collapsed by default.
    expect(screen.queryByTestId('site-row-22')).toBeNull();
    const toggle = screen.getByTestId('archived-sites-section-toggle');
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(toggle.textContent).toContain('Archived');
    expect(toggle.textContent).toContain('(1)');
    expect(toggle.textContent).toContain('Kept for audit history');

    await user.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    const archivedRow = screen.getByTestId('site-row-22');
    expect(archivedRow.textContent).toContain('Old Warehouse (OW)');

    const restoreBtn = archivedRow.querySelector('button')!;
    expect(restoreBtn.textContent).toBe('Restore');
    await user.click(restoreBtn);

    await waitFor(() => {
      expect(unarchiveSpy).toHaveBeenCalledWith(22);
    });
    expect(await screen.findByText('Restored site Old Warehouse.')).toBeTruthy();
    await waitFor(() => {
      expect(screen.queryByTestId('archived-sites-section')).toBeNull();
    });
  });
});

it('lets client managers create sites without offering staff reviewer grants', async () => {
  const user = userEvent.setup();
  const staff = vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace');
  vi.spyOn(clientTimekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue({
    ...workspaceFixture,
    can_manage_reviewers: true,
    eligible_reviewers: [{ id: 72, name: 'Staff reviewer', role: 'manager', email: 'reviewer@example.test' }],
  });
  const create = vi.spyOn(clientTimekeepingAssignmentsApi, 'createSite').mockResolvedValue({ site: workspaceFixture.sites[0] });
  render(<TimekeepingAssignments audience="client" />);
  await screen.findByText('Field Crew A', { selector: 'span' });
  expect(screen.queryByText('Assigned reviewers')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Assign reviewer' })).toBeNull();
  await user.type(screen.getByPlaceholderText('Site name'), 'West');
  await user.click(screen.getByRole('button', { name: 'Add site' }));
  await waitFor(() => expect(create).toHaveBeenCalledWith(expect.objectContaining({ name: 'West' })));
  expect(staff).not.toHaveBeenCalled();
});

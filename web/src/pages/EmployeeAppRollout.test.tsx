// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { InviteBatch, EmployeeAppRollout as Rollout, RolloutPerson } from '@/services/employee-app-rollout-api';
import { EmployeeAppRollout } from './EmployeeAppRollout';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn(), clientUpdate: vi.fn(), adminUpdate: vi.fn() }));
vi.mock('@/services/api', () => ({
  apiClient: { get: mocks.get, post: mocks.post },
  clientEmployeesApi: { update: mocks.clientUpdate },
  employeesApi: { update: mocks.adminUpdate },
  ApiError: class ApiError extends Error {},
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: { id: 7, name: 'Example Bakery' }, activeOrganizationName: 'Tasa Bookkeeping', companies: [] }) }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false }));
const auth = vi.hoisted(() => ({ capabilities: [] as string[], isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({
  useOptionalAuth: () => ({
    hasCapability: (capability: string) => auth.capabilities.includes(capability),
    isClientViewer: auth.isClientViewer,
  }),
}));

const rollout: Rollout = {
  enabled: true,
  can_manage_invites: true,
  can_print_codes: true,
  max_wave_size: 25,
  counts: { ready_to_invite: 2, needs_info: 0, invited: 0, active: 0, needs_contact_details: 0, locked: 0, former: 0 },
  candidates: [
    { id: 21, name: 'Sample One', email: 'one@example.test', email_ready: true, email_review_required: false },
    { id: 22, name: 'Sample Two', email: 'two@example.test', email_ready: true, email_review_required: false },
  ],
  todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] },
  lock_alert: null,
  people: [],
  invite_batch: null,
};

const person = (id: number, name: string, overrides: Partial<RolloutPerson> = {}): RolloutPerson => ({
  id, name, email: `${name.toLowerCase().replace(/\s+/g, '.')}@example.test`, contact_revision: '2026-12-01T00:00:00.000000Z',
  state: 'not_invited', access_id: null, email_problem: null, email_review_required: false, invite_expires_at: null,
  invite_expired: false, invite_delivery: null, reset_pending: false, can_invite: true, can_resend: false,
  needs_attention: false, own_record: false, ...overrides,
});

const people: RolloutPerson[] = [
  person(21, 'Sample One'),
  person(22, 'Sample Two'),
  person(23, 'Waiting Worker', { state: 'invited', access_id: 5, can_invite: false, can_resend: true, invite_delivery: 'email',
    invite_expires_at: '2026-12-20T14:00:00Z' }),
  person(24, 'No Email Worker', { email: null, state: 'missing_email', email_problem: 'missing', can_invite: false, needs_attention: true }),
  person(25, 'Set Up Worker', { state: 'set_up', can_invite: false }),
  person(26, 'Locked Worker', { state: 'locked', can_invite: false, needs_attention: true }),
  person(27, 'Off Worker', { state: 'turned_off', can_invite: false }),
];

const batch = (overrides: Partial<InviteBatch> = {}): InviteBatch => ({
  id: 90, operation: 'invite', state: 'running', total: 2, done: 0, sent: 0, problems: 0,
  started_at: '2026-12-12T01:00:00Z', finished_at: null, started_by: 'Restaurant Owner', results: [], ...overrides,
});

function deferred() {
  let resolve: () => void = () => {};
  const promise = new Promise<void>((done) => { resolve = done; });
  return { promise, resolve };
}

describe('Employee app rollout', () => {
  afterEach(() => { cleanup(); vi.resetAllMocks(); vi.restoreAllMocks(); vi.useRealTimers(); auth.capabilities = []; auth.isClientViewer = false; });

  it('shows everyone’s status in one-line filters and narrows to who needs attention', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, can_print_codes: false, people } });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    const filters = within(await screen.findByRole('group', { name: 'Show only' }));
    expect(filters.getAllByRole('button').map((chip) => chip.textContent)).toEqual([
      'Everyone 7', 'Needs attention 2', 'Not invited 2', 'Needs info 0', 'Invited 1', 'Signed up 1', 'Missing email 1', 'Locked out 1', 'Turned off 1',
    ]);
    expect(within(screen.getByRole('list', { name: 'Employees' })).getByText('Signed up')).toBeTruthy();
    expect(screen.getByText(/Invite sent. Waiting for them to set up. Expires Dec 21, 2026/)).toBeTruthy();
    expect(screen.getByText('No email on file. Add one to invite them. Or ask Tasa Bookkeeping for a printed code.')).toBeTruthy();
    expect(screen.getByText('Too many wrong sign-up tries. Open their record to unlock it.')).toBeTruthy();

    await user.click(filters.getByRole('button', { name: /Needs attention/ }));
    const list = within(screen.getByRole('list', { name: 'Employees' }));
    expect(list.getAllByRole('listitem').map((row) => within(row).getAllByRole('link')[0].textContent)).toEqual(['No Email Worker', 'Locked Worker']);
    expect(screen.queryByRole('radio', { name: 'Printed code' })).toBeNull();
    expect(screen.queryByText('Printed sign-up codes')).toBeNull();
  });

  it('lists people an invite would refuse as Needs info, with the reason, and leaves them out of Invite everyone', async () => {
    const withGaps = [
      ...people,
      person(28, 'Business Contractor', { state: 'needs_info', can_invite: false, needs_attention: true,
        needs_info_reason: "Add the business's 9-digit EIN before inviting this contractor to the employee app. A business signs up with its EIN." }),
      person(29, 'No Birthday Worker', { state: 'needs_info', can_invite: false, needs_attention: true,
        needs_info_reason: 'Add a date of birth before inviting this employee to the employee app.' }),
    ];
    mocks.get.mockResolvedValue({ data: { ...rollout, can_print_codes: false, people: withGaps } });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    const filters = within(await screen.findByRole('group', { name: 'Show only' }));
    expect(filters.getByRole('button', { name: /Needs info/ }).textContent).toBe('Needs info 2');
    expect(filters.getByRole('button', { name: /Not invited/ }).textContent).toBe('Not invited 2');
    expect(screen.getByRole('button', { name: 'Invite everyone not yet invited (2)' })).toBeTruthy();

    await user.click(filters.getByRole('button', { name: /Needs info/ }));
    const list = within(screen.getByRole('list', { name: 'Employees' }));
    expect(list.getAllByRole('listitem').map((row) => within(row).getAllByRole('link')[0].textContent)).toEqual(['Business Contractor', 'No Birthday Worker']);
    expect(list.getAllByText('Needs info')).toHaveLength(2);
    expect(list.getByText('Add a date of birth before inviting this employee to the employee app.')).toBeTruthy();
    expect(list.getByText(/Add the business's 9-digit EIN/)).toBeTruthy();
  });

  it('shows a state from a newer API as a plain badge instead of crashing, and leaves it out of the filter counts', async () => {
    const future = person(30, 'Future Worker', { state: 'some_new_state' as RolloutPerson['state'], can_invite: false });
    mocks.get.mockResolvedValue({ data: { ...rollout, can_print_codes: false, people: [person(21, 'Sample One'), future] } });
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    const list = within(await screen.findByRole('list', { name: 'Employees' }));
    const row = within(list.getByText('Future Worker').closest('li')!);
    expect(row.getByText('See their record')).toBeTruthy();
    const filters = within(screen.getByRole('group', { name: 'Show only' }));
    expect(filters.getByRole('button', { name: /Everyone/ }).textContent).toBe('Everyone 2');
    expect(filters.getByRole('button', { name: /Not invited/ }).textContent).toBe('Not invited 1');
    expect(filters.getAllByRole('button').every((chip) => !/NaN/.test(chip.textContent ?? ''))).toBe(true);
  });

  it('invites everyone not yet invited after a confirm with the count, then shows live progress', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people } });
    mocks.post.mockResolvedValue({ data: batch() });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    await user.click(await screen.findByRole('button', { name: 'Invite everyone not yet invited (2)' }));
    const dialog = within(screen.getByRole('dialog', { name: 'Invite 2 people?' }));
    expect(dialog.getByText(/2 people will get an email at the address on file/)).toBeTruthy();
    expect(dialog.getByText('1 person doesn’t have a usable email. Ask Tasa Bookkeeping for printed sign-up codes, or add or fix their email first.')).toBeTruthy();
    await user.click(dialog.getByRole('button', { name: 'Send 2 invites' }));

    expect(mocks.post).toHaveBeenCalledWith('/client/employee_app_rollout/7/invite',
      { employee_ids: [21, 22], delivery: 'email', request_key: expect.stringMatching(/^[0-9a-f-]{32,36}$/) }, { companyId: 7 });
    const progress = within(await screen.findByRole('region', { name: 'Invite progress' }));
    expect(progress.getByRole('heading', { name: 'Sending invites' })).toBeTruthy();
    expect(progress.getByRole('status').textContent).toBe('0 of 2 done · 0 sent');
    expect(screen.getByRole('button', { name: 'Invite everyone not yet invited (2)' })).toHaveProperty('disabled', true);
    expect(screen.getByText('Invites are going out now. These buttons come back when they finish.')).toBeTruthy();
  });

  it('stops saying invites are going out once the group can’t be read, and says it again after a good check', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    let failing = true;
    mocks.get.mockImplementation((path: string) => {
      if (!path.includes('/batches/')) return Promise.resolve({ data: { ...rollout, people, invite_batch: batch() } });
      return failing ? Promise.reject(Object.assign(new Error('Unavailable'), { status: 503 })) : Promise.resolve({ data: batch() });
    });
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);
    const progress = within(await screen.findByRole('region', { name: 'Invite progress' }));
    expect(screen.getByText('Invites are going out now. These buttons come back when they finish.')).toBeTruthy();

    await act(async () => { await vi.advanceTimersByTimeAsync(121_000); });
    expect(progress.getByRole('heading', { name: 'We couldn’t confirm these invites' })).toBeTruthy();
    expect(screen.queryByText(/Invites are going out now/)).toBeNull();
    expect(screen.getByText('These buttons stay off until we can confirm the invites above.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Invite everyone not yet invited (2)' })).toHaveProperty('disabled', true);

    failing = false;
    await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(progress.getByRole('button', { name: 'Check again' }));
    await waitFor(() => expect(progress.getByRole('heading', { name: 'Sending invites' })).toBeTruthy());
    expect(await screen.findByText('Invites are going out now. These buttons come back when they finish.')).toBeTruthy();
  });

  describe('one person’s row and the progress panel', () => {
    // Invite one person, then two minutes without being able to read the group.
    async function unreadable() {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const server: { group: () => Promise<{ data: InviteBatch }>; rollout: () => Promise<{ data: Rollout }> } = {
        rollout: () => Promise.resolve({ data: { ...rollout, people } }),
        group: () => Promise.reject(Object.assign(new Error('Unavailable'), { status: 503 })),
      };
      mocks.post.mockResolvedValue({ data: batch({ total: 1 }) });
      mocks.get.mockImplementation((path: string) => (path.includes('/batches/') ? server.group() : server.rollout()));
      const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
      render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);
      await user.click(await screen.findByRole('button', { name: 'Invite Sample One' }));
      const panel = within(await screen.findByRole('region', { name: 'Invite progress' }));
      const row = within(within(screen.getByRole('list', { name: 'Employees' })).getByText('Sample One').closest('li')!);
      return { server, user, panel, row };
    }
    const sent = batch({ state: 'finished', total: 1, done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] });
    async function waitForChecks(panel: ReturnType<typeof within>, row: ReturnType<typeof within>): Promise<void> {
      const panelCheck = () => panel.queryByRole('button', { name: 'Check again' });
      const rowCheck = () => row.queryByRole('button', { name: /Check again/ });
      // Let each poll and React effect settle before moving the fake clock again.
      for (let elapsed = 0; elapsed < 150_000 && (!panelCheck() || !rowCheck()); elapsed += 3_000) {
        await act(async () => { await vi.advanceTimersByTimeAsync(3_000); });
      }
      expect(panelCheck()).toBeTruthy();
      expect(rowCheck()).toBeTruthy();
    }

    it('show the same result when the panel’s check reads it', async () => {
      const { server, user, panel, row } = await unreadable();
      await waitForChecks(panel, row);
      expect(row.getByText('We couldn’t confirm this was sent. Refresh the page to check.')).toBeTruthy();
      server.group = () => Promise.resolve({ data: sent });
      await user.click(panel.getByRole('button', { name: 'Check again' }));
      expect(await panel.findByRole('heading', { name: 'Invites finished' })).toBeTruthy();
      expect(await row.findByText('Invite email sent.')).toBeTruthy();
      expect(screen.queryByText(/couldn’t confirm/)).toBeNull();
    });

    it.each([
      ['an old running answer', () => Promise.resolve({ data: batch({ total: 1 }) })],
      ['a failure', () => Promise.reject(Object.assign(new Error('Unavailable'), { status: 503 }))],
    ])('keep a confirmed send when the other check comes back late with %s', async (_name, late) => {
      for (const first of ['panel', 'row'] as const) {
        const { server, user, panel, row } = await unreadable();
        await waitForChecks(panel, row);
        const held = deferred();
        server.group = async () => { await held.promise; return late(); };
        const buttons = { panel: panel.getByRole('button', { name: 'Check again' }), row: row.getByRole('button', { name: /Check again/ }) };
        await user.click(buttons[first === 'panel' ? 'row' : 'panel']);
        server.group = () => Promise.resolve({ data: sent });
        await user.click(buttons[first]);
        expect(await panel.findByRole('heading', { name: 'Invites finished' })).toBeTruthy();
        expect(await row.findByText('Invite email sent.')).toBeTruthy();
        await act(async () => { held.resolve(); await vi.advanceTimersByTimeAsync(50); });
        expect(panel.getByRole('heading', { name: 'Invites finished' })).toBeTruthy();
        expect(row.getByText('Invite email sent.')).toBeTruthy();
        cleanup();
      }
    });

    it('show the same result when the row’s check reads it, finished or still going', async () => {
      const { server, user, panel, row } = await unreadable();
      await waitForChecks(panel, row);
      server.group = () => Promise.resolve({ data: batch({ total: 1 }) });
      await user.click(row.getByRole('button', { name: /Check again/ }));
      expect(await panel.findByRole('heading', { name: 'Sending invites' })).toBeTruthy();
      expect(await row.findByText(/Sending the invite to Sample One/)).toBeTruthy();
      server.group = () => Promise.resolve({ data: sent });
      await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
      expect(await panel.findByRole('heading', { name: 'Invites finished' })).toBeTruthy();
      expect(await row.findByText('Invite email sent.')).toBeTruthy();
    });

    it('both stop when the server no longer has the group, and inviting waits for the list to load again', async () => {
      const { server, row } = await unreadable();
      server.group = () => Promise.reject(Object.assign(new Error('Not found'), { status: 404 }));
      const reload = deferred();
      server.rollout = async () => { await reload.promise; return { data: { ...rollout, people: people.slice(1) } }; };
      await act(async () => { await vi.advanceTimersByTimeAsync(4_000); });
      expect(await row.findByText('Check this person’s app status.')).toBeTruthy();
      await waitFor(() => expect(screen.queryByRole('region', { name: 'Invite progress' })).toBeNull());
      expect(screen.queryByText(/Invites are going out now/)).toBeNull();
      expect(screen.getByRole('button', { name: 'Invite everyone not yet invited (2)' })).toHaveProperty('disabled', true);
      await act(async () => { reload.resolve(); });
      await waitFor(() => expect(screen.getByRole('button', { name: 'Invite everyone not yet invited (1)' })).toHaveProperty('disabled', false));
    });
  });

  it('polls a running group until it finishes, then reloads everyone’s status', async () => {
    const running = batch({ done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] });
    const finished = batch({ state: 'finished', total: 3, done: 3, sent: 1, problems: 1, already_sent: 1, finished_at: '2026-12-12T01:01:00Z', results: [
      { id: 21, name: 'Sample One', outcome: 'sent' },
      { id: 22, name: 'Sample Two', outcome: 'error', message: 'This employee already has an invite. Resend it instead.' },
      { id: 23, name: 'Waiting Worker', outcome: 'already_sent', message: 'A new invite went out to this person in the last hour.' },
    ] });
    mocks.get.mockImplementation((path: string) => Promise.resolve({ data: path.includes('/batches/') ? finished : { ...rollout, people, invite_batch: running } }));
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    const progress = await screen.findByRole('region', { name: 'Invite progress' });
    expect(within(progress).getByRole('status').textContent).toBe('1 of 2 done · 1 sent');
    await waitFor(() => expect(within(progress).getByRole('heading', { name: 'Invites finished' })).toBeTruthy(), { timeout: 5000 });
    expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_rollout/7/batches/90', undefined, expect.objectContaining({ companyId: 7 }));
    expect(within(progress).getByText('This employee already has an invite. Resend it instead.')).toBeTruthy();
    expect(within(progress).getByRole('status').textContent).toBe('3 of 3 done · 1 sent · 1 skipped · 1 need a look');
    expect(within(progress).getByText('Skipped (1)')).toBeTruthy();
    expect(within(progress).getByText('Sent (1)')).toBeTruthy();
    await waitFor(() => expect(mocks.get.mock.calls.filter(([path]) => path === '/client/employee_app_rollout/7')).toHaveLength(2));
  });

  it('shows a stopped group sending again when its job picks up where it left off', async () => {
    let loads = 0;
    const again = batch({ done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] });
    mocks.get.mockImplementation((path: string) => {
      if (path.includes('/batches/')) return Promise.resolve({ data: loads > 1 ? again : batch({ state: 'stopped' }) });
      loads += 1;
      return Promise.resolve({ data: { ...rollout, people, invite_batch: loads > 1 ? again : batch() } });
    });
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);
    const progress = within(await screen.findByRole('region', { name: 'Invite progress' }));
    await waitFor(() => expect(progress.getByRole('status').textContent).toBe('1 of 2 done · 1 sent'), { timeout: 5000 });
    expect(progress.getByRole('heading', { name: 'Sending invites' })).toBeTruthy();
    expect(screen.getByText('Invites are going out now. These buttons come back when they finish.')).toBeTruthy();
  });

  it('resends to everyone still pending, and lets people pick a few to invite', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people } });
    mocks.post.mockResolvedValue({ data: batch({ operation: 'resend', total: 1 }) });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    await user.click(await screen.findByRole('checkbox', { name: 'Select Sample Two' }));
    expect(screen.getByRole('button', { name: 'Invite selected (1)' })).toHaveProperty('disabled', false);
    await user.click(screen.getByRole('button', { name: 'Resend to everyone still pending (1)' }));
    const dialog = within(screen.getByRole('dialog', { name: 'Resend the invite?' }));
    expect(dialog.getByText(/Their earlier invite link stops working/)).toBeTruthy();
    await user.click(dialog.getByRole('button', { name: 'Resend invite' }));
    expect(mocks.post).toHaveBeenCalledWith('/client/employee_app_rollout/7/resend',
      { employee_ids: [23], delivery: 'email', request_key: expect.any(String) }, { companyId: 7 });
    expect(await screen.findByRole('heading', { name: 'Resending invites' })).toBeTruthy();
  });

  it('edits an email in place through the employee update, with the same stale-edit guard', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people } });
    mocks.clientUpdate.mockResolvedValue({ data: {}, change_request: null });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    await user.click(await screen.findByRole('button', { name: 'Add email for No Email Worker' }));
    await user.type(screen.getByRole('textbox', { name: 'Email for No Email Worker' }), 'noemail.worker@example.test');
    await user.click(screen.getByRole('button', { name: 'Save email' }));
    expect(mocks.clientUpdate).toHaveBeenCalledWith(24, {
      email: 'noemail.worker@example.test', row_revision: '2026-12-01T00:00:00.000000Z', baseline_values: { email: '' }, response_view: 'contact',
    });
    expect(await screen.findByText('Email saved.')).toBeTruthy();
    await waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(2));
  });

  it('explains that a manager’s own email goes to Cornerstone, and says so after sending', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people: [person(21, 'Restaurant Owner', { own_record: true })] } });
    mocks.clientUpdate.mockResolvedValue({ data: {}, change_request: { id: 4 } });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    await user.click(await screen.findByRole('button', { name: 'Edit email for Restaurant Owner' }));
    expect(screen.getByText(/This is your own employee record. Tasa Bookkeeping reviews changes to your own email before they save/)).toBeTruthy();
    const input = screen.getByRole('textbox', { name: 'Email for Restaurant Owner' });
    await user.clear(input);
    await user.type(input, 'owner.new@example.test');
    await user.click(screen.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
    expect(await screen.findByText('Sent to Tasa Bookkeeping to review. The current email stays until they approve it.')).toBeTruthy();
  });

  it('shows a client viewer everyone’s status without invites, edits or settings', async () => {
    auth.isClientViewer = true;
    mocks.get.mockResolvedValue({ data: { ...rollout, can_manage_invites: false, can_print_codes: false, people } });
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    expect(await screen.findByText('See where everyone is with the app. A manager on your team can send invites.')).toBeTruthy();
    expect(screen.getByRole('group', { name: 'Show only' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Invite everyone|Resend to everyone|Invite selected|Edit email|Add email/ })).toBeNull();
    expect(screen.queryByRole('checkbox')).toBeNull();
    expect(screen.queryByRole('link', { name: 'Branding and Help settings' })).toBeNull();
  });

  it('tells a client who turns the app on and what to do meanwhile', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, enabled: false, people } });
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    const notice = (await screen.findByText("The employee app isn't turned on for this company yet.")).closest('[role="status"]') as HTMLElement;
    expect(notice.textContent).toContain('Tasa Bookkeeping turns the app on. You can add missing emails and mobile numbers now so invites are ready.');
    expect(within(notice).queryByRole('link')).toBeNull();
    expect(screen.getByText('You can invite employees once Tasa Bookkeeping turns the app on.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Invite everyone/ })).toBeNull();
    expect(screen.getByRole('button', { name: 'Add email for No Email Worker' })).toBeTruthy();
  });

  it('tells staff to print sign-up codes for people with no email when inviting everyone', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people } });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);

    await user.click(await screen.findByRole('button', { name: 'Invite everyone not yet invited (2)' }));
    const dialog = within(screen.getByRole('dialog', { name: 'Invite 2 people?' }));
    expect(dialog.getByText('1 person doesn’t have a usable email. Print sign-up codes from their records, or add or fix their email first.')).toBeTruthy();
    expect(dialog.queryByText(/Ask Tasa Bookkeeping/)).toBeNull();
  });

  it('links staff who can change the switch to it, and tells other staff who can', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, enabled: false } });
    auth.capabilities = ['manage_employee_app_switch'];
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);
    expect((await screen.findByRole('link', { name: 'Turn it on in the employee app switch' })).getAttribute('href'))
      .toBe('/companies/7/employee-app/switch');
    cleanup();

    auth.capabilities = [];
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);
    expect(await screen.findByText('Ask an admin with access to the employee app switch to turn it on.')).toBeTruthy();
    expect(screen.queryByText(/Tasa Bookkeeping turns the app on/)).toBeNull();
  });

  it.each(['admin', 'client'] as const)('labels expired invites and only shows reset tasks to staff (%s)', async (audience) => {
    mocks.get.mockResolvedValue({ data: {
      ...rollout,
      todo: {
        ...rollout.todo,
        expiring: [{ id: 31, name: 'Expired Worker', invite_expires_at: '2026-10-01T14:00:00Z', expired: true }],
        reset_pending: [{ id: 32, name: 'Pending Reset Worker' }],
      },
    } });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience={audience} /></MemoryRouter>);

    await user.click(await screen.findByText('Expiring or expired invites (1)'));
    expect(screen.getByText(/^Expired Oct 2, 2026/)).toBeTruthy();
    if (audience === 'admin') {
      await user.click(screen.getByText('Sign-up resets to finish (1)'));
      expect(screen.getByRole('link', { name: 'Pending Reset Worker' }).getAttribute('href')).toContain('/employees/32/overview');
    } else {
      expect(screen.queryByText('Sign-up resets to finish (1)')).toBeNull();
    }
  });

  it('keeps printed codes to a printable group and visible through a rollout refresh', async () => {
    let resolveRefresh!: (value: { data: Rollout }) => void;
    const refresh = new Promise<{ data: Rollout }>((resolve) => { resolveRefresh = resolve; });
    mocks.get.mockResolvedValueOnce({ data: {
      ...rollout,
      max_wave_size: 2,
      candidates: [...rollout.candidates, {
        id: 23, name: 'Existing Login', email: 'login@example.test', email_ready: false, email_review_required: true,
      }],
    } }).mockReturnValueOnce(refresh);
    mocks.post.mockResolvedValueOnce({ data: [{
      id: 23,
      print: { name: 'Existing Login', code: 'ABCDEFGHJK', url: 'https://employees.example.test/activate', expires_at: '2099-06-30T09:00:00Z' },
    }] });
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);

    expect(await screen.findByText('3 employees are ready. Printed codes are made 2 at a time: create this group, then select the next.')).toBeTruthy();
    await user.click(screen.getByRole('checkbox', { name: /Existing Login/ }));
    await user.click(screen.getByRole('button', { name: 'Select next 1' }));
    expect(screen.getByRole('checkbox', { name: /Sample Two/ })).toHaveProperty('disabled', true);
    await user.click(screen.getByRole('checkbox', { name: /Sample One/ }));
    await user.click(screen.getByRole('button', { name: 'Create printed codes' }));
    expect(mocks.post).toHaveBeenCalledWith('/admin/employee_app_rollout/7/invite',
      { employee_ids: [23], delivery: 'code' }, { companyId: 7 });

    const dialog = await screen.findByRole('dialog', { name: 'Print sign-up code' });
    expect(within(dialog).getByText('ABCDE-FGHJK')).toBeTruthy();
    await waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(2));
    await act(async () => { resolveRefresh({ data: rollout }); });
    expect(within(screen.getByRole('dialog', { name: 'Print sign-up code' })).getByText('ABCDE-FGHJK')).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Done' }));
    expect(screen.queryByText('ABCDE-FGHJK')).toBeNull();
  });

  it('lists people who left with no last day only when there are some, and every row of each list shows', async () => {
    mocks.get.mockResolvedValue({ data: rollout });
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);
    await screen.findByText('Locked out of sign-up (0)');
    expect(screen.queryByText(/last day missing/)).toBeNull();
    expect(document.body.textContent).not.toMatch(/Cleanup report|termination date/);
    cleanup();

    mocks.get.mockResolvedValue({ data: { ...rollout, todo: { ...rollout.todo, cleanup: [{ id: 9, name: 'Lee Sample' }] }, people } });
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);
    expect(await screen.findByText('People who left: last day missing (1)')).toBeTruthy();
    for (const list of screen.getAllByRole('list')) expect(list.className).not.toMatch(/max-h-/);
  });

  it('keeps the native disclosure marker on details summaries while maintaining 44px height', async () => {
    mocks.get.mockResolvedValue({ data: rollout });
    render(<MemoryRouter><EmployeeAppRollout audience="admin" /></MemoryRouter>);

    const label = await screen.findByText('Locked out of sign-up (0)');
    const summary = label.closest('summary');
    expect(summary).toBeTruthy();
    expect(summary?.className).toContain('min-h-11');
    expect(summary?.className.split(/\s+/)).not.toContain('flex');
    expect(label.className).toContain('inline-flex');
  });

  it('puts Invite on the row of each person an invite would go to, and only them', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people } });
    mocks.post.mockResolvedValue({ data: batch({ total: 1 }) });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);

    expect(await screen.findByRole('button', { name: 'Invite Sample One' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Invite Sample Two' })).toBeTruthy();
    // Already invited, no email, already signed up, locked, a former worker: no row Invite.
    for (const name of ['Waiting Worker', 'No Email Worker', 'Set Up Worker', 'Locked Worker', 'Off Worker']) {
      expect(screen.queryByRole('button', { name: `Invite ${name}` })).toBeNull();
    }

    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    expect(await screen.findByText('Sending the invite to Sample One. The email goes out in a minute or so.')).toBeTruthy();
    expect(mocks.post).toHaveBeenCalledTimes(1);
    expect(mocks.post.mock.calls[0][0]).toBe('/client/employee_app_rollout/7/invite');
    expect(mocks.post.mock.calls[0][1]).toMatchObject({ employee_ids: [21], delivery: 'email' });
    // While that one goes out, the other rows wait instead of starting a second group.
    expect((screen.getByRole('button', { name: 'Invite Sample Two' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('keeps the Invite selected bar in view once someone is ticked', async () => {
    mocks.get.mockResolvedValue({ data: { ...rollout, people } });
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);
    await user.click(await screen.findByRole('checkbox', { name: 'Select Sample Two' }));
    const bar = screen.getByTestId('invite-selected-bar');
    expect(bar.className.split(/\s+/)).toEqual(expect.arrayContaining(['sticky', 'bottom-(--app-sticky-bottom)']));
    expect(within(bar).getByRole('button', { name: 'Invite selected (1)' })).toBeTruthy();
  });

  it('shows no row Invite to a view-only manager', async () => {
    auth.isClientViewer = true;
    mocks.get.mockResolvedValue({ data: { ...rollout, can_manage_invites: false, people } });
    render(<MemoryRouter><EmployeeAppRollout audience="client" /></MemoryRouter>);
    await screen.findAllByText('Sample One');
    expect(screen.queryByRole('button', { name: /^Invite Sample/ })).toBeNull();
  });
});

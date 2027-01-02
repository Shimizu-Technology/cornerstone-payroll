// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AppStatusReport, AppStatusRow } from '@/services/employee-app-status-api';
import { EmployeeAppStatus } from './EmployeeAppStatus';

const mocks = vi.hoisted(() => ({ get: vi.fn(), getBlobWithParams: vi.fn(), post: vi.fn() }));
const saved = vi.hoisted(() => ({ saveBlob: vi.fn() }));
vi.mock('@/services/api', () => ({ apiClient: mocks }));
vi.mock('@/lib/save-blob', () => saved);
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: { id: 7, name: 'Example Bakery' }, companies: [] }) }));

function row(id: number, name: string, overrides: Partial<AppStatusRow> = {}): AppStatusRow {
  return {
    id, name, department: null, role: null,
    account: { status: 'not_invited', label: 'Not invited', signed_up: false, invite_sent_at: null, signed_up_at: null, last_opened_at: null },
    terms: { version: null, accepted_at: null, current: false },
    pay_statements: { answer: 'not_answered', answered_at: null },
    w2gu: { answer: 'not_answered', answered_at: null },
    ...overrides,
  };
}

const ana = row(1, 'Ana Sample', {
  department: { id: 3, name: 'Kitchen' }, role: 'Cook',
  account: { status: 'active', label: 'Signed up', signed_up: true, invite_sent_at: '2026-11-01T00:00:00Z', signed_up_at: '2026-11-05T00:00:00Z', last_opened_at: '2026-11-26T03:00:00Z' },
  terms: { version: 'terms-2026-11', accepted_at: '2026-11-05T00:00:00Z', current: true },
  pay_statements: { answer: 'paperless', answered_at: '2026-11-06T00:00:00Z' },
  w2gu: { answer: 'keep_paper', answered_at: '2026-11-07T00:00:00Z' },
});
const ben = row(2, 'Ben Example', {
  role: 'Server',
  account: { status: 'invite_expired', label: 'Invite expired', signed_up: false, invite_sent_at: '2026-11-01T00:00:00Z', invite_expires_at: '2026-11-20T00:00:00Z', invite_expired: true, signed_up_at: null, last_opened_at: null },
});
const quietAna = { ...ana, pay_statements: { answer: 'not_answered' as const, answered_at: null }, w2gu: { answer: 'not_answered' as const, answered_at: null } };
const cy = row(3, 'Cy Placeholder', { role: 'Server' });

function report(employees: AppStatusRow[]): AppStatusReport {
  return {
    enabled: true, delivery_consent_enabled: true, current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25',
    summary: {
      total: 3, signed_up: 1, opened: 1, not_signed_up: 2, signed_up_no_opens: 0,
      invite_expired: 1, terms_not_accepted: 1, no_paperless_answer: 2, kept_paper: 1,
    },
    departments: [{ id: 3, name: 'Kitchen' }], roles: ['Cook', 'Server'], employees,
  };
}

function openPage(audience: 'admin' | 'client' = 'client') {
  render(<MemoryRouter><EmployeeAppStatus audience={audience} /></MemoryRouter>);
  return userEvent.setup();
}

const lastQuery = () => mocks.get.mock.calls.filter(([path]) => !String(path).includes('employee_app_rollout')).at(-1)?.[1];

describe('Employee app status report', () => {
  beforeEach(() => {
    mocks.get.mockImplementation(async (_path: string, params: Record<string, string>) => {
      if (params.filter === 'not_signed_up') return { data: report([ben, cy]) };
      if (params.q === 'cy') return { data: report([cy]) };
      return { data: report([ben, cy, ana]) };
    });
  });
  afterEach(() => { cleanup(); vi.resetAllMocks(); vi.useRealTimers(); });

  it('leads with how many signed in and shows each person’s account, terms and answers', async () => {
    openPage();
    const summary = await screen.findByRole('region', { name: 'Summary' });
    expect(summary.textContent).toContain('1 of 3 signed up · 1 has opened the app');
    expect(summary.textContent).toContain('App opens are recorded since Nov 25, 2026.');
    expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_status/7', {}, { companyId: 7 });

    const table = screen.getByRole('table');
    const anaRow = within(table).getByRole('row', { name: /Ana Sample/ });
    expect(anaRow.textContent).toContain('Signed up');
    expect(anaRow.textContent).toContain('Last opened Nov 26, 2026');
    expect(anaRow.textContent).toContain('Kitchen · Cook');
    expect(anaRow.textContent).toContain('Accepted');
    expect(anaRow.textContent).toContain('terms-2026-11');
    expect(anaRow.textContent).toContain('Paperless');
    expect(anaRow.textContent).toContain('Keep paper');
    const benRow = within(table).getByRole('row', { name: /Ben Example/ });
    expect(benRow.textContent).toContain('Invite expired');
    expect(benRow.textContent).toMatch(/Sent Nov 1, 2026 · expired Nov 20, 2026/);
    expect(benRow.textContent).toContain('Not accepted');
    // Ben can't answer about paperless until he signs up, so it isn't listed against him.
    expect(benRow.textContent).not.toContain('Not answered');
    // Cy was never invited: nobody asked him, so it can't read as a refusal.
    const cyRow = within(table).getByRole('row', { name: /Cy Placeholder/ });
    expect(within(cyRow).getAllByText('Not signed up yet')).toHaveLength(3);
    expect(cyRow.textContent).not.toContain('Not accepted');
    expect(within(table).getByRole('link', { name: 'Ana Sample' }).getAttribute('href')).toContain('/companies/7/employees/1');
    // The phone layout has the same people as cards.
    expect(within(screen.getByRole('list', { name: 'Employees' })).getAllByRole('listitem')).toHaveLength(3);
  });

  it('filters with one-click chips that show their counts, and a second click clears them', async () => {
    const user = openPage();
    const chip = await screen.findByRole('button', { name: 'Not signed up 2' });
    expect(screen.getByRole('button', { name: 'Kept paper (needs paper copies) 1' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Signed up, no recorded opens 0' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Hasn’t accepted terms 1' })).toBeTruthy();
    await user.click(chip);
    await waitFor(() => expect(lastQuery()).toEqual({ filter: 'not_signed_up' }));
    expect(chip.getAttribute('aria-pressed')).toBe('true');
    await waitFor(() => expect(screen.getByRole('status').textContent).toBe('Showing 2 employees'));
    await user.click(chip);
    await waitFor(() => expect(lastQuery()).toEqual({}));
    expect(screen.getByRole('button', { name: 'All active employees 3' }).getAttribute('aria-pressed')).toBe('true');
  });

  it('searches by name and filters by department and role through the API', async () => {
    const user = openPage();
    await user.type(await screen.findByLabelText('Search by name'), 'cy');
    await waitFor(() => expect(lastQuery()).toEqual({ q: 'cy' }));
    await waitFor(() => expect(screen.getByRole('status').textContent).toBe('Showing 1 employee'));
    await user.clear(screen.getByLabelText('Search by name'));
    await user.selectOptions(screen.getByLabelText('Department'), '3');
    await user.selectOptions(screen.getByLabelText('Role'), 'Server');
    await waitFor(() => expect(lastQuery()).toEqual({ department_id: '3', role: 'Server' }));
  });

  it('sorts by column, toggling direction', async () => {
    const user = openPage('admin');
    const table = await screen.findByRole('table');
    const names = () => within(table).getAllByRole('link').map((link) => link.textContent);
    expect(names()).toEqual(['Ana Sample', 'Ben Example', 'Cy Placeholder']);
    await user.click(within(table).getByRole('button', { name: 'Employee' }));
    expect(names()).toEqual(['Cy Placeholder', 'Ben Example', 'Ana Sample']);
    await user.click(within(table).getByRole('button', { name: 'App account' }));
    expect(names()).toEqual(['Cy Placeholder', 'Ben Example', 'Ana Sample']);
    expect(within(table).getByRole('columnheader', { name: 'App account' }).getAttribute('aria-sort')).toBe('ascending');
  });

  it('downloads CSV and Excel with the filters on screen', async () => {
    const user = openPage('admin');
    mocks.getBlobWithParams.mockResolvedValue({ blob: new Blob(['x']), filename: 'example-bakery-employee-app-status-2026-11-27.csv' });
    await user.click(await screen.findByRole('button', { name: 'Not signed up 2' }));
    await waitFor(() => expect(lastQuery()).toEqual({ filter: 'not_signed_up' }));
    await user.click(screen.getByRole('button', { name: 'CSV' }));
    expect(mocks.getBlobWithParams).toHaveBeenCalledWith('/admin/employee_app_status/7/csv', { filter: 'not_signed_up' }, { companyId: 7 });
    expect(saved.saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'example-bakery-employee-app-status-2026-11-27.csv');
    await user.click(screen.getByRole('button', { name: 'Excel' }));
    expect(mocks.getBlobWithParams).toHaveBeenLastCalledWith('/admin/employee_app_status/7/xlsx', { filter: 'not_signed_up' }, { companyId: 7 });
  });

  it('waits to export until the result for the new filters is on screen, then exports exactly those params', async () => {
    let finish: (value: { data: AppStatusReport }) => void = () => {};
    const user = openPage('admin');
    mocks.getBlobWithParams.mockResolvedValue({ blob: new Blob(['x']), filename: 'status.csv' });
    await screen.findByRole('table');
    mocks.get.mockImplementationOnce(() => new Promise((resolve) => { finish = resolve; }));
    await user.click(screen.getByRole('button', { name: 'Not signed up 2' }));
    expect(screen.getByRole('status').textContent).toBe('Updating…');
    expect((screen.getByRole('button', { name: 'CSV' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'CSV' }));
    expect(mocks.getBlobWithParams).not.toHaveBeenCalled();

    finish({ data: report([ben, cy]) });
    await waitFor(() => expect(screen.getByRole('status').textContent).toBe('Showing 2 employees'));
    await user.click(screen.getByRole('button', { name: 'CSV' }));
    expect(mocks.getBlobWithParams).toHaveBeenCalledWith('/admin/employee_app_status/7/csv', { filter: 'not_signed_up' }, { companyId: 7 });
  });

  it('sorts the phone cards with a Sort by control', async () => {
    const user = openPage();
    const list = await screen.findByRole('list', { name: 'Employees' });
    const names = () => within(list).getAllByRole('link').map((link) => link.textContent);
    expect(names()).toEqual(['Ana Sample', 'Ben Example', 'Cy Placeholder']);
    await user.selectOptions(screen.getByLabelText('Sort by'), 'name:desc');
    expect(names()).toEqual(['Cy Placeholder', 'Ben Example', 'Ana Sample']);
    await user.selectOptions(screen.getByLabelText('Sort by'), 'account:asc');
    expect(names()).toEqual(['Cy Placeholder', 'Ben Example', 'Ana Sample']);
  });

  it('says "No recorded opens" for someone signed up without a recorded open', async () => {
    const quiet = row(4, 'Dee Quiet', {
      account: { status: 'active', label: 'Signed up', signed_up: true, invite_sent_at: null, signed_up_at: '2026-11-10T00:00:00Z', last_opened_at: null },
    });
    mocks.get.mockResolvedValue({ data: report([quiet]) });
    openPage();
    const table = await screen.findByRole('table');
    expect(within(table).getByRole('row', { name: /Dee Quiet/ }).textContent).toContain('No recorded opens');
    expect(document.body.textContent).not.toMatch(/Never|Hasn’t opened/);
  });

  it('says why a row has no Invite button, and where to add the email', async () => {
    const original = mocks.get.getMockImplementation()!;
    mocks.get.mockImplementation(async (path: string, params: Record<string, string>) => path.includes('employee_app_rollout')
      ? { data: { enabled: true, can_manage_invites: true, people: [{ id: 3, name: 'Cy Placeholder', email: null, state: 'missing_email', email_problem: 'missing', can_invite: false }] } }
      : original(path, params));
    openPage();
    const table = await screen.findByRole('table');
    const link = await within(table).findByRole('link', { name: 'Add an email for Cy Placeholder' });
    expect(link.getAttribute('href')).toContain('/companies/7/employees/3');
    expect(within(table).getByRole('row', { name: /Cy Placeholder/ }).textContent).toContain('No email on file.');
    expect(within(table).getByRole('row', { name: /Ben Example/ }).textContent).not.toContain('No email on file');
    expect(screen.getByRole('link', { name: 'Invite people' })).toBeTruthy();
  });

  it('says so when nobody matches and when paperless isn’t being asked yet', async () => {
    mocks.get.mockResolvedValue({ data: { ...report([]), delivery_consent_enabled: false } });
    openPage();
    expect(await screen.findByText('No employees match these filters.')).toBeTruthy();
    expect(screen.getByText(/Employees aren’t asked about paperless pay stubs or W-2GU yet/)).toBeTruthy();
  });

  it('hides the paperless count and shows "Not applicable" while paperless delivery is off', async () => {
    mocks.get.mockResolvedValue({ data: { ...report([quietAna, cy]), delivery_consent_enabled: false } });
    openPage();
    const table = await screen.findByRole('table');
    const chips = screen.getByRole('group', { name: 'Show only' });
    expect(within(chips).queryByRole('button', { name: /No paperless answer/ })).toBeNull();
    expect(within(chips).queryByRole('button', { name: /Kept paper/ })).toBeNull();
    expect(within(chips).getByRole('button', { name: /Hasn’t accepted terms/ })).toBeTruthy();
    expect(within(table).getAllByText('Not applicable').length).toBeGreaterThan(0);
    expect(within(table).queryByText('Not answered')).toBeNull();
  });

  it.each([['no_paperless_answer', /No paperless answer/], ['kept_paper', /Kept paper/]])('drops the %s filter left on once paperless delivery turns off, so nobody is hidden', async (filter, chip) => {
    // Paperless delivery is on for the first load and off from then on.
    let calls = 0;
    mocks.get.mockImplementation(async (path: string, params: Record<string, string>) => {
      // The page also reads the invite list once (for row Invite buttons): only report loads count.
      if (path.includes('employee_app_rollout')) return { data: { enabled: false, can_manage_invites: false, people: [] } };
      calls += 1;
      const employees = params.filter === filter ? [cy] : [ben, cy, ana];
      return { data: { ...report(employees), delivery_consent_enabled: calls === 1 } };
    });
    const user = openPage();
    await user.click(await screen.findByRole('button', { name: chip }));
    await waitFor(() => expect(mocks.get.mock.calls.some(([, params]) => params?.filter === filter)).toBe(true));
    await waitFor(() => expect(lastQuery()?.filter).toBeUndefined());
    expect(screen.queryByRole('button', { name: chip })).toBeNull();
    expect(await screen.findByText('Showing 3 employees')).toBeTruthy();
  });

  it('adds icon-text spacing on export buttons and 44px touch height on mobile employee links', async () => {
    openPage();
    const list = await screen.findByRole('list', { name: 'Employees' });
    expect(screen.getByRole('button', { name: 'CSV' }).className).toContain('gap-2');
    expect(screen.getByRole('button', { name: 'Excel' }).className).toContain('gap-2');
    expect(within(list).getByRole('link', { name: 'Ana Sample' }).className).toContain('min-h-11');
  });

  it('puts Invite on the rows the invite list says an invite would go to', async () => {
    const invitePerson = (id: number, name: string, can_invite: boolean) => ({ id, name, can_invite, state: can_invite ? 'not_invited' : 'invited' });
    mocks.get.mockImplementation(async (path: string) => {
      if (path === '/client/employee_app_rollout/7') {
        return { data: { enabled: true, can_manage_invites: true, invite_batch: null,
          people: [invitePerson(1, 'Ana Sample', false), invitePerson(2, 'Ben Example', false), invitePerson(3, 'Cy Placeholder', true)] } };
      }
      return { data: report([ben, cy, ana]) };
    });
    mocks.post.mockResolvedValue({ data: { id: 90, operation: 'invite', state: 'running', total: 1, done: 0, sent: 0, problems: 0,
      started_at: '2026-12-21T01:00:00Z', finished_at: null, started_by: 'Sample Manager', results: [] } });
    const user = openPage();
    const table = await screen.findByRole('table');
    expect(await screen.findByRole('link', { name: 'Invite people' })).toBeTruthy();
    expect(within(table).getByRole('button', { name: 'Invite Cy Placeholder' })).toBeTruthy();
    expect(within(table).queryByRole('button', { name: 'Invite Ana Sample' })).toBeNull();
    expect(within(table).queryByRole('button', { name: 'Invite Ben Example' })).toBeNull();
    await user.click(within(table).getByRole('button', { name: 'Invite Cy Placeholder' }));
    expect(await within(table).findByText('Sending the invite to Cy Placeholder. The email goes out in a minute or so.')).toBeTruthy();
    expect(mocks.post).toHaveBeenCalledWith('/client/employee_app_rollout/7/invite',
      expect.objectContaining({ employee_ids: [3], delivery: 'email' }), { companyId: 7 });
  });

  it('shows no row Invite when the invite list says this person can’t manage invites', async () => {
    mocks.get.mockImplementation(async (path: string) => {
      if (path === '/client/employee_app_rollout/7') {
        return { data: { enabled: true, can_manage_invites: false, invite_batch: null, people: [{ id: 3, name: 'Cy Placeholder', can_invite: true }] } };
      }
      return { data: report([ben, cy, ana]) };
    });
    openPage();
    await screen.findByRole('table');
    await waitFor(() => expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_rollout/7', undefined, { companyId: 7 }));
    expect(screen.queryByRole('button', { name: /^Invite (Ana|Ben|Cy)/ })).toBeNull();
    // The link to the app page stays, without offering to invite.
    expect(screen.queryByRole('link', { name: 'Invite people' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/7/employee-app/rollout');
  });
  describe('row Invite and groups already going out', () => {
    const group = (overrides: Record<string, unknown> = {}) => ({ id: 90, operation: 'invite', state: 'running', total: 1, done: 0, sent: 0,
      problems: 0, started_at: '2026-12-21T01:00:00Z', finished_at: null, started_by: 'Sample Manager', results: [], ...overrides });
    const rolloutLoads = () => mocks.get.mock.calls.filter(([path]) => path === '/client/employee_app_rollout/7').length;
    const inviteButtons = () => screen.getAllByRole('button', { name: 'Invite Cy Placeholder' }) as HTMLButtonElement[];

    it('waits on a group already running when the page opens, then brings Invite back when it ends', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      let finished = false;
      mocks.get.mockImplementation(async (path: string) => {
        if (path === '/client/employee_app_rollout/7') {
          return { data: { enabled: true, can_manage_invites: true, invite_batch: finished ? group({ id: 80, state: 'finished' }) : group({ id: 80, total: 5 }),
            people: [{ id: 3, name: 'Cy Placeholder', can_invite: true, state: 'not_invited' }] } };
        }
        if (path === '/client/employee_app_rollout/7/batches/80') return { data: group({ id: 80, state: finished ? 'finished' : 'running', total: 5 }) };
        return { data: report([ben, cy, ana]) };
      });
      openPage();
      await screen.findByRole('table');
      await waitFor(() => expect(inviteButtons().every((button) => button.disabled)).toBe(true));
      expect(screen.getByText('Invites are going out now. Invite comes back on each row when they finish.')).toBeTruthy();
      // The phone and computer copies of the row both wait.
      expect(inviteButtons()).toHaveLength(2);

      finished = true;
      await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
      await waitFor(() => expect(inviteButtons().every((button) => !button.disabled)).toBe(true));
      expect(screen.queryByText(/Invites are going out now/)).toBeNull();
      expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_rollout/7/batches/80', undefined, expect.objectContaining({ companyId: 7 }));
      expect(rolloutLoads()).toBe(2);
    });

    it('stops saying invites are going out when the group can’t be read for about 2 minutes, and recovers by itself', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      let failing = true;
      mocks.get.mockImplementation(async (path: string) => {
        if (path === '/client/employee_app_rollout/7') {
          return { data: { enabled: true, can_manage_invites: true, invite_batch: group({ id: 80, total: 5 }),
            people: [{ id: 3, name: 'Cy Placeholder', can_invite: true, state: 'not_invited' }] } };
        }
        if (path === '/client/employee_app_rollout/7/batches/80') {
          if (failing) throw Object.assign(new Error('Unavailable'), { status: 503 });
          return { data: group({ id: 80, total: 5 }) };
        }
        return { data: report([ben, cy, ana]) };
      });
      openPage();
      await screen.findByText('Invites are going out now. Invite comes back on each row when they finish.');
      await act(async () => { await vi.advanceTimersByTimeAsync(121_000); });
      expect(screen.queryByText(/Invites are going out now/)).toBeNull();
      expect(screen.getByText('We couldn’t confirm these invites were sent. Refresh the page to check. Invite stays off on each row until we can.')).toBeTruthy();
      expect(inviteButtons().every((button) => button.disabled)).toBe(true);

      failing = false;
      await act(async () => { await vi.advanceTimersByTimeAsync(65_000); });
      await waitFor(() => expect(screen.getByText('Invites are going out now. Invite comes back on each row when they finish.')).toBeTruthy());
    });

    it('keeps Invite off after the group ends until who can be invited has loaded again', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      let release: () => void = () => {};
      const people = [{ id: 3, name: 'Cy Placeholder', can_invite: true, state: 'not_invited' }];
      mocks.get.mockImplementation(async (path: string) => {
        if (path === '/client/employee_app_rollout/7') {
          if (rolloutLoads() === 1) return { data: { enabled: true, can_manage_invites: true, invite_batch: group({ id: 80 }), people } };
          await new Promise<void>((resolve) => { release = resolve; });
          return { data: { enabled: true, can_manage_invites: true, invite_batch: null, people: [{ ...people[0], can_invite: false, state: 'invited' }] } };
        }
        if (path === '/client/employee_app_rollout/7/batches/80') return { data: group({ id: 80, state: 'finished' }) };
        return { data: report([ben, cy, ana]) };
      });
      openPage();
      await screen.findByRole('table');
      await waitFor(() => expect(inviteButtons()).toHaveLength(2));
      await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
      await waitFor(() => expect(rolloutLoads()).toBe(2));
      expect(inviteButtons().every((button) => button.disabled)).toBe(true);
      await act(async () => { release(); });
      await waitFor(() => expect(screen.queryByRole('button', { name: 'Invite Cy Placeholder' })).toBeNull());
    });

    it('doesn’t follow or mention a running group for someone who can’t invite', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      mocks.get.mockImplementation(async (path: string) => (path === '/client/employee_app_rollout/7'
        ? { data: { enabled: true, can_manage_invites: false, invite_batch: group({ id: 80 }), people: [] } }
        : { data: report([ben, cy, ana]) }));
      openPage();
      await screen.findByRole('table');
      await waitFor(() => expect(rolloutLoads()).toBe(1));
      await act(async () => { await vi.advanceTimersByTimeAsync(7_000); });
      expect(screen.queryByText(/Invites are going out now/)).toBeNull();
      expect(mocks.get.mock.calls.some(([path]) => String(path).includes('/batches/'))).toBe(false);
    });

    it('stops waiting on a group the server no longer has', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      mocks.get.mockImplementation(async (path: string) => {
        if (path === '/client/employee_app_rollout/7') {
          return { data: { enabled: true, can_manage_invites: true, invite_batch: rolloutLoads() === 1 ? group({ id: 80 }) : null,
            people: [{ id: 3, name: 'Cy Placeholder', can_invite: true, state: 'not_invited' }] } };
        }
        if (path === '/client/employee_app_rollout/7/batches/80') throw Object.assign(new Error('Not found'), { status: 404 });
        return { data: report([ben, cy, ana]) };
      });
      openPage();
      await screen.findByRole('table');
      await waitFor(() => expect(inviteButtons().every((button) => button.disabled)).toBe(true));
      await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
      await waitFor(() => expect(inviteButtons().every((button) => !button.disabled)).toBe(true));
      expect(screen.queryByText(/Invites are going out now/)).toBeNull();
    });

    it('keeps Invite off on the other rows while one person’s invite can’t be confirmed', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      let failing = true;
      mocks.get.mockImplementation(async (path: string) => {
        if (path === '/client/employee_app_rollout/7') {
          return { data: { enabled: true, can_manage_invites: true, invite_batch: null, people: [
            { id: 3, name: 'Cy Placeholder', can_invite: true, state: 'not_invited' }, { id: 1, name: 'Ana Sample', can_invite: true, state: 'not_invited' },
          ] } };
        }
        if (path === '/client/employee_app_rollout/7/batches/90') {
          if (failing) throw Object.assign(new Error('Unavailable'), { status: 503 });
          return { data: group({ state: 'finished', done: 1, sent: 1, results: [{ id: 3, name: 'Cy Placeholder', outcome: 'sent' }] }) };
        }
        return { data: report([ana, cy]) };
      });
      mocks.post.mockResolvedValue({ data: group() });
      openPage();
      const table = await screen.findByRole('table');
      const other = () => within(table).getByRole('button', { name: 'Invite Ana Sample' }) as HTMLButtonElement;
      await waitFor(() => expect(other().disabled).toBe(false));
      const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
      await user.click(within(table).getByRole('button', { name: 'Invite Cy Placeholder' }));
      await act(async () => { await vi.advanceTimersByTimeAsync(121_000); });
      expect(within(table).getByText('We couldn’t confirm this was sent. Refresh the page to check.')).toBeTruthy();
      expect(other().disabled).toBe(true);

      failing = false;
      await user.click(within(table).getByRole('button', { name: /Check again/ }));
      expect(await within(table).findByText('Invite email sent.')).toBeTruthy();
      await waitFor(() => expect(other().disabled).toBe(false));
    });

    it('shows one result for a person on the phone and computer rows, and reloads who can be invited when it ends', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      let invited = false;
      mocks.get.mockImplementation(async (path: string) => {
        if (path === '/client/employee_app_rollout/7') {
          return { data: { enabled: true, can_manage_invites: true, invite_batch: null,
            people: [{ id: 3, name: 'Cy Placeholder', can_invite: !invited, state: invited ? 'invited' : 'not_invited' }] } };
        }
        if (path === '/client/employee_app_rollout/7/batches/90') {
          invited = true;
          return { data: group({ state: 'finished', done: 1, sent: 1, results: [{ id: 3, name: 'Cy Placeholder', outcome: 'sent' }] }) };
        }
        return { data: report([ben, cy, ana]) };
      });
      mocks.post.mockResolvedValue({ data: group() });
      openPage();
      const table = await screen.findByRole('table');
      const list = screen.getByRole('list', { name: 'Employees' });
      await waitFor(() => expect(inviteButtons()).toHaveLength(2));

      await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(within(table).getByRole('button', { name: 'Invite Cy Placeholder' }));
      const queued = 'Sending the invite to Cy Placeholder. The email goes out in a minute or so.';
      expect(await within(table).findByText(queued)).toBeTruthy();
      // The phone copy says the same, with no second Invite left to tap.
      expect(within(list).getByText(queued)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Invite Cy Placeholder' })).toBeNull();
      // The row reads as being invited straight away, never "Not invited" beside the sending line.
      const cyRow = within(table).getByText(queued).closest('tr') as HTMLElement;
      expect(within(cyRow).getByText('Sending the invite')).toBeTruthy();
      expect(within(cyRow).queryByText('Not invited')).toBeNull();

      const loadsBefore = rolloutLoads();
      await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
      expect(await within(table).findByText('Invite email sent.')).toBeTruthy();
      expect(within(list).getByText('Invite email sent.')).toBeTruthy();
      // One poll for the person, not one per copy of the row.
      expect(mocks.get.mock.calls.filter(([path]) => path === '/client/employee_app_rollout/7/batches/90')).toHaveLength(1);
      await waitFor(() => expect(rolloutLoads()).toBe(loadsBefore + 1));
      // The reload says they're invited now: the result stays, and Invite doesn't come back.
      expect(screen.queryByRole('button', { name: 'Invite Cy Placeholder' })).toBeNull();
      expect(mocks.post).toHaveBeenCalledTimes(1);
    });
  });
});

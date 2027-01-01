// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { changeRequestChip, guamIso, guamParts, parseEntryChanges } from './entry-changes-contracts';

interface RouteContext {
  method: string;
  body: Record<string, unknown> | null;
}

function respond(routes: Record<string, (ctx: RouteContext) => Response | Promise<Response>>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const method = (init?.method ?? 'GET').toUpperCase();
    const rawBody = typeof init?.body === 'string' ? JSON.parse(init.body) as Record<string, unknown> : null;
    const handler = routes[`${method} ${path}`] ?? routes[path];
    return handler ? handler({ method, body: rawBody }) : new Response(null, { status: 404 });
  });
}

const baseRoutes = {
  '/employee/links': () => Response.json({ links: [{ id: 40, company_name: 'Harbor Flight Demo', status: 'active', demo: true }] }),
  '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
};

function loggedShift(): Record<string, unknown> {
  return {
    id: '801',
    status: 'completed',
    entry_source: 'manual_recovery',
    timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-05T08:00:00+10:00',
    clocked_out_at: '2026-12-05T12:00:00+10:00',
    clock_in_work_date: '2026-12-05',
    clock_out_work_date: '2026-12-05',
    workweek_started_on: '2026-11-29',
    crosses_midnight: false,
    worked_seconds: 14_400,
    paid_break_seconds: 0,
    unpaid_break_seconds: 0,
    active_break: null,
    punches: [],
    breaks: [],
    exceptions: [],
    recoveries: [],
  };
}

function clockState(recent: Array<Record<string, unknown>>): Record<string, unknown> {
  return {
    status: 'clocked_out',
    can_clock: true,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-06T10:00:00+10:00',
    local_date: '2026-12-06',
    active_shift: null,
    recent_shifts: recent,
  };
}

const effective = { clocked_in_at: '2026-12-04T22:00:00.000000Z', clocked_out_at: '2026-12-05T02:00:00.000000Z', unpaid_break_seconds: 0 };

function entryShift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    shift_id: '801',
    can_withdraw: true,
    withdraw_blocked_reason: null,
    can_request_change: true,
    change_blocked_reason: null,
    effective,
    change_request: null,
    ...overrides,
  };
}

function changeRequest(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '55',
    shift_id: '801',
    kind: 'change',
    status: 'pending',
    reason: 'Left at 11:30',
    requested_clocked_in_at: '2026-12-04T22:00:00.000000Z',
    requested_clocked_out_at: '2026-12-05T01:30:00.000000Z',
    requested_unpaid_break_seconds: 0,
    requested_at: '2026-12-06T00:00:00.000000Z',
    decided_at: null,
    decision_reason: null,
    ...overrides,
  };
}

beforeEach(() => {
  window.history.pushState({}, '', '/clock');
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterAll(() => {
  vi.unstubAllEnvs();
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

describe('entry change contracts (AP-6)', () => {
  it('parses shifts by id and drops malformed rows', () => {
    const parsed = parseEntryChanges({
      shifts: [entryShift({ change_request: changeRequest() }), { shift_id: 'x' }],
      withdrawn_entries: [
        { shift_id: '9', clocked_in_at: 'a', clocked_out_at: 'b', clock_in_work_date: '2026-12-01', withdrawn_at: 'c', worked_seconds: 60, reason: 'Wrong day' },
        { shift_id: 'bad' },
      ],
    });
    expect(Object.keys(parsed?.shifts ?? {})).toEqual(['801']);
    expect(parsed?.shifts['801'].changeRequest?.status).toBe('pending');
    expect(parsed?.withdrawnEntries.map((row) => row.shiftId)).toEqual(['9']);
    expect(parseEntryChanges({ shifts: 'nope' })).toBeNull();
  });

  it('converts between UTC and Guam wall time', () => {
    expect(guamParts('2026-12-04T22:30:00Z')).toEqual({ date: '2026-12-05', time: '08:30' });
    expect(guamIso('2026-12-05', '08:30')).toBe('2026-12-05T08:30:00+10:00');
    expect(guamIso('2026-12-05', '8:30')).toBeNull();
  });

  it('labels every change request status in words', () => {
    const base = parseEntryChanges({ shifts: [entryShift({ change_request: changeRequest() })], withdrawn_entries: [] })!.shifts['801'].changeRequest!;
    expect(changeRequestChip({ ...base, status: 'pending' }).label).toBe('Sent for approval');
    expect(changeRequestChip({ ...base, status: 'approved' }).label).toBe('Change approved');
    expect(changeRequestChip({ ...base, status: 'rejected' }).label).toBe('Change not approved');
  });
});

describe('withdraw and request change on the clock page (AP-6)', () => {
  it('says why an approved day cannot be changed and who to ask', async () => {
    const reason = "This day is approved, so it can't be changed here: approved time goes to payroll as it is. If something is wrong, ask Pat Lee, who approved it, or your manager to fix it.";
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [entryShift({ can_withdraw: false, can_request_change: false, change_blocked_reason: reason })], withdrawn_entries: [],
      }),
    }));
    render(<EmployeeApp />);
    const row = await screen.findByTestId('entry-changes-801');
    expect(within(row).getByText(reason)).toBeTruthy();
    expect(within(row).queryByRole('button', { name: 'Request change' })).toBeNull();
  });

  it('withdraws a logged entry with a reason and lists it as Withdrawn', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    let withdrawn = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState(withdrawn ? [] : [loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json(withdrawn
        ? {
          shifts: [],
          withdrawn_entries: [{
            shift_id: '801', clocked_in_at: effective.clocked_in_at, clocked_out_at: effective.clocked_out_at, clock_in_work_date: '2026-12-05',
            worked_seconds: 14_400, timezone: 'Pacific/Guam', withdrawn_at: '2026-12-06T00:05:00.000000Z', reason: 'Logged the wrong day',
          }],
        }
        : { shifts: [entryShift()], withdrawn_entries: [] }),
      'POST /employee/clock/entry_changes/withdrawals': ({ body }) => {
        posts.push(body);
        withdrawn = true;
        return Response.json({ withdrawal: changeRequest({ id: '56', kind: 'withdrawal', status: 'withdrawn', reason: 'Logged the wrong day' }) }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Withdraw' }));
    await user.click(within(row).getByRole('button', { name: 'Withdraw entry' }));
    // The reason is required, so an empty submit sends nothing.
    expect(posts).toHaveLength(0);

    await user.type(within(row).getByLabelText('Reason'), 'Logged the wrong day');
    await user.click(within(row).getByRole('button', { name: 'Withdraw entry' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ shift_id: '801', reason: 'Logged the wrong day' });
    expect(String(posts[0]?.action_key)).toMatch(/^withdraw-/);

    const list = await screen.findByRole('list', { name: 'Withdrawn entries' });
    expect(within(list).getByText('Withdrawn')).toBeTruthy();
    expect(list.textContent).toContain('Logged the wrong day');
    expect(screen.queryByTestId('entry-changes-801')).toBeNull();
  });

  it('sends a change request with Guam times and shows it as pending', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    let requested = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [requested ? entryShift({ can_request_change: false, change_request: changeRequest() }) : entryShift()],
        withdrawn_entries: [],
      }),
      'POST /employee/clock/entry_changes/change_requests': ({ body }) => {
        posts.push(body);
        requested = true;
        return Response.json({ change_request: changeRequest() }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Request change' }));
    const form = within(row).getByRole('form', { name: 'Request a change' });
    expect(within(form).getByText(/Times are in Guam time\.$/)).toBeTruthy();
    expect((within(form).getByLabelText('Start time') as HTMLInputElement).value).toBe('08:00');
    const endTime = within(form).getByLabelText('End time');
    await user.clear(endTime);
    await user.type(endTime, '11:30');
    await user.type(within(form).getByLabelText('Reason'), 'Left at 11:30');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));

    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({
      shift_id: '801',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T11:30:00+10:00',
      // The break was left as it is, so none is sent and the shift keeps its own.
      unpaid_break_minutes: null,
      reason: 'Left at 11:30',
    });
    const status = await within(row).findByTestId('entry-change-status');
    expect(status.textContent).toContain('Sent for approval');
    expect(within(row).queryByRole('button', { name: 'Request change' })).toBeNull();
  });

  it('uses a fresh action key after the server refuses, so a retry never sticks on a used key', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({ shifts: [entryShift()], withdrawn_entries: [] }),
      'POST /employee/clock/entry_changes/change_requests': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'overlapping_shift', error: 'Those times overlap another shift.' }, { status: 422 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Request change' }));
    const form = within(row).getByRole('form', { name: 'Request a change' });
    await user.type(within(form).getByLabelText('Reason'), 'Left early');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    expect(await within(form).findByText('Those times overlap another shift.')).toBeTruthy();
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await waitFor(() => expect(posts).toHaveLength(2));
    expect(posts[1]?.action_key).not.toBe(posts[0]?.action_key);
  });

  it('shows a rejected request with the reviewer note and no controls on a decided shift', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [entryShift({
          can_withdraw: false, can_request_change: false,
          change_request: changeRequest({ status: 'rejected', decision_reason: 'Badge log shows 12:00', decided_at: '2026-12-06T01:00:00Z' }),
        })],
        withdrawn_entries: [],
      }),
    }));
    render(<EmployeeApp />);
    const status = await screen.findByTestId('entry-change-status');
    expect(status.textContent).toContain('Change not approved');
    expect(status.textContent).toContain('Badge log shows 12:00');
    const row = screen.getByTestId('entry-changes-801');
    expect(within(row).queryByRole('button', { name: 'Withdraw' })).toBeNull();
    expect(within(row).queryByRole('button', { name: 'Request change' })).toBeNull();
  });
});

describe('keyboard focus on the inline entry-change forms (AP-6)', () => {
  it('Request change: focus goes to the first field, Cancel returns it to the button', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({ shifts: [entryShift()], withdrawn_entries: [] }),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Request change' }));
    const form = within(row).getByRole('form', { name: 'Request a change' });
    expect(document.activeElement).toBe(within(form).getByLabelText('Start date'));
    await user.click(within(form).getByRole('button', { name: 'Cancel' }));
    expect(document.activeElement).toBe(within(row).getByRole('button', { name: 'Request change' }));
  });

  it('Request change: after sending, focus lands on the new request status', async () => {
    let requested = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [requested ? entryShift({ can_request_change: false, change_request: changeRequest() }) : entryShift()],
        withdrawn_entries: [],
      }),
      'POST /employee/clock/entry_changes/change_requests': () => {
        requested = true;
        return Response.json({ change_request: changeRequest() }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Request change' }));
    const form = within(row).getByRole('form', { name: 'Request a change' });
    await user.type(within(form).getByLabelText('Reason'), 'Left at 11:30');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));

    const status = await screen.findByTestId('entry-change-status');
    await waitFor(() => expect(document.activeElement).toBe(status));
    expect(status.textContent).toContain('Sent for approval');
  });

  it('Withdraw: focus goes to the reason, Cancel returns it to Withdraw', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json({ shifts: [entryShift()], withdrawn_entries: [] }),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Withdraw' }));
    expect(document.activeElement).toBe(within(row).getByLabelText('Reason'));
    await user.click(within(row).getByRole('button', { name: 'Keep it' }));
    expect(document.activeElement).toBe(within(row).getByRole('button', { name: 'Withdraw' }));
  });

  it('Withdraw: after withdrawing, the outcome shows and takes focus where the entry was', async () => {
    let withdrawn = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState(withdrawn ? [] : [loggedShift()])),
      'GET /employee/clock/entry_changes': () => Response.json(withdrawn
        ? {
          shifts: [],
          withdrawn_entries: [{
            shift_id: '801', clocked_in_at: effective.clocked_in_at, clocked_out_at: effective.clocked_out_at, clock_in_work_date: '2026-12-05',
            worked_seconds: 14_400, timezone: 'Pacific/Guam', withdrawn_at: '2026-12-06T00:05:00.000000Z', reason: 'Logged the wrong day',
          }],
        }
        : { shifts: [entryShift()], withdrawn_entries: [] }),
      'POST /employee/clock/entry_changes/withdrawals': () => {
        withdrawn = true;
        return Response.json({ withdrawal: changeRequest({ id: '56', kind: 'withdrawal', status: 'withdrawn', reason: 'Logged the wrong day' }) }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Withdraw' }));
    await user.keyboard('Logged the wrong day{Enter}');

    const list = await screen.findByRole('list', { name: 'Withdrawn entries' });
    expect(within(list).getAllByRole('listitem')).toHaveLength(1);
    const note = screen.getByTestId('entry-just-withdrawn');
    expect(note.closest('ul')?.getAttribute('aria-label')).toBe('Recent shifts');
    expect(note.textContent).toContain('Entry withdrawn.');
    await waitFor(() => expect(document.activeElement).toBe(note));
    expect(list.textContent).toContain('Logged the wrong day');
  });

  it('does not take focus back if the person moved to another control before the reload finished', async () => {
    let requested = false;
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => { release = resolve; });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([loggedShift()])),
      'GET /employee/clock/entry_changes': async () => {
        if (requested) await held;
        return Response.json({
          shifts: [requested ? entryShift({ can_request_change: false, change_request: changeRequest() }) : entryShift()],
          withdrawn_entries: [],
        });
      },
      'POST /employee/clock/entry_changes/change_requests': () => {
        requested = true;
        return Response.json({ change_request: changeRequest() }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Request change' }));
    const form = within(row).getByRole('form', { name: 'Request a change' });
    await user.type(within(form).getByLabelText('Reason'), 'Left at 11:30');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await waitFor(() => expect(screen.queryByRole('form', { name: 'Request a change' })).toBeNull());

    // While the shifts reload, the person starts something else.
    const elsewhere = screen.getByRole('link', { name: 'Back to Home' });
    elsewhere.focus();
    release();

    const status = await screen.findByTestId('entry-change-status');
    expect(status.textContent).toContain('Sent for approval');
    expect(document.activeElement).toBe(elsewhere);
  });
});

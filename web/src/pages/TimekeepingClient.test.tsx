// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import TimekeepingActivityHistory from './TimekeepingActivityHistory';
import TimekeepingAssignments from './TimekeepingAssignments';
import TimekeepingLocationRules from './TimekeepingLocationRules';
import TimekeepingSchedule from './TimekeepingSchedule';
import TimekeepingTeam from './TimekeepingTeam';
import TimekeepingWorkforceExports from './TimekeepingWorkforceExports';

vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 14 }) }));

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('Time pages when the company pauses the phone clock', () => {
  it.each([
    ['schedule', TimekeepingSchedule, ['schedule_board']],
    ['team', TimekeepingTeam, ['team/whos_working', 'team/activity']],
    ['assignments', TimekeepingAssignments, ['assignments']],
    ['location rules', TimekeepingLocationRules, ['location_rules']],
    ['hours', TimekeepingWorkforceExports, ['workforce_exports']],
    ['activity history', TimekeepingActivityHistory, ['activity_history']],
  ] as const)('%s stays in the client portal', async (_name, Page, endpoints) => {
    const get = vi.spyOn(api, 'get').mockRejectedValue(
      new ApiError('Clock paused', 404, undefined, { code: 'module_switched_off' }),
    );
    render(<MemoryRouter><FeedbackProvider><Page audience="client" /></FeedbackProvider></MemoryRouter>);
    expect(await screen.findByText(/is (?:paused|off|switched off) for this company/i)).toBeTruthy();
    expect(get.mock.calls.map(([path]) => path).sort()).toEqual(
      endpoints.map((endpoint) => `/client/timekeeping_${endpoint}`).sort(),
    );
    expect(screen.queryByText(/ask .*admin/i)).toBeNull();
  });
});

// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import type { TaxReturnsSummary, TaxReturnSummary, TaxWorkflowStage } from '@/services/tax-practice';
import type { DailyTask } from '@/services/tax-practice-work';
import { TaxHome } from './TaxHome';

const mocks = vi.hoisted(() => ({
  taxApi: {
    listReturns: vi.fn(),
    getReturnsSummary: vi.fn(),
    listStaffMembers: vi.fn(),
    listWorkflowStages: vi.fn(),
    listClients: vi.fn(),
    createClient: vi.fn(),
    createReturn: vi.fn(),
  },
  workApi: {
    listDailyTasks: vi.fn(),
  },
  accessApi: { shareRequests: vi.fn() },
}));

vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.taxApi }));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.workApi }));
vi.mock('@/services/tax-portal-access', () => ({ taxPortalAccessApi: mocks.accessApi }));

const context = {
  organization_id: 1,
  organization_name: 'Example Firm',
  demo: true,
  user_id: 7,
  grant_id: 4,
  tax_role: 'admin' as const,
};

const stage = (overrides: Partial<TaxWorkflowStage>): TaxWorkflowStage => ({
  id: 1,
  name: 'In Preparation',
  slug: 'in_preparation',
  description: null,
  color: '#3B82F6',
  position: 10,
  notify_client: false,
  is_active: true,
  requires_signature_before_entry: false,
  requests_signature_on_entry: false,
  is_terminal: false,
  portal_action_kind: 'none',
  platform_default_key: 'in_preparation',
  ...overrides,
});

const STAGES: TaxWorkflowStage[] = [
  stage({ id: 1, name: 'In Preparation', slug: 'in_preparation' }),
  stage({ id: 2, name: 'In Review', slug: 'in_review', platform_default_key: 'in_review' }),
  stage({ id: 3, name: 'Ready for Pickup', slug: 'ready_for_pickup', portal_action_kind: 'ready_for_pickup', platform_default_key: 'ready_for_pickup' }),
  stage({ id: 4, name: 'Complete', slug: 'complete', is_terminal: true, platform_default_key: 'complete' }),
];

const taxReturn = (overrides: Partial<TaxReturnSummary>): TaxReturnSummary => ({
  id: 10,
  tax_client_id: 1,
  client_display_name: 'Sample Taxpayer',
  tax_year: 2025,
  return_type: 'individual',
  form_type: '1040',
  jurisdiction: 'guam',
  due_on: '2026-12-20',
  stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: null, is_terminal: false },
  assigned_to: { id: 4, name: 'Sample Preparer' },
  reviewed_by: { id: 7, name: 'Sample Reviewer' },
  filed_at: null,
  signature_status: 'not_needed',
  payment_status: 'paid',
  balance_due_cents: 0,
  ...overrides,
});

const OLDEST_LATE = taxReturn({
  id: 11,
  client_display_name: 'Oldest Late Client',
  due_on: '2026-11-15',
  stage: { id: 2, name: 'In Review', slug: 'in_review', color: null, is_terminal: false },
  reviewed_by: { id: 7, name: 'Sample Reviewer' },
  payment_status: 'unpaid',
  balance_due_cents: 35000,
});
const RECENT_LATE = taxReturn({
  id: 12,
  client_display_name: 'Recent Late Client',
  due_on: '2026-12-01',
  stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: null, is_terminal: false },
  reviewed_by: null,
});

// The server works out every count; the page only shows them.
function summaryOf(overrides: Partial<TaxReturnsSummary>): TaxReturnsSummary {
  return {
    counts: {
      total: 4, open: 3, finished: 1, late: 2, due_soon: 1, in_review: 1, ready_for_pickup: 1, unpaid: 2, mine: 0,
      waiting_for_my_review: 1,
    },
    by_stage: [],
    today: '2026-12-11',
    late_returns: [OLDEST_LATE, RECENT_LATE],
    waiting_for_my_review: [OLDEST_LATE],
    ...overrides,
  };
}

const dailyTask = (overrides: Partial<DailyTask>): DailyTask => ({
  id: 30,
  task_date: '2026-12-11',
  title: 'Call client about missing W-2',
  description: null,
  priority: 'high',
  status: 'in_progress',
  done: false,
  position: 0,
  due_on: '2026-12-11',
  assigned_to_id: 7,
  created_by_id: 7,
  completed_at: null,
  completed_by_id: null,
  tax_client_id: 1,
  tax_client_name: 'Sample Taxpayer',
  practice_service_type_id: null,
  tax_return_id: 10,
  copied_from_id: null,
  created_at: '2026-12-11T00:00:00Z',
  updated_at: '2026-12-11T00:00:00Z',
  ...overrides,
});

function renderHome() {
  return render(
    <MemoryRouter initialEntries={['/tax']}>
      <TaxPracticeContextProvider value={context}>
        <Routes>
          <Route path="/tax" element={<TaxHome />} />
          <Route path="/tax/returns/:returnId" element={<p>Return detail</p>} />
          <Route path="/tax/clients/:clientId" element={<p>Client detail</p>} />
        </Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  vi.useFakeTimers({ shouldAdvanceTime: true });
  // 2026-12-11 10:00 Guam time
  vi.setSystemTime(new Date('2026-12-11T00:00:00Z'));

  mocks.taxApi.listWorkflowStages.mockResolvedValue(STAGES);
  mocks.taxApi.listClients.mockResolvedValue({ items: [], page: 1, perPage: 1, total: 14 });
  mocks.taxApi.listStaffMembers.mockResolvedValue([
    { id: 8, name: 'Colleague Checker', tax_role: 'employee' },
    { id: 7, name: 'Sample Reviewer', tax_role: 'admin' },
  ]);
  mocks.taxApi.getReturnsSummary.mockResolvedValue(summaryOf({}));
  mocks.accessApi.shareRequests.mockResolvedValue({ share_requests: [], can_invite: true });
  mocks.workApi.listDailyTasks.mockResolvedValue({
    daily_tasks: [dailyTask({})],
    meta: { from: '2026-12-11', to: '2026-12-11', scope: 'mine', today: '2026-12-11' },
    statuses: [],
    done_statuses: [],
    priorities: [],
  });
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('Tax Home overview', () => {
  it('shows all 5 clickable summary tiles with accurate counts and matching filter URLs', async () => {
    renderHome();
    const overview = await screen.findByRole('region', { name: 'Practice overview' });

    const lateTile = within(overview).getByRole('link', { name: /Late/ });
    expect(lateTile.getAttribute('href')).toBe('/tax/returns?due=late');
    expect(within(lateTile).getByText('2')).toBeTruthy();

    const weekTile = within(overview).getByRole('link', { name: /Due in 7 days/ });
    expect(weekTile.getAttribute('href')).toBe('/tax/returns?due=week');
    expect(within(weekTile).getByText('1')).toBeTruthy();

    const reviewTile = within(overview).getByRole('link', { name: /In review/ });
    expect(reviewTile.getAttribute('href')).toBe('/tax/returns?quick=in_review');
    expect(within(reviewTile).getByText('1')).toBeTruthy();

    const pickupTile = within(overview).getByRole('link', { name: /Ready for pickup/ });
    expect(pickupTile.getAttribute('href')).toBe('/tax/returns?quick=ready_for_pickup');
    expect(within(pickupTile).getByText('1')).toBeTruthy();

    const unpaidTile = within(overview).getByRole('link', { name: /Unpaid balance/ });
    expect(unpaidTile.getAttribute('href')).toBe('/tax/returns?balance=unpaid&state=all');
    expect(within(unpaidTile).getByText('2')).toBeTruthy();

    expect(screen.getByText(/All dates and times are Guam time\./)).toBeTruthy();
    expect(document.body.textContent).not.toContain('ChST');
  });

  it('lists Waiting for my review, My work today, and Late returns sorted oldest due date first', async () => {
    renderHome();

    const reviewList = await screen.findByRole('list', { name: 'Returns waiting for my review' });
    expect(within(reviewList).getByText('Oldest Late Client')).toBeTruthy();
    expect(within(reviewList).getByRole('link', { name: 'Open' }).getAttribute('href')).toBe('/tax/returns/11');

    const dailyList = screen.getByRole('list', { name: 'My work today' });
    expect(within(dailyList).getByText('Call client about missing W-2')).toBeTruthy();

    const lateList = screen.getByRole('list', { name: 'Late returns' });
    const items = within(lateList).getAllByRole('listitem');
    expect(items).toHaveLength(2);
    expect(items[0].textContent).toContain('Oldest Late Client');
    expect(items[0].textContent).toContain('Late');
    expect(items[0].textContent).toContain('Preparer: Sample Preparer · Reviewer: Sample Reviewer');
    expect(items[1].textContent).toContain('Recent Late Client');
    expect(lateList.textContent).not.toContain('Finished Client');
  });

  it('lists who clients asked to share with, and links to their invitation', async () => {
    const request = {
      id: 81, tax_client_id: 5, client_name: 'Sample Taxpayer', person_name: 'Sample Son', email: null, relationship: 'child', link_relationship: 'authorized_representative',
      tax_return_consent_id: 44, tax_year: null, consent_expires_at: '2027-12-03T00:00:00Z', requested_at: '2026-12-03T00:00:00Z',
    };
    mocks.accessApi.shareRequests.mockResolvedValue({ share_requests: [request], can_invite: true });
    renderHome();
    const list = await screen.findByRole('list', { name: 'People to invite' });
    expect(within(list).getByText('Sample Taxpayer wants to share with Sample Son')).toBeTruthy();
    expect(within(list).getByRole('link', { name: 'Invite Sample Son' }).getAttribute('href')).toBe('/tax/clients/5/portal');

    // Only a Tax admin sends the invitation; everyone else sees who asked and the signed form.
    cleanup();
    mocks.accessApi.shareRequests.mockResolvedValue({ share_requests: [request], can_invite: false });
    renderHome();
    expect(await screen.findByText(/A Tax admin sends the invitation/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'See the signed form' }).getAttribute('href')).toBe('/tax/clients/5/consents');

    // Nobody waiting, or a failed check, leaves the page as it was.
    cleanup();
    mocks.accessApi.shareRequests.mockRejectedValue(new Error('offline'));
    renderHome();
    expect(await screen.findByRole('heading', { name: 'Late returns' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'People to invite' })).toBeNull();
  });

  it('opens New client and New return dialogs directly from quick action buttons', async () => {
    renderHome();
    await screen.findByRole('heading', { name: 'Tax Home' });

    await userEvent.click(screen.getByRole('button', { name: /New client/ }));
    expect(await screen.findByRole('dialog', { name: 'Add a tax client' })).toBeTruthy();
    await userEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Cancel' }));

    await userEvent.click(screen.getByRole('button', { name: /New return/ }));
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    expect(within(within(dialog).getByLabelText('Reviewer')).getByRole('option', { name: 'Colleague Checker' })).toBeTruthy();
  });

  it('shows counts past 1,000 returns from one summary request, without loading the returns', async () => {
    mocks.taxApi.getReturnsSummary.mockResolvedValue(summaryOf({
      counts: {
        total: 1450, open: 1300, finished: 150, late: 240, due_soon: 85, in_review: 60, ready_for_pickup: 30, unpaid: 410,
        mine: 120, waiting_for_my_review: 12,
      },
      late_returns: Array.from({ length: 10 }, (_, index) => taxReturn({ id: 500 + index, client_display_name: `Late Client ${index}`, due_on: '2026-11-01' })),
    }));

    renderHome();
    const overview = await screen.findByRole('region', { name: 'Practice overview' });
    expect(within(within(overview).getByRole('link', { name: /Late/ })).getByText('240')).toBeTruthy();
    expect(within(within(overview).getByRole('link', { name: /Unpaid balance/ })).getByText('410')).toBeTruthy();
    expect(screen.getByText(/Showing the 10 most overdue of 240/)).toBeTruthy();
    expect(mocks.taxApi.getReturnsSummary).toHaveBeenCalledTimes(1);
    expect(mocks.taxApi.listReturns).not.toHaveBeenCalled();
  });

  it('says every open return is on track only when the server counts none late', async () => {
    mocks.taxApi.getReturnsSummary.mockResolvedValue(summaryOf({
      counts: { total: 3, open: 3, finished: 0, late: 0, due_soon: 0, in_review: 0, ready_for_pickup: 0, unpaid: 0, mine: 0, waiting_for_my_review: 0 },
      late_returns: [],
      waiting_for_my_review: [],
    }));
    renderHome();
    expect(await screen.findByText(/Every open return is on track/)).toBeTruthy();
    expect(screen.getByText('All open returns on time')).toBeTruthy();
  });
});

// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import type { TaxReturnSummary, TaxWorkflowStage } from '@/services/tax-practice';
import type { DailyTask } from '@/services/tax-practice-work';
import { TaxHome } from './TaxHome';

const mocks = vi.hoisted(() => ({
  taxApi: {
    listReturns: vi.fn(),
    listWorkflowStages: vi.fn(),
    listClients: vi.fn(),
    createClient: vi.fn(),
    createReturn: vi.fn(),
  },
  adminApi: {
    grants: vi.fn(),
  },
  workApi: {
    listDailyTasks: vi.fn(),
  },
}));

vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.taxApi }));
vi.mock('@/services/tax-practice-admin', () => ({ taxPracticeAdminApi: mocks.adminApi }));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.workApi }));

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
  mocks.adminApi.grants.mockResolvedValue([
    { id: 1, user_id: 7, user_name: 'Sample Reviewer', user_email: 'reviewer@example.com', tax_role: 'admin', status: 'active', revoked_at: null, user_active: true },
    { id: 2, user_id: 8, user_name: 'Colleague Checker', user_email: 'checker@example.com', tax_role: 'employee', status: 'active', revoked_at: null, user_active: true },
  ]);
  mocks.taxApi.listReturns.mockResolvedValue({
    items: [
      // Late (older) + In Review + waiting for user #7 + unpaid
      taxReturn({
        id: 11,
        client_display_name: 'Oldest Late Client',
        due_on: '2026-11-15',
        stage: { id: 2, name: 'In Review', slug: 'in_review', color: null, is_terminal: false },
        reviewed_by: { id: 7, name: 'Sample Reviewer' },
        payment_status: 'unpaid',
        balance_due_cents: 35000,
      }),
      // Late (newer)
      taxReturn({
        id: 12,
        client_display_name: 'Recent Late Client',
        due_on: '2026-12-01',
        stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: null, is_terminal: false },
        reviewed_by: null,
      }),
      // Due within 7 days + Ready for Pickup
      taxReturn({
        id: 13,
        client_display_name: 'Due Soon Client',
        due_on: '2026-12-15',
        stage: { id: 3, name: 'Ready for Pickup', slug: 'ready_for_pickup', color: null, is_terminal: false, portal_action_kind: 'ready_for_pickup' },
        payment_status: 'partially_paid',
        balance_due_cents: 10000,
      }),
      // Complete return past due date: must NOT count as late
      taxReturn({
        id: 14,
        client_display_name: 'Finished Client',
        due_on: '2026-10-15',
        stage: { id: 4, name: 'Complete', slug: 'complete', color: null, is_terminal: true },
        balance_due_cents: 0,
      }),
    ],
    page: 1,
    perPage: 100,
    total: 4,
  });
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
    expect(unpaidTile.getAttribute('href')).toBe('/tax/returns?balance=unpaid');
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

  it('scans past page 1 for late returns and avoids saying "on track" when results are capped', async () => {
    const cleanPage = (page: number) => Array.from({ length: 100 }, (_, index) => taxReturn({
      id: page * 1000 + index,
      client_display_name: `On Time Client ${page}-${index}`,
      due_on: '2027-04-15',
      stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: null, is_terminal: false },
      reviewed_by: null,
      balance_due_cents: 0,
      payment_status: 'paid',
    }));

    mocks.taxApi.listReturns.mockImplementation(({ page }: { page?: number }) => Promise.resolve({
      items: cleanPage(page ?? 1),
      page: page ?? 1,
      perPage: 100,
      total: 1200,
    }));

    renderHome();
    await screen.findByRole('region', { name: 'Practice overview' });
    expect(screen.getByText(/None in the newest loaded returns/)).toBeTruthy();
    expect(screen.getByText(/No late returns in the newest 1000 of 1200 returns/)).toBeTruthy();
    expect(screen.queryByText(/Every open return is on track/)).toBeNull();
  });

  it('recognizes a renamed default In Review stage via workflow-stage platform_default_key', async () => {
    mocks.taxApi.listWorkflowStages.mockResolvedValue([
      ...STAGES.filter((item) => item.id !== 2),
      stage({ id: 2, name: 'Manager Check', slug: 'manager_check', platform_default_key: 'in_review' }),
    ]);
    mocks.taxApi.listReturns.mockResolvedValue({
      items: [
        taxReturn({
          id: 21,
          client_display_name: 'Renamed Stage Client',
          due_on: '2026-12-20',
          // Return payload omits platform_default_key (matching tax_return_payload.rb).
          stage: { id: 2, name: 'Manager Check', slug: 'manager_check', color: null, is_terminal: false },
          reviewed_by: { id: 7, name: 'Sample Reviewer' },
        }),
      ],
      page: 1,
      perPage: 100,
      total: 1,
    });

    renderHome();
    const overview = await screen.findByRole('region', { name: 'Practice overview' });
    const reviewTile = within(overview).getByRole('link', { name: /In review/ });
    expect(within(reviewTile).getByText('1')).toBeTruthy();
    expect(reviewTile.getAttribute('href')).toBe('/tax/returns?quick=in_review');

    const reviewList = screen.getByRole('list', { name: 'Returns waiting for my review' });
    expect(within(reviewList).getByText('Renamed Stage Client')).toBeTruthy();
  });
});

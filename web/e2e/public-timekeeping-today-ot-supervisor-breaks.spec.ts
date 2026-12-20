import { expect, test, type Page } from '@playwright/test';

async function mockStaffSession(page: Page): Promise<void> {
  const company = {
    id: 1,
    name: 'AIRE Flight Demo',
    active: true,
    payroll_environment: 'live',
    active_employees: 4,
    total_employees: 4,
    pay_frequency: 'biweekly',
    client_capabilities: ['manage_client_configuration', 'manage_client_administration'],
  };

  await page.route('**/api/v1/auth/me', (route) => route.fulfill({
    contentType: 'application/json',
    body: JSON.stringify({
      user: {
        id: 1,
        email: 'admin@example.test',
        name: 'Rosa Admin',
        role: 'org_admin',
        organization_id: 1,
        organization_name: 'Cornerstone',
        company_id: 1,
        company_name: 'AIRE Flight Demo',
        assigned_company_ids: [1],
        capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration', 'manage_client_administration'],
      },
    }),
  }));

  await page.route('**/api/v1/companies', (route) => route.fulfill({
    contentType: 'application/json',
    body: JSON.stringify({
      companies: [company],
      can_manage_clients: true,
      can_view_client_management: true,
      can_switch_company: false,
      current_company_id: 1,
    }),
  }));
}

test('TimekeepingToday renders projected overtime hours cleanly at 1280px and 390px with zero horizontal overflow', async ({ page }, testInfo) => {
  await mockStaffSession(page);

  await page.route('**/api/v1/admin/timekeeping_today', (route) => route.fulfill({
    contentType: 'application/json',
    body: JSON.stringify({
      company_id: 1,
      scope: 'staff',
      timezone: 'Pacific/Guam',
      as_of: '2026-12-17T10:00:00+10:00',
      work_date: '2026-12-17',
      review_groups_assigned: true,
      attention_count: 5,
      attention_items: [
        {
          category: 'pending_time_and_overtime',
          title: 'Pending time and overtime',
          count: 3,
          severity: 'critical',
          summary: '3 shifts awaiting approval · 2 overtime items pending (4.5h projected)',
          review_path: '/companies/1/timekeeping-review?status=pending',
          review_label: 'Review shifts',
          details: {
            pending_approval_count: 3,
            needs_correction_count: 0,
            overtime_pending_count: 2,
            projected_overtime_hours: 4.5,
            auto_closed_count: 0,
            exception_count: 0,
          },
        },
        {
          category: 'open_clocks',
          title: 'Open clocks',
          count: 2,
          severity: 'info',
          summary: '2 workers clocked in (1 on break)',
          review_path: '/companies/1/timekeeping-team',
          review_label: "Open Who's Working",
          details: { open_count: 2, stale_count: 0, overdue_count: 0, on_break_count: 1 },
        },
      ],
      categories: [
        {
          category: 'pending_time_and_overtime',
          title: 'Pending time and overtime',
          count: 3,
          severity: 'critical',
          summary: '3 shifts awaiting approval · 2 overtime items pending (4.5h projected)',
          review_path: '/companies/1/timekeeping-review?status=pending',
          review_label: 'Review shifts',
          details: {
            pending_approval_count: 3,
            needs_correction_count: 0,
            overtime_pending_count: 2,
            projected_overtime_hours: 4.5,
            auto_closed_count: 0,
            exception_count: 0,
          },
        },
        {
          category: 'open_clocks',
          title: 'Open clocks',
          count: 2,
          severity: 'info',
          summary: '2 workers clocked in (1 on break)',
          review_path: '/companies/1/timekeeping-team',
          review_label: "Open Who's Working",
          details: { open_count: 2, stale_count: 0, overdue_count: 0, on_break_count: 1 },
        },
      ],
      whos_working: {
        company_id: 1,
        timezone: 'Pacific/Guam',
        as_of: '2026-12-17T10:00:00+10:00',
        work_date: '2026-12-17',
        review_groups_assigned: true,
        working: [
          {
            employee_id: 101,
            full_name: 'Ana Cruz',
            shift_id: '501',
            status: 'working',
            clocked_in_at: '2026-12-17T08:00:00+10:00',
            elapsed_seconds: 7200,
            worked_seconds_so_far: 7200,
            on_break_since: null,
            break_elapsed_seconds: null,
            break_type: null,
            work_category_id: '10',
            work_category_name: 'Dispatch',
            site_name: 'Main Hangar',
            stale: false,
            stale_reason: null,
            attendance: null,
          },
        ],
        scheduled_not_clocked_in: [],
        summary: {
          total_clocked_in: 1,
          working_count: 1,
          on_break_count: 0,
          stale_count: 0,
          starting_count: 0,
          late_count: 0,
          missed_count: 0,
          upcoming_count: 0,
        },
      },
    }),
  }));

  await page.setViewportSize({ width: 1280, height: 800 });
  await page.goto('/companies/1/timekeeping-today');
  await expect(page.getByTestId('today-projected-overtime-hours')).toHaveText('4.5h projected OT');
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  await page.screenshot({ path: testInfo.outputPath('today-projected-ot-1280.png'), fullPage: true });

  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.getByTestId('today-projected-overtime-hours')).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  await page.screenshot({ path: testInfo.outputPath('today-projected-ot-390.png'), fullPage: true });
});

test('TimekeepingTeam supervisor live break controls have 44px+ targets, lunch relief prompt, and zero overflow at 1280px and 390px', async ({ page }, testInfo) => {
  await mockStaffSession(page);

  let endPayload: Record<string, unknown> | null = null;
  let workingState = [
    {
      employee_id: 55,
      full_name: 'Ana Cruz',
      shift_id: '501',
      status: 'working',
      clocked_in_at: '2026-12-17T08:00:00+10:00',
      worked_seconds_so_far: 7200,
      on_break_since: null,
      break_type: null,
      work_category_name: 'Dispatch',
      site_name: 'Main Hangar',
      attendance: null,
    },
    {
      employee_id: 77,
      full_name: 'Cora Lim',
      shift_id: '502',
      status: 'on_break',
      clocked_in_at: '2026-12-17T08:00:00+10:00',
      worked_seconds_so_far: 5400,
      on_break_since: '2026-12-17T09:30:00+10:00',
      break_type: 'unpaid_meal',
      work_category_name: 'Maintenance',
      site_name: 'Main Hangar',
      attendance: null,
    },
  ];

  await page.route('**/api/v1/admin/timekeeping_team/whos_working', (route) => route.fulfill({
    contentType: 'application/json',
    body: JSON.stringify({
      break_types: ['paid_rest', 'unpaid_meal'],
      // W-B1: the after-lunch question is opt-in; this test checks its prompt.
      meal_relief_question: true,
      rest_break_minutes: 10,
      minimum_unpaid_meal_minutes: 30,
      company_id: 1,
      timezone: 'Pacific/Guam',
      as_of: '2026-12-17T10:05:00+10:00',
      work_date: '2026-12-17',
      working: workingState,
      scheduled_not_clocked_in: [],
      summary: {
        working_count: workingState.filter((row) => row.status === 'working').length,
        on_break_count: workingState.filter((row) => row.status === 'on_break').length,
        starting_count: 0,
        late_count: 0,
        missed_count: 0,
        upcoming_count: 0,
      },
    }),
  }));

  await page.route('**/api/v1/admin/timekeeping_team/activity**', (route) => route.fulfill({
    contentType: 'application/json',
    body: JSON.stringify({
      break_types: ['paid_rest', 'unpaid_meal'],
      // W-B1: the after-lunch question is opt-in; this test checks its prompt.
      meal_relief_question: true,
      rest_break_minutes: 10,
      minimum_unpaid_meal_minutes: 30,
      company_id: 1,
      timezone: 'Pacific/Guam',
      week_start: '2026-12-13',
      week_end: '2026-12-19',
      previous_week_start: '2026-12-06',
      next_week_start: '2026-12-20',
      workers: [],
      recordable_workers: [
        { employee_id: 55, full_name: 'Ana Cruz' },
        { employee_id: 77, full_name: 'Cora Lim' },
      ],
      refused_clock_ins: [],
      summary: {
        worker_count: 2,
        scheduled_seconds: 0,
        worked_seconds: 12600,
        late_count: 0,
        review_flag_count: 0,
        refused_clock_in_count: 0,
        refused_clock_ins_truncated: false,
      },
    }),
  }));

  await page.route('**/api/v1/admin/timekeeping_team/staff_assisted_break_ends', async (route) => {
    endPayload = route.request().postDataJSON() as Record<string, unknown>;
    workingState = workingState.map((row) => (
      row.shift_id === '502' ? { ...row, status: 'working', on_break_since: null, break_type: null } : row
    ));
    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      body: JSON.stringify({
        action: 'staff_assisted_break_end',
        action_key: endPayload.action_key,
        saved: true,
        employee_id: 77,
        reason: endPayload.reason,
        actor_name: 'Rosa Admin',
        break: {
          id: '702',
          break_type: 'unpaid_meal',
          status: 'completed',
          started_at: '2026-12-17T09:30:00+10:00',
          ended_at: '2026-12-17T10:05:00+10:00',
          duration_seconds: 2100,
          fully_relieved: true,
          paid: false,
          qualifying_unpaid_meal: true,
        },
        shift: { id: '502', status: 'working', clocked_in_at: '2026-12-17T08:00:00+10:00', clocked_out_at: null, worked_seconds: null },
      }),
    });
  });

  await page.setViewportSize({ width: 1280, height: 800 });
  await page.goto('/companies/1/timekeeping-team');
  const startBtn = page.getByRole('button', { name: 'Start break' });
  const endBtn = page.getByRole('button', { name: 'End break' });
  await expect(startBtn).toBeVisible();
  await expect(endBtn).toBeVisible();

  const startBox = await startBtn.boundingBox();
  const endBox = await endBtn.boundingBox();
  expect(startBox?.height ?? 0).toBeGreaterThanOrEqual(44);
  expect(endBox?.height ?? 0).toBeGreaterThanOrEqual(44);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  await page.screenshot({ path: testInfo.outputPath('team-live-breaks-1280.png'), fullPage: true });

  await page.setViewportSize({ width: 390, height: 844 });
  await expect(startBtn).toBeVisible();
  await expect(endBtn).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  await page.screenshot({ path: testInfo.outputPath('team-live-breaks-390.png'), fullPage: true });

  await endBtn.click();
  const dialog = page.getByRole('dialog');
  await expect(dialog.getByTestId('lunch-relief-prompt')).toBeVisible();
  const reliefCheckbox = dialog.getByRole('checkbox', { name: /Fully relieved of all duty/i });
  await expect(reliefCheckbox).not.toBeChecked();
  await reliefCheckbox.check();
  await dialog.getByLabel('Reason').fill('Returned from uninterrupted lunch');
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  await page.screenshot({ path: testInfo.outputPath('team-end-lunch-modal-390.png'), fullPage: true });

  await dialog.getByRole('button', { name: 'End break' }).click();
  await expect(page.getByText(/Ended lunch break for Cora Lim/)).toBeVisible();
  expect(endPayload).toMatchObject({
    employee_id: 77,
    shift_id: '502',
    fully_relieved: true,
    reason: 'Returned from uninterrupted lunch',
  });
});

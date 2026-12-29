import { useState, type ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { Activity } from '@/pages/Activity';
import { ChecksPanel } from '@/components/payroll/ChecksPanel';
import { PayrollLiabilityPanel } from '@/components/payroll/PayrollLiabilityPanel';
import { NonEmployeeChecksPanel } from '@/components/checks/NonEmployeeChecksPanel';
import { CheckRegister } from '@/components/checks/CheckRegister';
import { ReplaceCheckModal } from '@/components/payroll/ReplaceCheckModal';
import type { PayPeriod, PayrollItem } from '@/types';

// Lost check against made-up records: one payday's paychecks in every state,
// the check register, and Replace check. window.__lostCheckCalls lists the
// writes sent. Nothing here is a real person, company or bank.

let root: Root | null = null;

export type LostCheckScene = 'paychecks' | 'paychecks-empty' | 'register' | 'register-empty' | 'replace' | 'liability-ledger' | 'other-payments' | 'activity';

declare global { interface Window { __lostCheckCalls?: Array<{ method: string; url: string; body: unknown }>; __releaseChecksReload?: () => void } }

const check = {
  pay_period_id: 8, employee_id: 1, department_name: 'Kitchen', check_print_count: 0, check_printed_at: null,
  check_prepared_at: '2026-12-30T08:00:00Z', voided: false, voided_at: null, void_reason: null, reprint_of_check_number: null,
  gross_pay: 1200, events: [], payroll_included: true,
};
const checks = [
  { ...check, id: 41, employee_name: 'Avery Sample', check_number: '8101', net_pay: 960.25, check_status: 'delivered', reconciliation_status: 'issued',
    events: [{ id: 1, event_type: 'delivered', check_number: '8101', user_name: 'Payroll Staff', created_at: '2026-12-31T01:00:00Z', reason: null }] },
  { ...check, id: 42, employee_name: 'Blake Example', check_number: '8102', net_pay: 812.4, check_status: 'unprinted', reconciliation_status: 'unprepared', check_exposure_recorded: true },
  { ...check, id: 43, employee_name: 'Casey Demo', check_number: '8103', net_pay: 640, check_status: 'unprinted', reconciliation_status: 'unprepared', check_prepared_at: null },
  { ...check, id: 44, employee_name: 'Drew Placeholder', check_number: '8104', net_pay: 702.1, check_status: 'voided', reconciliation_status: 'voided', voided: true, void_reason: 'Printed on the wrong stock' },
];

const registerRow = {
  source_type: 'payroll_item', source_id: 41, pay_period_id: 8, check_number: '8101', previous_check_numbers: [], payee: 'Avery Sample',
  amount: '960.25', register_date: '2026-12-31', status: 'issued', reconciliation_status: 'outstanding', issue_state: 'issued',
  issue_state_on: '2026-12-31', issued_on: '2026-12-31', issued_by: 'Payroll Staff', issuance_method: 'hand_delivery', issuance_reference: null,
  latest_reconciliation_event: null,
};
const registerRows = [
  registerRow,
  { ...registerRow, source_id: 42, check_number: '8102', payee: 'Blake Example', amount: '812.40', status: 'prepared', reconciliation_status: 'outstanding', issue_state: 'printed', issued_on: null, issued_by: null },
  { ...registerRow, source_type: 'non_employee_check', source_id: 7, pay_period_id: null, check_type: 'grt', check_number: '5101', payee: 'Treasurer of Guam', amount: '1210.00' },
  { ...registerRow, source_id: 44, check_number: '8104', payee: 'Drew Placeholder', amount: '702.10', status: 'voided', reconciliation_status: 'not_reconcilable', issue_state: 'printed' },
];

const activity = {
  deploy_readiness: null,
  online_now: {
    counts: { last_5m: 1, last_15m: 1, last_60m: 1, staff_15m: 1, client_15m: 0 },
    users: [{ id: 1, name: 'Payroll Staff Demo', role: 'accountant', role_group: 'staff', is_current_user: false,
      organization_name: 'Harbor Finch Demo', company_id: 7, company_name: 'Harbor Finch Demo',
      area: 'checks_payments', area_label: 'Payments & check register', pay_period_id: null,
      last_active_at: '2026-12-31T02:00:00Z', seconds_ago: 120 }],
  },
  work_in_progress: { pay_runs: [], pending_reviews: [], background_jobs: null, mid_flight_tasks: [],
    counts: { open_pay_runs: 0, in_flight_pay_runs: 0, pending_reviews: 0, active_check_prints: 0, mid_flight_tasks: 0 } },
  analytics: { days: 30, daily_active_users: [], top_areas: [], summary: { unique_staff: 1, unique_clients: 0, avg_daily_active: 1, peak_day: null } },
  meta: { scope: 'organization', organization_name: 'Harbor Finch Demo', generated_at: '2026-12-31T02:02:00Z',
    guam_time: '12:02 PM ChST', windows_minutes: [5, 15, 60], analytics_days: 30 },
};

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
}

// slowReload: after a new check number, the list reload waits for
// window.__releaseChecksReload() and then answers with check #8150 on Avery's row.
function installFetch(empty: boolean, slowReload = false): void {
  const calls: NonNullable<Window['__lostCheckCalls']> = [];
  window.__lostCheckCalls = calls;
  let reissued = false;
  let release: () => void = () => undefined;
  const released = new Promise<void>((resolve) => { release = resolve; });
  window.__releaseChecksReload = () => release();
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    const method = (init?.method || 'GET').toUpperCase();
    if (method !== 'GET') calls.push({ method, url, body: init?.body ? JSON.parse(String(init.body)) : null });
    if (url.includes('/payroll_items/41/reprint')) reissued = true;
    if (url.includes('/payroll_items/41/reprint')) return json({ original_check_number: '8101', replacement_check_number: '8150', reprint: { ...checks[0], check_number: '8150', reprint_of_check_number: '8101', check_status: 'unprinted' } }, 201);
    if (url.includes('/pay_periods/8/checks')) {
      const list = empty ? [] : slowReload && reissued ? checks.map((item) => item.id === 41 ? { ...item, check_number: '8150', check_status: 'unprinted' } : item) : checks;
      if (slowReload && reissued) await released;
      return json({ checks: list, direct_deposit_items: [], earnings_statement_items: [],
        meta: { total: list.length, unprinted: 1, prepared: 1, printed: 0, delivered: 1, voided: 1, direct_deposit_count: 0, check_stock_type: 'bottom_check' } });
    }
    if (url.includes('/non_employee_checks/next_check_number')) return json({ suggested_check_number: '5102', next_check_number: 5102 });
    if (url.includes('/non_employee_checks')) return json({ non_employee_checks: [{
      id: 7, pay_period_id: 8, company_id: 7, payable_to: 'Saltwind Supplies Demo', amount: 125, check_number: '5101',
      check_type: 'vendor', payment_method: 'check', payment_period_type: 'pay_period', check_status: 'paid', list_status: 'cleared',
      paid_at: '2026-12-31T02:00:00Z', printed_at: '2026-12-30T08:00:00Z', print_count: 1, voided: false, line_items: [],
      created_at: '2026-12-20T00:00:00Z', updated_at: '2026-12-31T02:00:00Z', version: 'v1',
    }] });
    if (url.includes('/admin/activity')) return json(activity);
    if (url.includes('/check_register')) {
      const rows = empty ? [] : registerRows;
      const zero = { count: 0, amount: '0.0' };
      return json({ check_register: { from: '2026-01-01', to: '2026-12-31', rows,
        summary: { count: rows.length, amount: '3482.75', active_amount: '2982.65', voided_count: empty ? 0 : 1, reconciled_count: 0, outstanding_count: empty ? 0 : 3, action_required_count: 0,
          by_status: { unprepared: zero, prepared: zero, issued: zero, cleared: zero, replacement_required: zero, voided: zero, not_reconcilable: zero } },
        pagination: { page: 1, per_page: 25, total_count: rows.length, total_pages: 1, next_page: null } } });
    }
    return json({ error: `No harness answer for ${url}` }, 404);
  };
}

// eslint-disable-next-line react-refresh/only-export-components
function Where(): ReactNode {
  const location = useLocation();
  return <p data-testid="harness-location" className="sr-only">{location.pathname}{location.search}</p>;
}

const payPeriod = { id: 8, company_id: 7, status: 'committed', start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', period_description: 'Dec 14 – 27, 2026' } as PayPeriod;

// eslint-disable-next-line react-refresh/only-export-components
function ReplaceScene(): ReactNode {
  const [open, setOpen] = useState(true);
  const item = { id: 41, employee_id: 1, employee_name: 'Avery Sample', employment_type: 'hourly', pay_rate: 15, hours_worked: 80,
    overtime_hours: 0, gross_pay: 1200, net_pay: 960.25, check_number: '8101' } as PayrollItem;
  return <ReplaceCheckModal open={open} onOpenChange={setOpen} payPeriod={payPeriod} payrollItem={item} onReplaced={() => undefined} />;
}

// eslint-disable-next-line react-refresh/only-export-components
function Scene({ scene, linked }: { scene: LostCheckScene; linked: boolean }): ReactNode {
  const [printOpened, setPrintOpened] = useState(0);
  if (scene === 'register' || scene === 'register-empty') return <CheckRegister companyId={7} />;
  if (scene === 'replace') return <ReplaceScene />;
  if (scene === 'activity') return <Activity />;
  if (scene === 'other-payments') return <NonEmployeeChecksPanel companyId={7} payPeriodId={8} payPeriodStatus="committed" />;
  if (scene === 'liability-ledger') return <PayrollLiabilityPanel loading={false} error={null} reconciliation={{
    status: 'posted', pay_period_id: 8, company_id: 7, liability_date: '2026-12-31',
    payment_tracking_status: 'tracked_in_liability_center', historical_backfill_required: false,
    net_liability: 125, totals_by_category: { guam_income_tax_withheld: 125 },
    totals_by_authority: { 'Treasurer of Guam': 125 }, unclassified_components: [], postings: [],
  }} />;
  return (
    <div className="space-y-2">
      {printOpened > 0 && <p role="status">Print checks opened</p>}
      <ChecksPanel payPeriod={payPeriod} onPrintChecks={() => setPrintOpened((count) => count + 1)} linkedCheckId={linked ? 41 : null} openLost={linked} />
    </div>
  );
}

export function mountLostCheckHarness(scene: LostCheckScene, { linked = false, slowReload = false }: { linked?: boolean; slowReload?: boolean } = {}): void {
  installFetch(scene.endsWith('-empty'), slowReload);
  // Only the scene shows: the page behind it is the public site.
  const app = document.getElementById('root');
  if (app) app.style.display = 'none';
  let container = document.querySelector<HTMLDivElement>('[data-testid="lost-check-harness-root"]');
  if (!container) {
    container = document.createElement('div');
    container.dataset.testid = 'lost-check-harness-root';
    container.className = 'min-h-screen bg-neutral-50 p-4 sm:p-6';
    document.body.appendChild(container);
  }
  root ||= createRoot(container);
  root.render(
    <MemoryRouter initialEntries={['/checks-payments?tab=register']}>
      <FeedbackProvider>
        <Routes><Route path="*" element={<><Scene scene={scene} linked={linked} /><Where /></>} /></Routes>
      </FeedbackProvider>
    </MemoryRouter>,
  );
}

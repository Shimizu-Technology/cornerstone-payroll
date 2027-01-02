// @vitest-environment jsdom

import { act, cleanup, fireEvent, render as rtlRender, type RenderOptions, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useEffect, useLayoutEffect, useState, type ComponentProps, type ReactNode, type ReactElement } from 'react';
import { Link, createMemoryRouter, RouterProvider, MemoryRouter, Route, Routes, useLocation, useNavigate, useParams } from 'react-router';
import { afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import type { AirePayrollCalendarState, Employee, PayPeriod, PayrollItem, TimeTrackingExclusionCounts } from '@/types';
import { PayPeriodDetail as PayPeriodDetailPage } from './PayPeriodDetail';
import { PayRunSteps } from './pay-periods/pay-run/PayRunWorkflowSteps';
import { usePayRunController } from './pay-periods/pay-run/usePayRunController';
import { payrollFinalRecordFixture, voidedFinalRecordFixture } from '@/components/payroll/PayrollFinalRecordPanel.fixtures';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

// Exercise moved controls through the same tab seam used by the workspace.
// Tabs mount on first open, so open each once before starting on Payroll;
// these refresh tests watch panels on every tab.
function PayPeriodDetail(props: ComponentProps<typeof PayPeriodDetailPage>) {
  const [tab, setTab] = useState<'work' | 'checks' | 'reports' | 'activity'>('work');
  const [unopened, setUnopened] = useState<Array<'checks' | 'reports' | 'activity'>>(['checks', 'reports', 'activity']);
  useLayoutEffect(() => { if (unopened.length) setUnopened(unopened.slice(1)); }, [unopened]);
  return <PayPeriodDetailPage {...props} activeTab={unopened[0] ?? tab} navigation={<nav aria-label="Test payroll tabs">{(['work', 'checks', 'reports', 'activity'] as const).map(id => <button key={id} onClick={() => setTab(id)}>Tab {id}</button>)}</nav>} />;
}

function payRunButton(name: string | RegExp): HTMLElement {
  const buttons = screen.getAllByRole('button', { name, hidden: true });
  const button = buttons.find(element => element.closest('details[id^="payroll-"]')) || buttons[0];
  const panel = button.closest('section[hidden][aria-label]');
  const tab = ({ 'Paychecks workspace': 'checks', 'Reports workspace': 'reports', 'Activity workspace': 'activity', 'Payroll workspace': 'work' } as Record<string, string>)[panel?.getAttribute('aria-label') || ''];
  if (tab) fireEvent.click(screen.getByRole('button', { name: `Tab ${tab}` }));
  const disclosure = button.closest('details');
  if (disclosure && !disclosure.open) fireEvent.click(disclosure.querySelector('summary')!);
  return button;
}

async function findPayRunButton(name: string): Promise<HTMLElement> {
  await screen.findAllByRole('button', { name, hidden: true });
  return payRunButton(name);
}

const apiMocks = vi.hoisted(() => ({
  submissionGet: vi.fn(),
  appliedPeriod: vi.fn(),
  get: vi.fn(),
  nonEmployeeChecksList: vi.fn(),
  delete: vi.fn(),
  clientReview: vi.fn(),
  recordClientApproval: vi.fn(),
  liabilities: vi.fn(),
  payrollFieldInputs: vi.fn(),
  employeesList: vi.fn(),
  runPayroll: vi.fn(),
  commit: vi.fn(),
  sourceFreshness: vi.fn().mockResolvedValue({ source_freshness: { applies: false, state: 'not_applicable' } }),
  unapprove: vi.fn(),
  restoreEmployee: vi.fn(),
  refreshSetup: vi.fn(),
  comparison: vi.fn(),
  payrollFinalRecord: vi.fn(),
  saveWorksheetDraft: vi.fn(),
  discardWorksheetDraft: vi.fn(),
}));

const componentMocks = vi.hoisted(() => ({
  timeTrackingImport: vi.fn(),
  calendarRefreshCompleted: vi.fn(),
  correctionCallback: vi.fn(),
  paymentMethodSaved: vi.fn(),
  finalRecordEnabled: false,
}));

vi.mock('@/services/payroll-approval-api', () => ({ sendPayrollApprovalRequest: apiMocks.recordClientApproval }));

// Signed-in authority and the active client, left empty unless a test sets them.
const sessionMocks = vi.hoisted(() => ({
  auth: null as null | { hasCapability: (capability: string) => boolean },
  activeCompany: null as null | Record<string, unknown>,
}));
vi.mock('@/contexts/AuthContext', async importOriginal => ({
  ...await importOriginal<typeof import('@/contexts/AuthContext')>(),
  useOptionalAuth: () => sessionMocks.auth,
}));
vi.mock('@/contexts/CompanyContext', async importOriginal => {
  const actual = await importOriginal<typeof import('@/contexts/CompanyContext')>();
  return { ...actual, useCompany: () => ({ ...actual.useCompany(), ...(sessionMocks.activeCompany ? { activeCompany: sessionMocks.activeCompany } : {}) }) };
});
vi.mock('./pay-periods/pay-run/PayRunSourceFreshness', async importOriginal => {
  const { PayRunSourceFreshness: TimeCheck } = await importOriginal<typeof import('./pay-periods/pay-run/PayRunSourceFreshness')>();
  return {
    PayRunSourceFreshness: (props: ComponentProps<typeof TimeCheck>) => {
      if (props.payPeriod.status === 'approved') return <TimeCheck {...props} />;
      const { placement, canApprovePlan, refreshKey, onChanged } = props;
      return <div data-testid={`source-freshness-${placement}`} data-can-approve={String(canApprovePlan)} data-refresh-key={refreshKey}>
        <button type="button" onClick={onChanged}>Record plan from {placement}</button>
      </div>;
    },
  };
});

vi.mock('@/services/api', () => ({
  default: { delete: apiMocks.delete },
  ApiError: class ApiError extends Error {},
  payPeriodsApi: {
    get: apiMocks.get,
    clientReview: apiMocks.clientReview,
    liabilities: apiMocks.liabilities,
    payrollFieldInputs: apiMocks.payrollFieldInputs,
    runPayroll: apiMocks.runPayroll,
    commit: apiMocks.commit,
    sourceFreshness: apiMocks.sourceFreshness,
    unapprove: apiMocks.unapprove,
    restoreEmployee: apiMocks.restoreEmployee,
    refreshSetup: apiMocks.refreshSetup,
    comparison: apiMocks.comparison,
    saveWorksheetDraft: apiMocks.saveWorksheetDraft,
    discardWorksheetDraft: apiMocks.discardWorksheetDraft,
  },
  employeesApi: { list: apiMocks.employeesList },
  nonEmployeeChecksApi: { list: (...args: unknown[]) => apiMocks.nonEmployeeChecksList(...args) ?? Promise.resolve({ non_employee_checks: [] }) },
  payrollItemsApi: {},
  reportsApi: { payrollFinalRecord: apiMocks.payrollFinalRecord },
}));

// The close-out checklist loads its own items and has its own tests.
vi.mock('@/components/payroll/PayRunCloseoutChecklist', () => ({ PayRunCloseoutChecklist: () => null }));
// The client's files load only when staff open them; this page's refresh doesn't need them.
vi.mock('@/services/payrollSubmissions', () => ({ adminPayrollSubmissionsApi: { get: apiMocks.submissionGet } }));
// Stands in for the client's files review: "Apply" returns the imported run.
vi.mock('@/components/payroll-submissions/PortalImportAction', () => ({
  PortalImportAction: ({ onApplied }: { onApplied: (period?: unknown) => void }) => <button type="button" onClick={() => onApplied(apiMocks.appliedPeriod())}>Apply client files</button>,
}));
vi.mock('@/components/payroll/ChecksPanel', () => ({
  ChecksPanel: ({ refreshToken, payPeriod, onChecksChanged }: { refreshToken?: number; payPeriod: PayPeriod; onChecksChanged?: () => Promise<void> }) => (
    <><div data-testid="processing-check-list-refresh-token">{refreshToken}</div>
      <div data-testid="saved-instrument-state">{payPeriod.payroll_items?.[0]?.voided ? 'Voided' : 'Assigned'}</div>
      {componentMocks.finalRecordEnabled && <button onClick={() => void onChecksChanged?.()}>Saved employee check changed</button>}</>
  ),
}));
vi.mock('@/components/payroll/PaymentMethodDialog', () => ({
  PaymentMethodDialog: ({ onSaved }: { onSaved: () => Promise<void> }) => { componentMocks.paymentMethodSaved(onSaved); return null; },
}));
vi.mock('@/components/checks/NonEmployeeChecksPanel', () => ({
  NonEmployeeChecksPanel: ({ onChecksLoaded, onChecksChanged }: { onChecksLoaded?: (checks: []) => void; onChecksChanged?: () => void }) => {
    // Like the real panel, report the initial load once it finishes.
    useEffect(() => { if (componentMocks.finalRecordEnabled) onChecksLoaded?.([]); }, []); // eslint-disable-line react-hooks/exhaustive-deps
    return componentMocks.finalRecordEnabled
      ? <><button onClick={() => onChecksLoaded?.([])}>Saved liability check changed</button>
        <button onClick={onChecksChanged}>Liability saved without a list reload</button></> : null;
  },
}));
vi.mock('@/components/reports/ReportsDownloadPanel', () => ({ ReportsDownloadPanel: () => null }));
vi.mock('@/components/payroll/PayrollFinalRecordPanel', async importOriginal => {
  const actual = await importOriginal<typeof import('@/components/payroll/PayrollFinalRecordPanel')>();
  return { PayrollFinalRecordPanel: (props: ComponentProps<typeof actual.PayrollFinalRecordPanel>) => componentMocks.finalRecordEnabled
    ? <actual.PayrollFinalRecordPanel {...props} /> : null };
});
vi.mock('@/components/payroll/TimeTrackingImportModal', () => ({
  TimeTrackingImportModal: (props: { open: boolean; autoPreview?: boolean; initialSourceId?: number; onImportComplete?: () => Promise<boolean>; onCorrectionRecorded?: () => void }) => {
    componentMocks.timeTrackingImport(props);
    return props.open ? (
      <div
        data-testid="time-tracking-import-modal"
        data-auto-preview={String(Boolean(props.autoPreview))}
        data-source-id={props.initialSourceId ?? ''}
      ><button onClick={props.onImportComplete}>Complete explicit time import</button><button onClick={props.onCorrectionRecorded}>Record accounting correction</button></div>
    ) : null;
  },
}));
vi.mock('@/components/payroll/AirePayrollRecordsDialog', () => ({ AirePayrollRecordsDialog: () => null }));
vi.mock('@/components/payroll/TimecardOcrPanel', () => ({
  TimecardOcrPanel: ({ onPayrollUpdated }: { onPayrollUpdated?: (item?: unknown) => void }) => (
    <button type="button" onClick={() => onPayrollUpdated?.({ id: 1, employee_id: 30, employee_name: 'Ana Sample', employment_type: 'hourly', pay_rate: 16, hours_worked: 5, overtime_hours: 0 })}>
      Apply timecard fixture
    </button>
  ),
}));
vi.mock('@/components/payroll/AirePaymentEvidenceHolds', () => ({
  AirePaymentEvidenceHolds: ({ refreshToken, onChanged }: { refreshToken: number; onChanged: () => void }) => (
    <button data-testid="source-holds-revision" data-revision={refreshToken} onClick={onChanged}>Change source hold</button>
  ),
}));
vi.mock('@/components/payroll/AireManualPaymentReconciliation', () => ({
  AireManualPaymentReconciliation: ({ refreshToken, onChanged }: { refreshToken: number; onChanged: () => void }) => (
    <button data-testid="source-reconciliation-revision" data-revision={refreshToken} onClick={onChanged}>Change source allocation</button>
  ),
}));
vi.mock('@/components/payroll/AirePayrollCockpit', () => ({
  AirePayrollCockpit: ({ sourceCoverageAction, onReviewFinalizedBatch, refreshToken, onSourceChanged, onRefresh }: { sourceCoverageAction?: ReactNode; onReviewFinalizedBatch?: () => void; refreshToken: number; onSourceChanged: () => void; onRefresh: () => Promise<boolean | void> }) => (
    <div data-testid="source-cockpit-revision" data-revision={refreshToken}>
      {sourceCoverageAction}
      <button type="button" onClick={onReviewFinalizedBatch}>Review verified time tracking batch</button>
      <button type="button" onClick={onSourceChanged}>Approve source time</button>
      <button type="button" onClick={() => { void onRefresh().then(componentMocks.calendarRefreshCompleted); }}>Refresh source calendar</button>
    </div>
  ),
}));
vi.mock('@/components/payroll/PayrollLiabilityPanel', () => ({
  PayrollLiabilityPanel: ({ reconciliation }: { reconciliation?: { status: string; postings: unknown[] } | null }) =>
    <div data-testid="saved-liability-state">{reconciliation?.status}:{reconciliation?.postings.length}</div>,
}));
vi.mock('@/components/payroll/CorrectionPanel', () => ({
  CorrectionPanel: ({ payPeriod, onPayPeriodChange }: { payPeriod: PayPeriod; onPayPeriodChange: (updated: PayPeriod) => void }) => {
    componentMocks.correctionCallback(onPayPeriodChange);
    return <button onClick={() => onPayPeriodChange({ ...payPeriod, correction_status: 'voided', payroll_items: undefined })}>Finish correction</button>;
  },
}));
vi.mock('@/components/checks/UnifiedCheckPrintDialog', () => ({ UnifiedCheckPrintDialog: () => null }));

const initialPayPeriod = {
  id: 12,
  company_id: 7,
  start_date: '2026-09-07',
  end_date: '2026-09-20',
  pay_date: '2026-09-24',
  status: 'committed',
  cycle: 'supplemental',
  run_purpose: 'regular',
  payroll_items: [],
  time_tracking: { active_source_types: [], linked_aire_records: [] },
} as unknown as PayPeriod;

it.each<{ scenario: string; counts: TimeTrackingExclusionCounts; action?: string; information?: string }>([
  { scenario: 'denied only', counts: { not_paid_by_decision: 2 }, information: '2 denied entries, not paid' },
  { scenario: 'actionable and denied', counts: { needs_action: 1, not_paid_by_decision: 1 },
    action: '1 time entry needs action', information: '1 denied entry, not paid' },
  { scenario: 'after cutoff', counts: { next_payroll: 1 }, information: '1 entry moves to the next payroll' },
  { scenario: 'payment evidence pending', counts: { payment_evidence_pending: 1 }, information: '1 entry awaits payment evidence' },
  { scenario: 'zero hours', counts: { needs_action: 0, not_paid_by_decision: 0, next_payroll: 0 } },
])('shows the correct header for $scenario', async ({ counts, action, information }) => {
  const by_category = Object.fromEntries(Object.entries(counts).map(([category, count]) => [category, { entry_count: count, total_hours: count }]));
  const period = {
    ...initialPayPeriod, status: 'approved',
    time_tracking: { active_source_types: [], linked_aire_records: [], linked_source_records: [{
      payable_line_status: { held: { entry_count: 3, total_hours: 2, by_category, actionable_entry_count: counts.needs_action ?? 0 } },
    }] },
  } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  const header = within(await screen.findByRole('banner', { name: 'Pay run identity' }));
  const attention = within(header.getByLabelText('Payroll status and attention'));
  if (action) expect(attention.getByRole('link', { name: action }).getAttribute('href')).toContain('#time-tracking-sync');
  else expect(attention.queryByRole('link', { name: /time entr.*action/ })).toBeNull();
  if (information) {
    const text = header.getByText(information);
    expect(text.closest('a')).toBeNull();
    expect(attention.queryByText(information)).toBeNull();
  } else {
    expect(header.queryByText(/denied entr|next payroll|payment evidence/)).toBeNull();
  }
  expect(header.queryByText(/held entr/)).toBeNull();
});

const sourceCalendar: AirePayrollCalendarState = {
  enabled: true, source_id: 12, source_name: 'Synthetic time tracking', eligible: true,
  external_pay_period_id: 'source-period-12', cutoff_state: 'batch_verified',
  needs_revision: false, can_publish: false, can_retry: false,
  finalized_batch: { event_id: 'event-12', verification_status: 'verified', verification_attempts: 1,
    occurred_at: '2026-09-22T07:00:00Z', payroll_batch_id: 'batch-12', payroll_batch_checksum: 'checksum-12' },
};

function RoutedFeedbackPayRun({ period }: { period: PayPeriod }): ReactElement {
  const { tab } = useParams();
  const location = useLocation();
  return <><output aria-label="Current payroll path">{location.pathname}</output>
    <PayPeriodDetailPage initialPayPeriod={period} activeTab={tab as 'work' | 'checks' | 'reports' | 'activity'}
      navigation={<nav aria-label="Feedback test tabs">{(['work', 'checks', 'reports', 'activity'] as const).map(id => <Link key={id} to={`/companies/7/pay-runs/12/${id}`}>Go to {id}</Link>)}</nav>} />
  </>;
}

function mockCommittedRunReads(): void {
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
}

it('lets only an admin on the writable active client approve a late-correction plan, and refreshes both time checks together', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const user = userEvent.setup();
  sessionMocks.auth = { hasCapability: capability => capability === 'approve_late_time_correction' };
  sessionMocks.activeCompany = { id: 7, name: 'Native Client', workspace_can_write: true };
  try {
    const period = { ...initialPayPeriod, cycle: 'regular' } as PayPeriod;
    render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
    const work = await screen.findByTestId('source-freshness-work');
    expect(work.dataset.canApprove).toBe('true');
    expect(work.dataset.refreshKey).toBe('0');

    await user.click(screen.getByRole('link', { name: 'Go to checks' }));
    const release = await screen.findByTestId('source-freshness-release');
    expect(release.dataset.canApprove).toBe('true');
    expect(release.dataset.refreshKey).toBe('1');

    const checks = await screen.findByTestId('processing-check-list-refresh-token');
    const previousToken = checks.textContent;
    await user.click(within(release).getByRole('button', { name: 'Record plan from release' }));
    await waitFor(() => expect(screen.getByTestId('source-freshness-work').dataset.refreshKey).toBe('2'));
    expect(screen.getByTestId('source-freshness-release').dataset.refreshKey).toBe('2');
    expect(checks.textContent).not.toBe(previousToken);

    cleanup();
    sessionMocks.auth = { hasCapability: capability => capability === 'payroll_operations' };
    render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
    expect((await screen.findByTestId('source-freshness-work')).dataset.canApprove).toBe('false');
  } finally {
    sessionMocks.auth = null;
    sessionMocks.activeCompany = null;
  }
});

it('mounts Checks, Reports and Activity only when first opened and keeps them after leaving', async (): Promise<void> => {
  vi.clearAllMocks();
  const user = userEvent.setup();
  mockCommittedRunReads();
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={initialPayPeriod} />} /></Routes></MemoryRouter>);
  await screen.findByRole('banner', { name: 'Pay run identity' });
  expect(screen.queryByTestId('processing-check-list-refresh-token')).toBeNull();
  await screen.findByRole('region', { name: 'Payroll workspace' });
  expect(document.querySelector('section[aria-label="Reports workspace"]')?.childElementCount).toBe(0);
  expect(document.querySelector('section[aria-label="Activity workspace"]')?.textContent).toBe('');

  await user.click(screen.getByRole('link', { name: 'Go to checks' }));
  expect(await screen.findByTestId('processing-check-list-refresh-token')).toBeTruthy();
  await user.click(screen.getByRole('link', { name: 'Go to work' }));
  expect(screen.getByTestId('processing-check-list-refresh-token').closest('section')?.hidden).toBe(true);
});

it('checks a committed run for a Guam income tax deposit override without opening Checks', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  apiMocks.nonEmployeeChecksList.mockResolvedValue({ non_employee_checks: [{ id: 5, check_type: 'tax_deposit', auto_generated_type: 'fit_deposit', amount: '25.00', voided: false }] });
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0, gross_pay: 64, net_pay: 44, withholding_tax: 20 };
  const period = { ...initialPayPeriod, payroll_items: [item] } as unknown as PayPeriod;
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  expect(await screen.findByText('Guam income tax deposit overridden')).toBeTruthy();
  expect(apiMocks.nonEmployeeChecksList).toHaveBeenCalledTimes(1);
  expect(apiMocks.nonEmployeeChecksList).toHaveBeenCalledWith({ pay_period_id: period.id });
  expect(screen.queryByTestId('processing-check-list-refresh-token')).toBeNull();
});

it('rechecks the Guam income tax deposit override after a void while Checks was never opened', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const overridden = { id: 5, check_type: 'tax_deposit', auto_generated_type: 'fit_deposit', amount: '25.00', voided: false };
  apiMocks.nonEmployeeChecksList.mockResolvedValueOnce({ non_employee_checks: [overridden] })
    .mockResolvedValue({ non_employee_checks: [{ ...overridden, voided: true }] });
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0, gross_pay: 64, net_pay: 44, withholding_tax: 20 };
  const period = { ...initialPayPeriod, payroll_items: [item] } as unknown as PayPeriod;
  const voided = { ...period, correction_status: 'voided' } as unknown as PayPeriod;
  const view = (refreshToken: number) => (
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={
        <PayPeriodDetailPage initialPayPeriod={period} activeTab="work" refreshToken={refreshToken} />
      } /></Routes>
    </MemoryRouter>
  );
  apiMocks.get.mockResolvedValue({ pay_period: voided });
  const { rerender } = render(view(0));
  expect(await screen.findByText('Guam income tax deposit overridden')).toBeTruthy();

  // The void from Activity reloads the run and bumps the check refresh token.
  rerender(view(1));
  await waitFor(() => expect(apiMocks.nonEmployeeChecksList).toHaveBeenCalledTimes(2));
  await waitFor(() => expect(screen.queryByText('Guam income tax deposit overridden')).toBeNull());
  expect(screen.queryByTestId('processing-check-list-refresh-token')).toBeNull();
});

it('leaves the non-employee check list to the Checks tab when the run opens there', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/checks']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={initialPayPeriod} />} /></Routes></MemoryRouter>);
  expect(await screen.findByTestId('processing-check-list-refresh-token')).toBeTruthy();
  expect(apiMocks.nonEmployeeChecksList).not.toHaveBeenCalled();
});

it.each(['reports', 'checks', 'activity'] as const)('retains %s navigation after a successful calculation', async (tab): Promise<void> => {
  vi.clearAllMocks();
  const user = userEvent.setup();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 16, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0, gross_pay: 64, net_pay: 60 };
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'adjustment', payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  await user.click(payRunButton('Calculate Payroll'));
  const toast = await screen.findByText('Payroll calculated for 1 employee. Review the results before approval.');
  // A success confirms as a polite toast and leaves focus where the user is.
  expect(toast.closest('[data-feedback-portal]')).toBeTruthy();
  expect(document.getElementById('payroll-feedback')).toBeNull();
  await user.click(screen.getByRole('link', { name: `Go to ${tab}` }));
  expect(screen.getByLabelText('Current payroll path').textContent).toBe(`/companies/7/pay-runs/12/${tab}`);
});

it.each(['commit', 'rollback'] as const)('reports a new %s error from Reports where the user acted', async (action): Promise<void> => {
  vi.clearAllMocks();
  const user = userEvent.setup();
  const reason = 'Correct fixture approval';
  const period = { ...initialPayPeriod, status: 'approved' } as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  const apiAction = action === 'commit' ? apiMocks.commit : apiMocks.unapprove;
  apiAction.mockRejectedValue(new Error(`New ${action} rejected`));
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/reports']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  const processing = await screen.findByRole('region', { name: 'Payroll processing actions' });
  for (const attempt of [1, 2]) {
    if (attempt === 2) {
      await user.click(screen.getByRole('button', { name: action === 'commit' ? 'Keep reviewing' : 'Cancel' }));
      await user.click(screen.getByRole('link', { name: 'Go to reports' }));
      expect(screen.getByLabelText('Current payroll path').textContent).toBe('/companies/7/pay-runs/12/reports');
    }
    if (action === 'commit') {
      await user.click(within(processing).getByRole('button', { name: 'Commit' }));
      await user.click(await screen.findByRole('button', { name: 'Confirm commit' }));
    } else {
      await user.click(within(processing).getByLabelText('More payroll actions'));
      await user.click(within(processing).getByRole('button', { name: 'Roll back approval' }));
      const dialog = await screen.findByRole('dialog', { name: 'Take back approval?' });
      await user.type(within(dialog).getByRole('textbox'), reason);
      await user.click(within(dialog).getByRole('button', { name: 'Take back approval' }));
    }
    const feedback = await screen.findByText(`New ${action} rejected`);
    expect(apiAction).toHaveBeenCalledTimes(attempt);
    if (action === 'commit') {
      expect(apiAction).toHaveBeenLastCalledWith(12, { acknowledged_outstanding_file_request_ids: [], acknowledged_outstanding_file_request_states: [] });
      expect(feedback.closest('[role="dialog"]')).toBeTruthy();
      continue;
    }
    expect(apiAction).toHaveBeenLastCalledWith(12, reason);
    expect(feedback.closest('[role="dialog"]')).toBeTruthy();
    expect((screen.getByRole('textbox', { name: 'Reason (required)' }) as HTMLTextAreaElement).value).toBe(reason);
    expect(screen.getByLabelText('Current payroll path').textContent).toBe('/companies/7/pay-runs/12/reports');
  }
});

it('clears the employee search on commit, since it would also hide every check on Paychecks', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const user = userEvent.setup();
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0, gross_pay: 64, net_pay: 44, withholding_tax: 20, effective_payment_delivery_method: 'direct_deposit' };
  const period = { ...initialPayPeriod, status: 'approved', payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
    applies: true, state: 'fresh', commit_allowed: true, disposition_allowed: false, message: 'No time changed.',
  } });
  apiMocks.commit.mockImplementation(async () => {
    apiMocks.get.mockResolvedValue({ pay_period: { ...period, status: 'committed' } });
    return { pay_period: { ...period, status: 'committed' } };
  });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  const search = (await screen.findAllByRole('textbox', { name: 'Search employees' }))[0] as HTMLInputElement;
  await user.type(search, 'Nobody here');
  expect(search.value).toBe('Nobody here');
  const processing = screen.getByRole('region', { name: 'Payroll processing actions' });
  await user.click(within(processing).getByRole('button', { name: 'Commit' }));
  const confirm = await screen.findByRole('button', { name: 'Confirm commit' });
  await waitFor(() => expect(confirm).toHaveProperty('disabled', false));
  await user.click(confirm);
  await waitFor(() => expect(apiMocks.commit).toHaveBeenCalledTimes(1));
  await waitFor(() => expect(screen.queryAllByRole('button', { name: 'Commit', hidden: true })).toHaveLength(0));
  for (const box of screen.queryAllByRole('textbox', { name: 'Search employees', hidden: true })) expect((box as HTMLInputElement).value).toBe('');
});

it('keeps the hours sheet open while a full name is typed in its search, and still folds from the keyboard', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const user = userEvent.setup();
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0, gross_pay: 64, net_pay: 44, withholding_tax: 20, effective_payment_delivery_method: 'direct_deposit' };
  const period = { ...initialPayPeriod, status: 'calculated', payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  const sheet = await screen.findByRole('group', { name: 'Hours worksheet', hidden: true });
  const header = within(sheet).getAllByRole('button', { name: /Adjust Hours/, hidden: true })[0];
  const searchBox = () => within(sheet).queryByRole('textbox', { name: 'Search employees', hidden: true }) as HTMLInputElement | null;
  if (!searchBox()) fireEvent.click(header);
  await user.type(searchBox()!, 'Ana Cruz{Enter}');
  expect(searchBox()?.value).toBe('Ana Cruz');

  fireEvent.keyDown(header, { key: 'Enter' });
  expect(searchBox()).toBeNull();
  fireEvent.keyDown(header, { key: ' ' });
  expect(searchBox()?.value).toBe('Ana Cruz');
});

it('sends the change request it unapproves for, and reloads when the client took it back meanwhile', async (): Promise<void> => {
  vi.clearAllMocks();
  const user = userEvent.setup();
  const period = { ...initialPayPeriod, status: 'approved', client_payroll_approval_required: true, payroll_review: {
    id: 44, revision: 2, status: 'changes_requested', published_at: '2026-11-17T00:00:00Z', change_request_open: true,
    changes_requested_by_name: 'Pat Manager', change_request_note: 'Add hours', checksum_short: 'abc' } } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.unapprove.mockRejectedValue(Object.assign(new Error('Pat Manager took back this request, so the payroll is waiting for their approval again. Nothing was unapproved. Reload to see where it stands.'),
    { status: 409, data: { code: 'change_request_not_open' } }));
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  const button = (await screen.findAllByRole('button', { name: 'Unapprove to make changes' }))[0];
  const loads = apiMocks.get.mock.calls.length;
  await user.click(button);
  const dialog = await screen.findByRole('dialog', { name: 'Take back approval?' });
  const reasonField = within(dialog).getByRole('textbox') as HTMLTextAreaElement;
  expect(reasonField.value).toBe('Add hours');
  await user.clear(reasonField);
  await user.type(reasonField, 'Making the client change');
  await user.click(within(dialog).getByRole('button', { name: 'Take back approval' }));
  await waitFor(() => expect(apiMocks.unapprove).toHaveBeenLastCalledWith(12, 'Making the client change', 44));
  await waitFor(() => expect(apiMocks.get.mock.calls.length).toBeGreaterThan(loads));
  expect((await screen.findAllByText(/Pat Manager took back this request/)).length).toBeGreaterThan(0);
});

it('does not take back approval when the client review changed behind the window, and offers no stale reason', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const user = userEvent.setup();
  const review = { id: 44, revision: 2, status: 'changes_requested', published_at: '2026-11-17T00:00:00Z', change_request_open: true,
    changes_requested_by_name: 'Pat Manager', change_request_note: 'Please add six hours', checksum_short: 'abc' };
  const period = { ...initialPayPeriod, status: 'approved', client_payroll_approval_required: true, payroll_review: review } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  const view = (refreshToken: number): ReactElement => <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab"
    element={<PayPeriodDetailPage initialPayPeriod={period} activeTab="work" refreshToken={refreshToken} />} /></Routes></MemoryRouter>;
  const { rerender } = render(view(0));
  const processing = await screen.findByRole('region', { name: 'Payroll processing actions' });
  await user.click(within(processing).getByLabelText('More payroll actions'));
  await user.click(within(processing).getByRole('button', { name: 'Roll back approval' }));
  const dialog = await screen.findByRole('dialog', { name: 'Take back approval?' });
  // This isn't the answer to the client's request, so their note isn't the reason.
  const reasonField = within(dialog).getByRole('textbox') as HTMLTextAreaElement;
  expect(reasonField.value).toBe('');
  await user.type(reasonField, 'Correct the hours');

  const loads = apiMocks.get.mock.calls.length;
  apiMocks.get.mockResolvedValue({ pay_period: { ...period, payroll_review: { ...review, id: 45, status: 'approved', change_request_open: false } } });
  rerender(view(1));
  await waitFor(() => expect(apiMocks.get.mock.calls.length).toBeGreaterThan(loads));
  await waitFor(() => expect(screen.queryAllByRole('button', { name: 'Unapprove to make changes', hidden: true })).toHaveLength(0));
  await user.click(within(dialog).getByRole('button', { name: 'Take back approval' }));
  expect((await within(dialog).findByRole('alert')).textContent).toContain('review changed while this window was open');
  expect(reasonField.value).toBe('Correct the hours');

  apiMocks.get.mockResolvedValue({ pay_period: { ...period, status: 'committed' } });
  rerender(view(2));
  await waitFor(() => expect(screen.queryAllByRole('button', { name: 'Commit', hidden: true })).toHaveLength(0));
  await user.click(within(dialog).getByRole('button', { name: 'Take back approval' }));
  await waitFor(() => expect(within(dialog).getByRole('alert').textContent).toContain('This payroll changed while this window was open'));
  expect(apiMocks.unapprove).not.toHaveBeenCalled();
});

it('takes back approval when a refresh only spells out what an older answer left unsaid', async (): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const user = userEvent.setup();
  const review = { id: 44, revision: 2, status: 'pending', published_at: '2026-11-17T00:00:00Z', checksum_short: 'abc' };
  const period = { ...initialPayPeriod, status: 'approved', client_payroll_approval_required: true, payroll_review: review } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  apiMocks.unapprove.mockResolvedValue({ pay_period: { ...period, status: 'calculated' } });
  const view = (refreshToken: number): ReactElement => <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab"
    element={<PayPeriodDetailPage initialPayPeriod={period} activeTab="work" refreshToken={refreshToken} />} /></Routes></MemoryRouter>;
  const { rerender } = render(view(0));
  const processing = await screen.findByRole('region', { name: 'Payroll processing actions' });
  await user.click(within(processing).getByLabelText('More payroll actions'));
  await user.click(within(processing).getByRole('button', { name: 'Roll back approval' }));
  const dialog = await screen.findByRole('dialog', { name: 'Take back approval?' });
  await user.type(within(dialog).getByRole('textbox'), 'Correct the hours');
  const loads = apiMocks.get.mock.calls.length;
  apiMocks.get.mockResolvedValue({ pay_period: { ...period, payroll_review: { ...review, change_request_open: false } } });
  rerender(view(1));
  await waitFor(() => expect(apiMocks.get.mock.calls.length).toBeGreaterThan(loads));
  await act(async () => { await Promise.resolve(); });
  await user.click(within(dialog).getByRole('button', { name: 'Take back approval' }));
  await waitFor(() => expect(apiMocks.unapprove).toHaveBeenCalledWith(12, 'Correct the hours'));
});

it.each(['saved', 'refused'] as const)('ignores a late %s answer to taking back approval after opening another pay run', async (answer): Promise<void> => {
  vi.clearAllMocks();
  mockCommittedRunReads();
  const user = userEvent.setup();
  const period = { ...initialPayPeriod, status: 'approved' } as PayPeriod;
  apiMocks.get.mockImplementation((id: number) => Promise.resolve({ pay_period: { ...period, id } }));
  let finish: (() => void) | undefined;
  apiMocks.unapprove.mockImplementation(() => new Promise((resolve, reject) => {
    finish = () => answer === 'saved' ? resolve({ pay_period: { ...period, status: 'calculated' } })
      : reject(Object.assign(new Error('Late refusal'), { status: 409, data: { code: 'change_request_not_open' } }));
  }));
  function TwoRuns(): ReactElement {
    const navigate = useNavigate();
    return <><button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Other run</button><PayPeriodDetailPage activeTab="work" /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<TwoRuns />} /></Routes></MemoryRouter>);
  const openDialog = async (): Promise<HTMLElement> => {
    const processing = await screen.findByRole('region', { name: 'Payroll processing actions' });
    await user.click(within(processing).getByLabelText('More payroll actions'));
    await user.click(within(processing).getByRole('button', { name: 'Roll back approval' }));
    return screen.findByRole('dialog', { name: 'Take back approval?' });
  };
  const first = await openDialog();
  await user.type(within(first).getByRole('textbox'), 'Correct the hours');
  await user.click(within(first).getByRole('button', { name: 'Take back approval' }));
  await waitFor(() => expect(apiMocks.unapprove).toHaveBeenCalledTimes(1));

  fireEvent.click(screen.getByRole('button', { name: 'Other run', hidden: true }));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(13));
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  // The other pay run is free to use while the first answer is still on its way.
  const second = await openDialog();
  const loads = apiMocks.get.mock.calls.length;
  await act(async () => { finish?.(); });
  expect(second.isConnected).toBe(true);
  expect(apiMocks.get.mock.calls.length).toBe(loads);
  expect(screen.queryByText(/Payroll returned to Calculated|Late refusal/)).toBeNull();
  expect(screen.getAllByRole('button', { name: 'Commit', hidden: true }).length).toBeGreaterThan(0);
});

// PayPeriodDetail loads these pay-run tabs with React.lazy. Importing them once up front
// takes their cold transforms out of the tests' findBy/waitFor windows, so Suspense
// settles at once instead of racing them on a busy machine (same fix as PR #808). The
// explicit budget is for that cold load: Vitest's hook timeout is 10s.
beforeAll(async () => {
  await Promise.all([
    import('./pay-periods/pay-run/PayRunMetadata'),
    import('./pay-periods/pay-run/PayRunLiabilities'),
    import('./pay-periods/pay-run/PayRunLinkedCorrections'),
    import('./pay-periods/pay-run/PayRunChecks'),
    import('./pay-periods/pay-run/PayRunSupportingDetails'),
    import('./pay-periods/pay-run/PayRunNonEmployeeChecks'),
    import('./pay-periods/pay-run/PayRunCheckPrintDialog'),
    import('./pay-periods/pay-run/PayRunReports'),
    import('./pay-periods/pay-run/PayRunTimecardHistory'),
    import('./pay-periods/pay-run/PayRunCorrections'),
  ]);
}, 30_000);

afterEach(() => {
  localStorage.clear(); cleanup(); componentMocks.finalRecordEnabled = false;
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { applies: false, state: 'not_applicable' } });
});

it('lets an accountant explicitly include a fixed salary before calculating a fresh special run', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'salary',
    salary_type: 'annual', pay_rate: 52000, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const other = { ...employee, id: 31, first_name: 'Other' };
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'adjustment', includes_base_salary: true,
    includes_recurring_items: false, payroll_items: [] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee, other], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated', payroll_items: [{
    id: 1, employee_id: 30, employment_type: 'salary', gross_pay: 2000, net_pay: 1800,
  }] }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByText('Choose employees for this special run');
  expect(screen.queryByRole('region', { name: 'Payroll entry for Ana Cruz' })).toBeNull();
  const choice = screen.getAllByText('Ana Cruz').map((node) => node.closest('li')).find(Boolean)!;
  fireEvent.click(within(choice).getByRole('button', { name: 'Enter pay' }));
  expect(await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' })).toBeTruthy();
  expect(screen.queryByRole('region', { name: 'Payroll entry for Other Cruz' })).toBeNull();
  fireEvent.change(within(screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' })).getByLabelText('Bonus this payroll for Ana Cruz'), { target: { value: '25' } });
  fireEvent.click(payRunButton('Remove Ana Cruz from this run'));
  expect(screen.queryByRole('region', { name: 'Payroll entry for Ana Cruz' })).toBeNull();
  fireEvent.click(within(choice).getByRole('button', { name: 'Enter pay' }));
  expect((within(await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' })).getByLabelText('Bonus this payroll for Ana Cruz') as HTMLInputElement).value).toBe('0.00');
  fireEvent.click(payRunButton('Calculate with 1 added'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].employee_ids).toEqual([30]);
});

it.each([
  { recurring: false, expectedGross: '$64.00', editedGross: '$89.00', firstEmployee: 'Ana Cruz' },
  { recurring: true, expectedGross: '$214.00', editedGross: '$239.00', firstEmployee: 'Zed Cruz' },
])('previews and sorts draft gross with recurring setup $recurring while retaining explicit bonus', async ({ recurring, expectedGross, editedGross, firstEmployee }) => {
  vi.clearAllMocks();
  const employee = {
    id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly',
    pay_rate: 16, pay_frequency: 'semimonthly', status: 'active',
    default_custom_earnings: [{ label: 'Allowance', amount: 120 }],
    default_payroll_adjustments: [
      { label: 'Additional allowance', amount: 30, treatment: 'taxable_addition', active: true },
      { label: 'Inactive allowance', amount: 90, treatment: 'taxable_addition', active: false },
    ],
  } as unknown as Employee;
  const other = { ...employee, id: 31, first_name: 'Zed', pay_rate: 100, default_custom_earnings: [], default_payroll_adjustments: [] };
  const period = {
    ...initialPayPeriod, status: 'draft', run_purpose: 'adjustment', includes_recurring_items: recurring,
    payroll_items: [
      { id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0 },
      { id: 2, employee_id: 31, employment_type: 'hourly', pay_rate: 100, hours_worked: 1, overtime_hours: 0 },
    ],
  } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee, other], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  const row = screen.getAllByRole('link', { name: 'Ana Cruz' }).map(link => link.closest('tr')).find(Boolean)!;
  expect(within(row).getByText(expectedGross)).toBeTruthy();
  const sort = screen.getByRole('option', { name: 'Est. Gross Low-High' }).closest('select')!;
  fireEvent.change(sort, { target: { value: 'gross:asc' } });
  const table = row.closest('table')!;
  expect(within(table).getAllByRole('link')[0].textContent).toBe(firstEmployee);
  fireEvent.change(within(card).getByLabelText('Bonus this payroll for Ana Cruz'), { target: { value: '25' } });
  expect(within(row).getByText(editedGross)).toBeTruthy();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

async function renderTaxableFieldPreview(recurring: boolean) {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 16, pay_frequency: 'semimonthly', status: 'active' } as Employee;
  const period = { ...initialPayPeriod, status: 'draft', includes_recurring_items: recurring,
    payroll_items: [{ id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0 }] } as unknown as PayPeriod;
  const field = { id: 8, company_id: 7, name: 'Allowance', kind: 'addition', tax_treatment: 'taxable_addition', category: 'allowance', amount_type: 'fixed', default_amount: 75, active: true, show_in_payroll_grid: true, sort_order: 0 };
  const percentage = { ...field, id: 9, name: 'Percentage allowance', amount_type: 'percentage', default_amount: null, default_percentage: 10, sort_order: 1 };
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [field, percentage], assignments: [
    { employee_id: 30, payroll_field_definition_id: 8, amount_type: 'fixed', assigned_amount: null, default_amount: 75, suggested_amount: 75, editable: true, overridden: false },
    { employee_id: 30, payroll_field_definition_id: 9, amount_type: 'percentage', assigned_percentage: null, default_percentage: 10, editable: true, overridden: false },
  ] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  const input = await screen.findByLabelText('Allowance requested amount for Ana Cruz') as HTMLInputElement;
  const row = input.closest('tr')!;
  return { input, row };
}

it.each([
  { recurring: false, gross: '$64.00', withOverride: '$89.00', defaultInput: '' },
  { recurring: true, gross: '$145.40', withOverride: '$95.40', defaultInput: '75.00' },
])('previews fixed and percentage defaults with recurring setup $recurring and keeps explicit amounts', async ({ recurring, gross, withOverride, defaultInput }) => {
  const { input, row } = await renderTaxableFieldPreview(recurring);
  expect(input.value).toBe(defaultInput);
  expect(within(row).getByText(gross)).toBeTruthy();
  fireEvent.change(input, { target: { value: '25' } });
  expect(within(row).getByText(withOverride)).toBeTruthy();
  fireEvent.click(within(row).getByRole('button', { name: /Override/ }));
  expect(input.value).toBe(defaultInput);
  expect(within(row).getByText(gross)).toBeTruthy();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it('submits an explicit amount equal to the excluded employee default as a one-time override', async () => {
  const { input } = await renderTaxableFieldPreview(false);
  fireEvent.change(input, { target: { value: '25' } });
  fireEvent.change(input, { target: { value: '75' } });
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'override', amount: 75, replace_request: true });
});

it('can tab through untouched excluded fields and calculate without creating empty overrides', async () => {
  const user = userEvent.setup();
  const { input } = await renderTaxableFieldPreview(false);
  await user.click(input);
  await user.tab();
  await user.click(payRunButton('Calculate Payroll'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']).toEqual({ '8': { mode: 'default' }, '9': { mode: 'default' } });
});

it('keeps a cleared explicit request invalid until it is deliberately reset to excluded setup', async () => {
  const user = userEvent.setup();
  const { input, row } = await renderTaxableFieldPreview(false);
  await user.click(input);
  await user.type(input, '25');
  await user.clear(input);
  await user.tab();
  await user.click(payRunButton('Calculate Payroll'));
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  expect(input.getAttribute('aria-invalid')).toBe('true');
  await user.click(within(row).getByRole('button', { name: 'Enter an amount or clear this payroll amount' }));
  await user.click(payRunButton('Calculate Payroll'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'default' });
});

it('retains an explicit zero override after blur when recurring setup is excluded', async () => {
  const user = userEvent.setup();
  const { input } = await renderTaxableFieldPreview(false);
  await user.click(input);
  await user.type(input, '0');
  await user.tab();
  await user.click(payRunButton('Calculate Payroll'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'override', amount: 0, replace_request: true });
});

it('reserves the time tracking source preference for the guided verified-batch review', async () => {
  vi.clearAllMocks();
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  const payPeriod = {
    ...initialPayPeriod,
    status: 'draft',
    time_tracking: {
      active_source_types: ['custom', 'aire_services'],
      linked_aire_records: [],
      aire_calendar: {
        enabled: true,
        source_id: 12,
        source_name: 'time tracking Services',
        eligible: true,
        cutoff_state: 'scheduled',
        needs_revision: false,
        can_publish: false,
        can_retry: false,
      },
    },
  } as unknown as PayPeriod;

  render(
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={payPeriod} />
        } />
      </Routes>
    </MemoryRouter>
  );

  fireEvent.click(await screen.findByRole('button', { name: /Import time tracking|Review & add hours/ }));

  const modal = await screen.findByTestId('time-tracking-import-modal');
  expect(modal.getAttribute('data-auto-preview')).toBe('false');
  expect(modal.getAttribute('data-source-id')).toBe('');

  fireEvent.click(payRunButton('Review verified time tracking batch'));
  await waitFor(() => {
    expect(modal.getAttribute('data-auto-preview')).toBe('true');
    expect(modal.getAttribute('data-source-id')).toBe('12');
  });
});

async function renderCappedFieldWorksheet(withAire = false) {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const field = { id: 8, company_id: 7, name: '401(k) supplemental', kind: 'deduction', tax_treatment: 'pre_tax_deduction', category: 'retirement', amount_type: 'fixed', active: true, show_in_payroll_grid: true, sort_order: 0 };
  const assignment = { employee_id: 30, payroll_field_definition_id: 8, amount_type: 'fixed', current_amount: 0, requested_amount: 1070, suggested_amount: 0, overridden: true, editable: true };
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [field], assignments: [assignment], retained_manual_entries: [{ employee_id: 30, field_id: 9, label: 'Previous manual retirement', requested_amount: 1070, applied_amount: 93.04, source: 'manual' }] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  const period = { ...initialPayPeriod, status: 'draft', ...(withAire ? { time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } : {}) } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  function TokenHost() {
    const [refreshToken, setRefreshToken] = useState(0);
    const navigate = useNavigate();
    return <><button onClick={() => setRefreshToken(token => token + 1)}>Sibling checks changed</button>
      <button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Other draft run</button>
      <PayPeriodDetail initialPayPeriod={period} refreshToken={refreshToken} /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<TokenHost />} /></Routes></MemoryRouter>);
  const input = await screen.findByLabelText('401(k) supplemental');
  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  fireEvent.change(within(card).getByLabelText('Regular hours'), { target: { value: '8' } });
  return input;
}

it('keeps a capped request through an unrelated worksheet calculation and surfaces retained manual entries', async () => {
  const input = await renderCappedFieldWorksheet();
  expect((input as HTMLInputElement).value).toBe('1070.00');
  expect(screen.getByRole('region', { name: 'Retained manual retirement entries' })).toHaveProperty('textContent', expect.stringContaining('Previous manual retirement'));
  expect(screen.getAllByText(/Last applied \$0.00 after limits/).length).toBeGreaterThan(0);
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'override', amount: 1070 });
});

it('marks an intentional zero request even when the prior applied amount was already zero', async () => {
  const input = await renderCappedFieldWorksheet();
  fireEvent.change(input, { target: { value: '0' } });
  fireEvent.blur(input);
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'override', amount: 0, replace_request: true });
});

it('reloads processing data and its check list when a sibling tab changes checks', async () => {
  vi.clearAllMocks();
  const refreshedPayPeriod = { ...initialPayPeriod, notes: 'Latest check status' };
  apiMocks.get.mockResolvedValue({ pay_period: refreshedPayPeriod });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  const onPayPeriodChange = vi.fn();
  const view = (refreshToken: number) => (
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={initialPayPeriod} onPayPeriodChange={onPayPeriodChange} refreshToken={refreshToken} />
        } />
      </Routes>
    </MemoryRouter>
  );

  const { rerender } = render(view(0));
  expect(await screen.findByTestId('processing-check-list-refresh-token')).toBeTruthy();
  expect(apiMocks.get).not.toHaveBeenCalled();

  rerender(view(1));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  await waitFor(() => expect(onPayPeriodChange).toHaveBeenLastCalledWith(refreshedPayPeriod));
  expect(screen.getByTestId('processing-check-list-refresh-token').textContent).toBe('1');
});

it('finishes loading when a sibling refresh supersedes the initial request', async () => {
  vi.clearAllMocks();
  let resolveInitialEmployees!: (response: { data: []; meta: { total_pages: number } }) => void;
  apiMocks.employeesList
    .mockImplementationOnce(() => new Promise((resolve) => { resolveInitialEmployees = resolve; }))
    .mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, notes: 'Fresh processing data' } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  const view = (refreshToken: number) => (
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={initialPayPeriod} refreshToken={refreshToken} />
        } />
      </Routes>
    </MemoryRouter>
  );

  const { rerender } = render(view(0));
  await waitFor(() => expect(apiMocks.employeesList).toHaveBeenCalledTimes(1));
  rerender(view(1));
  expect(await screen.findByTestId('processing-check-list-refresh-token')).toBeTruthy();
  expect(screen.getByTestId('processing-check-list-refresh-token').textContent).toBe('1');
  await act(async () => { resolveInitialEmployees({ data: [], meta: { total_pages: 1 } }); });
  expect(screen.getByTestId('processing-check-list-refresh-token').textContent).toBe('1');
});

it('lets a phone user edit payroll hours and bonus in a draft run', async () => {
  vi.clearAllMocks();
  const employee = {
    id: 23,
    company_id: 7,
    first_name: 'Ana',
    last_name: 'Cruz',
    employment_type: 'hourly',
    pay_rate: 15,
    pay_frequency: 'biweekly',
    status: 'active',
  } as Employee;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });

  render(
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'draft' }} />
        } />
      </Routes>
    </MemoryRouter>
  );

  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect(apiMocks.employeesList).toHaveBeenCalledWith(expect.objectContaining({ eligible_pay_period_id: 12, page: 1 }));
  const regularHours = within(card).getByLabelText('Regular hours') as HTMLInputElement;
  const bonus = within(card).getByLabelText('Bonus this payroll for Ana Cruz') as HTMLInputElement;
  fireEvent.change(regularHours, { target: { value: '36' } });
  fireEvent.change(bonus, { target: { value: '75' } });

  expect(regularHours.value).toBe('36');
  expect(bonus.value).toBe('75.00');
});

it('keeps an unpaid active employee out of a calculated run while allowing pay entry', async () => {
  vi.clearAllMocks();
  const employee = {
    id: 29,
    company_id: 7,
    first_name: 'Noel',
    last_name: 'Cruz',
    employment_type: 'hourly',
    pay_rate: 15,
    pay_frequency: 'biweekly',
    status: 'active',
  } as Employee;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });

  render(
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'calculated' }} />
        } />
      </Routes>
    </MemoryRouter>
  );

  expect(await screen.findByText('No pay in this period for 1 eligible employee')).toBeTruthy();
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  fireEvent.click(payRunButton('Enter pay'));
  expect(await screen.findByRole('region', { name: 'Payroll entry for Noel Cruz' })).toBeTruthy();
});

it('calculates another employee while a variable-salary employee has no period pay', async () => {
  vi.clearAllMocks();
  const hourly = {
    id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz',
    employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', status: 'active',
  } as Employee;
  const unpaidVariable = {
    id: 31, company_id: 7, first_name: 'Mia', last_name: 'Santos',
    employment_type: 'salary', salary_type: 'variable', pay_rate: 0,
    pay_frequency: 'biweekly', status: 'active',
  } as Employee;
  apiMocks.employeesList.mockResolvedValue({ data: [hourly, unpaidVariable], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({
    pay_period: { ...initialPayPeriod, status: 'calculated' },
    results: { success: [{ employee_id: hourly.id }], skipped: [{ employee_id: unpaidVariable.id }], errors: [] },
  });

  render(
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'draft' }} />
        } />
      </Routes>
    </MemoryRouter>
  );

  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  fireEvent.change(within(card).getByLabelText('Regular hours'), { target: { value: '8' } });
  await calculateWithCoverage();

  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].salary_overrides).toBeUndefined();
});

it('edits the selected active wage rate after an inactive rate', async () => {
  vi.clearAllMocks();
  const employee = {
    id: 24,
    company_id: 7,
    first_name: 'Mia',
    last_name: 'Santos',
    employment_type: 'hourly',
    pay_rate: 15,
    pay_frequency: 'biweekly',
    status: 'active',
    wage_rates: [
      { id: 1, label: 'Retired', rate: 10, is_primary: false, active: false },
      { id: 2, label: 'Server', rate: 15, is_primary: true, active: true },
      { id: 3, label: 'Trainer', rate: 20, is_primary: false, active: true },
    ],
  } as Employee;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });

  render(
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={
          <PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'draft' }} />
        } />
      </Routes>
    </MemoryRouter>
  );

  const card = await screen.findByRole('region', { name: 'Payroll entry for Mia Santos' });
  const server = within(card).getByText(/Server ·/).parentElement as HTMLElement;
  const trainer = within(card).getByText(/Trainer ·/).parentElement as HTMLElement;
  const serverHours = within(server).getByLabelText('Regular hours') as HTMLInputElement;
  const trainerHours = within(trainer).getByLabelText('Regular hours') as HTMLInputElement;

  fireEvent.change(trainerHours, { target: { value: '12' } });

  expect(trainerHours.value).toBe('12');
  expect(serverHours.value).toBe('0');
});

function approvedCommitView(refreshToken = 0, withAire = false) {
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  return <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'approved', ...(withAire ? { time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } : {}) } as PayPeriod} refreshToken={refreshToken} />} />
  </Routes></MemoryRouter>;
}
it.each(['payroll_time_stale', 'payroll_time_not_authorized', 'payroll_source_changed'])('honors a Payroll time hold for %s on both Commit actions', async code => {
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
    applies: true, state: 'stale', code, commit_allowed: false, disposition_allowed: false,
    message: 'Time changed. Record a late-correction plan.',
  } });
  render(approvedCommitView());
  await screen.findByText('Commit is on hold');
  expect(screen.queryByText("Approved. Commit when you're ready.")).toBeNull();
  expect(screen.queryByText(/Ready to commit the approved payroll/)).toBeNull();
  const link = screen.getByRole('link', { name: /Commit is on hold/i });
  expect(link.getAttribute('href')).toContain('#payroll-source-freshness');
  expect(document.getElementById('payroll-source-freshness')?.textContent).toContain('More payroll actions → Roll back approval');
  expect(document.body.textContent).not.toMatch(/late-correction plan/i);
  if (code === 'payroll_time_not_authorized') expect(document.body.textContent).toMatch(/restore the authorization first/i);
  const buttons = screen.getAllByRole('button', { name: 'Commit' });
  expect(buttons).toHaveLength(2);
  for (const button of buttons) {
    expect(button).toHaveProperty('disabled', true);
    expect(button.title).toMatch(/on hold/i);
    fireEvent.click(button);
  }
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(screen.getByRole('button', { name: 'Roll back approval', hidden: true })).toHaveProperty('disabled', false);
});

it('keeps both Commit actions ready after a clean time check and blocks an open confirmation when time changes', async () => {
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
    applies: true, state: 'fresh', commit_allowed: true, disposition_allowed: false, message: 'No time changed.',
  } });
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'approved' } });
  render(approvedCommitView());
  await screen.findByText(/No time changed/);
  expect(screen.getByText("Approved. Commit when you're ready.")).toBeTruthy();
  expect(screen.getByText('Ready to commit the approved payroll')).toBeTruthy();
  const buttons = screen.getAllByRole('button', { name: 'Commit' });
  expect(buttons).toHaveLength(2);
  for (const button of buttons) expect(button).toHaveProperty('disabled', false);
  fireEvent.click(buttons[0]);
  const confirm = await screen.findByRole('button', { name: 'Confirm commit' });
  await waitFor(() => expect(confirm).toHaveProperty('disabled', false));
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
    applies: true, state: 'stale', code: 'payroll_time_stale', commit_allowed: false, disposition_allowed: false,
  } });
  act(() => { window.dispatchEvent(new CustomEvent('payroll:source-freshness-changed')); });
  await waitFor(() => expect(confirm).toHaveProperty('disabled', true));
  expect(screen.getByRole('dialog').textContent).toContain('More payroll actions → Roll back approval');
});

it('leads the approved header with the commit step even when time tracking hours were never added', async () => {
  vi.clearAllMocks();
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'approved', time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } });
  render(approvedCommitView(0, true));
  const next = await screen.findByRole('link', { name: "Approved. Commit when you're ready." });
  expect(next.getAttribute('href')).toContain('#payroll-commit');
  expect(screen.queryByRole('link', { name: 'Time tracking hours have not been added' })).toBeNull();
});
it('keeps the time tracking coverage note in the header while hours can still be added', async () => {
  vi.clearAllMocks();
  const calculated = { ...initialPayPeriod, status: 'calculated', time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: calculated });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={calculated} />} />
  </Routes></MemoryRouter>);
  const note = await screen.findByRole('link', { name: 'Time tracking hours have not been added' });
  expect(note.getAttribute('href')).toContain('#time-tracking-sync');
});
it('requires explicit React confirmation and lets an operator cancel without an API write', async () => {
  vi.clearAllMocks(); render(approvedCommitView());
  fireEvent.click(await findPayRunButton('Commit'));
  expect(await screen.findByRole('dialog', { name: 'Commit and finalize payroll?' })).toBeTruthy();
  expect(apiMocks.commit).not.toHaveBeenCalled();
  fireEvent.click(payRunButton('Keep reviewing'));
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull()); expect(apiMocks.commit).not.toHaveBeenCalled();
});
it('keeps the dialog open, blocks duplicate writes and leaves a failed commit visible', async () => {
  vi.clearAllMocks();
  let rejectCommit!: (error: Error) => void;
  apiMocks.commit.mockReturnValue(new Promise((_resolve, reject) => { rejectCommit = reject; }));
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'approved' } });
  render(approvedCommitView());
  fireEvent.click(await findPayRunButton('Commit'));
  await waitFor(() => expect(screen.queryByText(/Loading current requests/)).toBeNull());
  const confirm = await screen.findByRole('button', { name: 'Confirm commit' });
  fireEvent.click(confirm); fireEvent.click(confirm);
  expect(apiMocks.commit).toHaveBeenCalledExactlyOnceWith(12, { acknowledged_outstanding_file_request_ids: [], acknowledged_outstanding_file_request_states: [] });
  expect(screen.getByRole('dialog')).toBeTruthy();
  expect(within(screen.getByRole('dialog')).getByRole('button', { name: 'Committing…' })).toHaveProperty('disabled', true);
  await act(async () => rejectCommit(new Error('Commit rejected: stale approval')));
  const feedback = await screen.findByText('Commit rejected: stale approval');
  expect(feedback.closest('[role="dialog"]')).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Confirm commit' })).toHaveProperty('disabled', false);
});

it('drops an open confirmation when navigating to another approved run', async () => {
  vi.clearAllMocks(); approvedCommitView();
  apiMocks.get.mockResolvedValueOnce({ pay_period: { ...initialPayPeriod, status: 'approved' } }).mockResolvedValue({ pay_period: { ...initialPayPeriod, id: 13, status: 'approved' } });
  function NavigateRuns() {
    const navigate = useNavigate();
    return <><button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Other run</button>
      <PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'approved' }} /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<NavigateRuns />} />
  </Routes></MemoryRouter>);
  fireEvent.click(await findPayRunButton('Commit'));
  expect(await screen.findByRole('dialog')).toBeTruthy();
  fireEvent.click(payRunButton('Other run'));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(13));
  await findPayRunButton('Commit');
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull()); expect(apiMocks.commit).not.toHaveBeenCalled();
});

it('settles a commit after a same-run sibling refresh and reloads the committed run', async () => {
  vi.clearAllMocks();
  const approved = { ...initialPayPeriod, status: 'approved' as const };
  const committed = { ...initialPayPeriod, status: 'committed' as const };
  let finishCommit!: (response: { pay_period: PayPeriod }) => void;
  apiMocks.commit.mockReturnValue(new Promise(resolve => { finishCommit = resolve; }));
  apiMocks.get.mockResolvedValueOnce({ pay_period: approved }).mockResolvedValueOnce({ pay_period: approved }).mockResolvedValue({ pay_period: committed });
  const view = render(approvedCommitView());
  fireEvent.click(await findPayRunButton('Commit'));
  await waitFor(() => expect(screen.queryByText(/Loading current requests/)).toBeNull());
  fireEvent.click(await screen.findByRole('button', { name: 'Confirm commit' }));
  view.rerender(approvedCommitView(1));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledTimes(2));
  await act(async () => finishCommit({ pay_period: committed }));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledTimes(3));
  expect(screen.queryByRole('button', { name: 'Commit' })).toBeNull();
  expect(apiMocks.commit).toHaveBeenCalledExactlyOnceWith(12, { acknowledged_outstanding_file_request_ids: [], acknowledged_outstanding_file_request_states: [] });
});
it('preserves a commit rejection after a same-run sibling refresh', async () => {
  vi.clearAllMocks();
  let rejectCommit!: (error: Error) => void;
  apiMocks.commit.mockReturnValue(new Promise((_resolve, reject) => { rejectCommit = reject; }));
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'approved' } });
  const view = render(approvedCommitView());
  fireEvent.click(await findPayRunButton('Commit'));
  await waitFor(() => expect(screen.queryByText(/Loading current requests/)).toBeNull());
  fireEvent.click(await screen.findByRole('button', { name: 'Confirm commit' }));
  view.rerender(approvedCommitView(1));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledTimes(2));
  await act(async () => rejectCommit(new Error('Commit rejected after sibling refresh')));
  expect(await screen.findByText('Commit rejected after sibling refresh')).toBeTruthy();
  expect(apiMocks.commit).toHaveBeenCalledExactlyOnceWith(12, { acknowledged_outstanding_file_request_ids: [], acknowledged_outstanding_file_request_states: [] });
});

it.each(['success', 'error'])('ignores a previous-route commit %s after navigating to another run', async outcome => {
  vi.clearAllMocks(); approvedCommitView();
  let finishCommit!: (response: { pay_period: PayPeriod }) => void;
  let rejectCommit!: (error: Error) => void;
  apiMocks.commit.mockReturnValue(new Promise((resolve, reject) => { finishCommit = resolve; rejectCommit = reject; }));
  apiMocks.get.mockResolvedValueOnce({ pay_period: { ...initialPayPeriod, status: 'approved' } }).mockResolvedValue({ pay_period: { ...initialPayPeriod, id: 13, status: 'approved' } });
  function NavigateRuns() {
    const navigate = useNavigate();
    return <><button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Other run</button>
      <PayPeriodDetail initialPayPeriod={{ ...initialPayPeriod, status: 'approved' }} /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<NavigateRuns />} />
  </Routes></MemoryRouter>);
  fireEvent.click(await findPayRunButton('Commit'));
  await waitFor(() => expect(screen.queryByText(/Loading current requests/)).toBeNull());
  fireEvent.click(await screen.findByRole('button', { name: 'Confirm commit' }));
  fireEvent.click(payRunButton('Other run'));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(13));
  await act(async () => {
    if (outcome === 'success') finishCommit({ pay_period: initialPayPeriod });
    else rejectCommit(new Error('Previous run failed'));
  });
  fireEvent.click(await findPayRunButton('Commit'));
  expect(within(await screen.findByRole('dialog')).getByText('#13')).toBeTruthy();
  expect(screen.queryByText('Previous run failed')).toBeNull();
  expect(apiMocks.get).toHaveBeenCalledWith(13);
});

it('shows partial calculation failures by employee and keeps failed worksheet hours', async () => {
  await renderCappedFieldWorksheet();
  apiMocks.runPayroll.mockResolvedValue({
    pay_period: { ...initialPayPeriod, status: 'draft' },
    results: { success: [], skipped: [], errors: [{ employee_id: 30, name: 'Ana Cruz', error: 'Review the applied historical 401(k) classification.' }] },
  });
  await calculateWithCoverage();
  await screen.findByText('Calculated 0 employees. 1 employee needs attention before approval.');
  expect(screen.getByRole('heading', { name: 'Resolve these employees before approval' })).toBeTruthy();
  const link = screen.getByRole('link', { name: 'Review 2026 retirement checks' });
  expect(link.getAttribute('href')).toContain('/companies/7/employees/30/pay-setup?');
  expect(link.getAttribute('href')).toContain('retirement_year=2026#retirement-year-evidence');
  const card = screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect((within(card).getByLabelText('Regular hours') as HTMLInputElement).value).toBe('8');
  // The summary is the error toast; the list right below names who to fix.
  expect(screen.getByText('Calculated 0 employees. 1 employee needs attention before approval.').closest('[data-feedback-portal]')).toBeTruthy();
});


it('invalidates every source panel without remounting or resetting payroll drafts', async () => {
  const field = await renderCappedFieldWorksheet(true) as HTMLInputElement;
  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  const regular = within(card).getByLabelText('Regular hours') as HTMLInputElement;
  const bonus = within(card).getByLabelText('Bonus this payroll for Ana Cruz') as HTMLInputElement;
  fireEvent.change(regular, { target: { value: '19' } });
  fireEvent.change(bonus, { target: { value: '77' } });
  fireEvent.change(field, { target: { value: '888' } });
  fireEvent.blur(field);
  const panels = ['source-cockpit-revision', 'source-holds-revision', 'source-reconciliation-revision']
    .map(id => screen.getByTestId(id));
  for (const [index, name] of ['Approve source time', 'Change source hold', 'Change source allocation', 'Refresh source calendar'].entries()) {
    const button = payRunButton(name);
    await act(async () => fireEvent.click(button));
    await waitFor(() => panels.forEach(panel => expect(panel.getAttribute('data-revision')).toBe(String(index + 1))));
    if (index === 0) expect(apiMocks.get).not.toHaveBeenCalled();
    else await waitFor(() => expect(apiMocks.get).toHaveBeenCalledTimes(index));
    expect(regular.value).toBe('19');
    expect(bonus.value).toBe('77.00');
    expect(field.value).toBe('888.00');
    expect(screen.getByLabelText('401(k) supplemental')).toBe(field);
    panels.forEach((panel, panelIndex) => expect(screen.getByTestId(['source-cockpit-revision', 'source-holds-revision', 'source-reconciliation-revision'][panelIndex])).toBe(panel));
  }
});


async function editPayrollDrafts() {
  const field = await renderCappedFieldWorksheet(true) as HTMLInputElement;
  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  const regular = within(card).getByLabelText('Regular hours') as HTMLInputElement;
  const bonus = within(card).getByLabelText('Bonus this payroll for Ana Cruz') as HTMLInputElement;
  fireEvent.change(regular, { target: { value: '19' } });
  fireEvent.change(bonus, { target: { value: '77' } });
  fireEvent.change(field, { target: { value: '888' } });
  fireEvent.blur(field);
  return { field, regular, bonus };
}

it('preserves dirty hours, bonus edits and worksheet requests when the parent check token changes', async () => {
  const { field, regular, bonus } = await editPayrollDrafts();
  const period = { ...initialPayPeriod, status: 'draft', notes: 'Latest sibling check metadata', time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: period });
  fireEvent.click(payRunButton('Sibling checks changed'));
  fireEvent.click(screen.getByRole('button', { name: 'Tab activity' }));
  await screen.findByText('Latest sibling check metadata');
  fireEvent.click(screen.getByRole('button', { name: 'Tab work' }));
  expect(regular.value).toBe('19');
  expect(bonus.value).toBe('77.00');
  expect(field.value).toBe('888.00');
  expect(screen.getByTestId('source-cockpit-revision').getAttribute('data-revision')).toBe('1');
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual(expect.objectContaining({ regular: 19 }));
  expect(apiMocks.runPayroll.mock.calls[0][1].bonuses).toEqual({ '30': 77 });
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'override', amount: 888, replace_request: true });
});

it.each(['import', 'calculation', 'navigation'])('still applies canonical inputs after explicit %s following a passive refresh', async (action) => {
  await editPayrollDrafts();
  await act(async () => fireEvent.click(payRunButton('Sibling checks changed')));
  const worksheet = (await apiMocks.payrollFieldInputs.mock.results[0].value).payroll_field_inputs;
  const canonical = { ...initialPayPeriod, id: action === 'navigation' ? 13 : 12, status: 'draft', payroll_items: [{ id: 90, employee_id: 30, employment_type: 'hourly', pay_rate: 15, hours_worked: 26, overtime_hours: 0, bonus: 12, gross_pay: 402, net_pay: 380 }] } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: canonical });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { ...worksheet, assignments: worksheet.assignments.map((assignment: { requested_amount: number }) => ({ ...assignment, requested_amount: 250 })) } });
  if (action === 'import') {
    fireEvent.click(payRunButton(/Import time tracking|Review & add hours/));
    fireEvent.click(await screen.findByRole('button', { name: 'Complete explicit time import' }));
  } else if (action === 'calculation') {
    apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...canonical, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
    await calculateWithCoverage();
  } else {
    await act(async () => {
      fireEvent.click(payRunButton('Sibling checks changed'));
      fireEvent.click(payRunButton('Other draft run'));
    });
    await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(13));
  }
  await waitFor(() => expect(screen.getByLabelText('401(k) supplemental')).toHaveProperty('value', '250.00'));
  const card = screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect(within(card).getByLabelText('Regular hours')).toHaveProperty('value', '26');
  expect(within(card).getByLabelText('Bonus this payroll for Ana Cruz')).toHaveProperty('value', '12.00');
});

it('initializes worksheet inputs when a parent token supersedes the first pending load', async () => {
  let resolveOld!: (value: { data: Employee[]; meta: { total_pages: number } }) => void;
  apiMocks.employeesList.mockImplementationOnce(() => new Promise(resolve => { resolveOld = resolve; }));
  const ready = renderCappedFieldWorksheet();
  await waitFor(() => expect(apiMocks.employeesList).toHaveBeenCalledTimes(1));
  fireEvent.click(payRunButton('Sibling checks changed'));
  const field = await ready;
  expect(field).toHaveProperty('value', '1070.00');
  await act(async () => resolveOld({ data: [], meta: { total_pages: 1 } }));
  expect(screen.getByLabelText('401(k) supplemental')).toBe(field);
});


it('owns calendar refresh completion while keeping all dirty payroll inputs', async () => {
  const { field, regular, bonus } = await editPayrollDrafts();
  let finishReload!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.get.mockReturnValueOnce(new Promise(resolve => { finishReload = resolve; }));
  fireEvent.click(payRunButton('Refresh source calendar'));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledExactlyOnceWith(12));
  expect(componentMocks.calendarRefreshCompleted).not.toHaveBeenCalled();
  const updated = { ...initialPayPeriod, status: 'draft', notes: 'Delivered calendar metadata',
    time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } as unknown as PayPeriod;
  await act(async () => finishReload({ pay_period: updated }));
  await screen.findByText('Delivered calendar metadata');
  expect(componentMocks.calendarRefreshCompleted).toHaveBeenCalledExactlyOnceWith(true);
  expect(regular.value).toBe('19');
  expect(bonus.value).toBe('77.00');
  expect(field.value).toBe('888.00');
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  expect(apiMocks.commit).not.toHaveBeenCalled();
});


it.each(['import', 'calculation'])('explicitly refreshes every source panel after canonical %s with an unchanged calendar event', async action => {
  await editPayrollDrafts();
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'calculated', time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } as PayPeriod, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  expect(screen.getByTestId('source-cockpit-revision').getAttribute('data-revision')).toBe('0');
  if (action === 'import') {
    fireEvent.click(payRunButton(/Import time tracking|Review & add hours/));
    fireEvent.click(await screen.findByRole('button', { name: 'Complete explicit time import' }));
  } else {
    await calculateWithCoverage();
  }
  await waitFor(() => {
    for (const id of ['source-cockpit-revision', 'source-holds-revision', 'source-reconciliation-revision']) {
      expect(screen.getByTestId(id).getAttribute('data-revision')).toBe('1');
    }
  });
  expect(apiMocks.commit).not.toHaveBeenCalled();
  expect(apiMocks.runPayroll).toHaveBeenCalledTimes(action === 'calculation' ? 1 : 0);
});

it('refreshes committed source receipt and history panels once after the canonical commit reload', async () => {
  vi.clearAllMocks();
  const committed = { ...initialPayPeriod, time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [],
    aire_calendar: sourceCalendar } } as PayPeriod;
  apiMocks.commit.mockResolvedValue({ pay_period: committed });
  apiMocks.get.mockResolvedValueOnce({ pay_period: { ...committed, status: 'approved' } }).mockResolvedValue({ pay_period: committed });
  render(approvedCommitView(0, true));
  fireEvent.click(await findPayRunButton('Commit'));
  await waitFor(() => expect(screen.queryByText(/Loading current requests/)).toBeNull());
  fireEvent.click(await screen.findByRole('button', { name: 'Confirm commit' }));
  await waitFor(() => {
    for (const id of ['source-cockpit-revision', 'source-holds-revision', 'source-reconciliation-revision']) {
      expect(screen.getByTestId(id).getAttribute('data-revision')).toBe('1');
    }
  });
  expect(apiMocks.commit).toHaveBeenCalledExactlyOnceWith(12, { acknowledged_outstanding_file_request_ids: [], acknowledged_outstanding_file_request_states: [] });
  expect(apiMocks.get).toHaveBeenCalledWith(12, 7);
  expect(apiMocks.get).toHaveBeenLastCalledWith(12);
  expect(apiMocks.get).toHaveBeenCalledTimes(2);
});


it('refreshes accounting correction metadata and every source panel while preserving typed payroll drafts', async () => {
  const { field, regular, bonus } = await editPayrollDrafts();
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'draft', notes: 'Accounting correction metadata refreshed',
    time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } });
  fireEvent.click(payRunButton(/Import time tracking|Review & add hours/));
  fireEvent.click(await screen.findByRole('button', { name: 'Record accounting correction' }));
  await screen.findByText('Accounting correction metadata refreshed');
  expect(screen.getByTestId('source-cockpit-revision').getAttribute('data-revision')).toBe('1');
  expect(screen.getByTestId('source-holds-revision').getAttribute('data-revision')).toBe('1');
  expect(screen.getByTestId('source-reconciliation-revision').getAttribute('data-revision')).toBe('1');
  expect(regular.value).toBe('19');
  expect(bonus.value).toBe('77.00');
  expect(field.value).toBe('888.00');
  expect(screen.getByLabelText('401(k) supplemental')).toBe(field);
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual(expect.objectContaining({ regular: 19 }));
  expect(apiMocks.runPayroll.mock.calls[0][1].bonuses).toEqual({ '30': 77 });
  expect(apiMocks.runPayroll.mock.calls[0][1].payroll_field_inputs['30']['8']).toEqual({ mode: 'override', amount: 888, replace_request: true });
});

async function renderLoanWorksheet(status: 'draft' | 'calculated' | 'approved' = 'calculated', comparisonResponse?: unknown, loanPayment = 0, rates?: { profile: number; saved: number }, standaloneAmount = 0, namedAmount = 0, namedRequest?: number, worksheetExtras: Record<string, unknown> = {}) {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: rates?.profile ?? 16, pay_frequency: 'semimonthly', status: 'active' } as Employee;
  const other = { ...employee, id: 31, first_name: 'Other' } as Employee;
  const item = { id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: rates?.saved ?? 16, hours_worked: rates ? 4 : 80.3, overtime_hours: rates ? 0 : 14, gross_pay: rates ? 100 : 1620.8, net_pay: 1393.15 - loanPayment, loan_deduction: standaloneAmount, loan_payment: loanPayment };
  const period = { ...initialPayPeriod, status, run_purpose: 'correction', includes_recurring_items: false, includes_base_salary: false, payroll_items: [item], ...(comparisonResponse ? { cycle: 'regular' } : {}) } as unknown as PayPeriod;
  const options = [{ employee_id: 30, loan_id: 2, name: 'Employee Loan', tracking_mode: 'balance_tracked', current_balance: 3259.97, scheduled_amount: 300, current_amount: namedAmount, eligible: true, mode: namedRequest === undefined ? 'default' : 'override', requested_amount: namedRequest }];
  apiMocks.employeesList.mockResolvedValue({ data: [employee, other], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [], named_loan_options: options, ...worksheetExtras } });
  apiMocks.get.mockResolvedValue({ pay_period: { ...period, status: 'calculated' } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  apiMocks.comparison.mockResolvedValue(comparisonResponse);
  apiMocks.refreshSetup.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<RouterProvider router={createMemoryRouter([
    { path: '/companies/:companyId/pay-runs/:id/:tab', element: <><nav><Link to="/employees">Sidebar Employees</Link></nav><PayPeriodDetail initialPayPeriod={period} /></> },
    { path: '*', element: <p>Left payroll worksheet</p> },
  ], { initialEntries: ['/companies/7/pay-runs/12/work'] })} />);
  if (status === 'approved') { await screen.findByRole('button', { name: 'Refresh current setup' }); return null; }
  return await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
}

it('recalculates exactly the selected correction employee with a named loan repayment', async () => {
  const card = await renderLoanWorksheet();
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment choice'), { target: { value: 'override' } });
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  fireEvent.click(payRunButton('Recalculate'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  const payload = apiMocks.runPayroll.mock.calls[0][1];
  expect(payload.employee_ids).toEqual([30]);
  expect(Object.keys(payload.hours)).toEqual(['30']);
  expect(payload.named_loan_payments).toEqual({ '30': { '2': { mode: 'override', amount: 300 } } });
  expect(payload.hours['30']).toEqual({ regular: 80.3, overtime: 14 });
});

it('withdraws approval and refreshes saved setup without asking the user to recreate payroll', async () => {
  await renderLoanWorksheet('approved');
  fireEvent.click(payRunButton('Refresh current setup'));
  const dialog = screen.getByRole('dialog');
  expect(within(dialog).getByText(/Existing approval and client review will be withdrawn/)).toBeTruthy();
  fireEvent.click(within(dialog).getByLabelText('Include everyone’s usual deductions and extras'));
  fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh and recalculate' }));
  await waitFor(() => expect(apiMocks.refreshSetup).toHaveBeenCalledWith(12, { includes_recurring_items: true, includes_base_salary: false }));
  expect(await findPayRunButton('Recalculate')).toBeTruthy();
});

it.each(['payroll', 'employees'])('hides stale approved controls when setup changes but the canonical %s reload fails', async failedRead => {
  await renderLoanWorksheet('approved');
  if (failedRead === 'payroll') apiMocks.get.mockRejectedValueOnce(new Error('Payroll read unavailable'));
  else apiMocks.employeesList.mockRejectedValueOnce(new Error('Employee read unavailable'));
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  expect(await screen.findByText(/Setup changed, but the updated payroll could not load/)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Commit' })).toBeNull();
  expect(screen.queryByText(/Current setup applied to the saved employees/)).toBeNull();
  fireEvent.click(payRunButton('Try again'));
  expect(await findPayRunButton('Recalculate')).toBeTruthy();
  expect(apiMocks.refreshSetup).toHaveBeenCalledTimes(1);
});

it('protects unsaved hours in a saved draft from being overwritten by setup refresh', async () => {
  const card = await renderLoanWorksheet('draft');
  fireEvent.change(within(card!).getByLabelText('Regular hours'), { target: { value: '81' } });
  const refresh = payRunButton('Refresh current setup') as HTMLButtonElement;
  expect(refresh.disabled).toBe(true);
  expect(refresh.title).toMatch(/Calculate your worksheet edits first/);
  expect(apiMocks.refreshSetup).not.toHaveBeenCalled();
});

it('keeps a setup refresh failure visible without discarding the existing approved payroll', async () => {
  await renderLoanWorksheet('approved');
  apiMocks.refreshSetup.mockRejectedValue(new Error('Employee setup is invalid; correct the saved schedule.'));
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  expect(await within(screen.getByRole('dialog')).findByText('Employee setup is invalid; correct the saved schedule.')).toBeTruthy();
  expect(payRunButton('Commit')).toBeTruthy();
});


it('retains a linked loan request when that employee needs calculation recovery', async () => {
  const card = await renderLoanWorksheet();
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment choice'), { target: { value: 'override' } });
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment amount'), { target: { value: '400' } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'draft', run_purpose: 'correction', includes_recurring_items: false, payroll_items: [{ id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 16, hours_worked: 80.3, overtime_hours: 14 }] }, results: { success: [], skipped: [], errors: [{ employee_id: 30, name: 'Ana Cruz', error: 'Loan balance needs review.' }] } });
  fireEvent.click(payRunButton('Recalculate'));
  await screen.findByText('Calculated 0 employees. 1 employee needs attention before approval.');
  const restoredCard = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect((within(restoredCard).getByLabelText('Employee Loan repayment amount') as HTMLInputElement).value).toBe('400.00');
});


it('clearly describes a special-run comparison as limited to selected employees', async () => {
  await renderLoanWorksheet('calculated', {
    comparison_kind: 'selected_employees',
    previous_pay_period: { id: 11, start_date: '2026-09-01', end_date: '2026-09-15', pay_date: '2026-09-16' },
    summary: {}, employee_changes: [],
    review_flags: { status: 'ok', message: 'Selected employees match.', warning_count: 0, review_count: 0 },
  });
  expect(await screen.findByRole('heading', { name: 'Selected Employee Comparison' })).toBeTruthy();
  expect(screen.getByText(/Compared for the selected employees with/)).toBeTruthy();
  expect(screen.getByText(/Employees outside this special run are excluded/)).toBeTruthy();
});


async function renderSavedRateCorrection(singleRate = false) {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 25, pay_frequency: 'semimonthly', status: 'active', wage_rates: [
    { id: 1, label: 'Old department renamed', rate: 25, is_primary: true, active: false },
    { id: 4, label: 'New department', rate: 40, is_primary: false, active: true },
  ] } as Employee;
  const savedRates = [
    { employee_wage_rate_id: 1, label: 'Original department', rate: 16, regular_hours: 8, overtime_hours: 2, holiday_hours: 1, pto_hours: 3, is_primary: true, active: true },
    ...(!singleRate ? [{ employee_wage_rate_id: 3, label: 'Removed department', rate: 20, regular_hours: 4, overtime_hours: 1, holiday_hours: 2, pto_hours: 1, is_primary: false, active: true }] : []),
  ];
  const item = { id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 16, hours_worked: singleRate ? 8 : 12, overtime_hours: singleRate ? 2 : 3, holiday_hours: singleRate ? 1 : 3, pto_hours: singleRate ? 3 : 4, timekeeping_source: 'correction_reference', wage_rate_hours: savedRates };
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'correction', includes_recurring_items: false, includes_base_salary: false, payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  const card = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  return { card, savedRates };
}

it('preserves correction wage buckets after current rates change or source IDs are deactivated and removed', async () => {
  const { card, savedRates } = await renderSavedRateCorrection();
  expect(within(card).getByText('Original department · $16.00/hr')).toBeTruthy();
  expect(within(card).getByText('Removed department · $20.00/hr')).toBeTruthy();
  expect(within(card).queryByText(/New department/)).toBeNull();
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30'].wage_rates).toEqual(savedRates);
});

it('keeps captured rates and other hour types when the operator deliberately edits one correction bucket', async () => {
  const { card, savedRates } = await renderSavedRateCorrection();
  const bucket = within(card).getByText('Original department · $16.00/hr').parentElement!;
  fireEvent.change(within(bucket).getByLabelText('Regular hours'), { target: { value: '9' } });
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30'].wage_rates).toEqual([{ ...savedRates[0], regular_hours: 9 }, savedRates[1]]);
});

it('submits a single captured wage bucket with updated hours instead of clearing its historical rate', async () => {
  const { card, savedRates } = await renderSavedRateCorrection(true);
  fireEvent.change(within(card).getByLabelText('Regular hours'), { target: { value: '10' } });
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30'].wage_rates).toEqual([{ ...savedRates[0], regular_hours: 10 }]);
});


it('labels the saved loan total as loan deductions while keeping standalone entry distinct', async () => {
  await renderLoanWorksheet('calculated', undefined, 300);
  fireEvent.click(screen.getByRole('checkbox', { name: 'Show tax detail' }));
  const header = screen.getByRole('columnheader', { name: 'Loan deductions' });
  expect(header.title).toBe('Calculated total of linked loan repayments and any standalone loan deduction.');
  expect(screen.queryByRole('columnheader', { name: 'Standalone deduction' })).toBeNull();
  fireEvent.click(payRunButton('+ Tips & Deductions'));
  expect(await screen.findByRole('columnheader', { name: 'Standalone deduction' })).toBeTruthy();
});


it('clears a previous refresh success while a new request is pending and keeps a rejection in context', async () => {
  await renderLoanWorksheet('approved');
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  await screen.findByText(/Current setup applied to the saved employees and inputs/);
  let reject!: (error: Error) => void;
  apiMocks.refreshSetup.mockImplementationOnce(() => new Promise((_resolve, failure) => { reject = failure; }));
  fireEvent.click(payRunButton('Refresh current setup'));
  const dialog = screen.getByRole('dialog');
  fireEvent.click(within(dialog).getByLabelText('Include everyone’s usual deductions and extras'));
  fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh and recalculate' }));
  expect(screen.queryByText(/Current setup applied to the saved employees and inputs/)).toBeNull();
  expect((within(dialog).getByRole('button', { name: 'Refreshing…' }) as HTMLButtonElement).disabled).toBe(true);
  expect(apiMocks.refreshSetup).toHaveBeenLastCalledWith(12, { includes_recurring_items: true, includes_base_salary: false });
  await act(async () => reject(new Error('The saved setup changed; review it again.')));
  expect(await within(dialog).findByText('The saved setup changed; review it again.')).toBeTruthy();
  expect(screen.queryByText(/Current setup applied to the saved employees and inputs/)).toBeNull();
  const card = screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect((within(card).getByLabelText('Regular hours') as HTMLInputElement).value).toBe('80.3');
  expect(screen.queryByRole('region', { name: 'Payroll entry for Other Cruz' })).toBeNull();
  expect(apiMocks.commit).not.toHaveBeenCalled();
});

it('reports partial setup refresh errors without claiming success or expanding the saved roster', async () => {
  await renderLoanWorksheet('approved');
  apiMocks.refreshSetup.mockResolvedValueOnce({ results: { success: [], skipped: [], errors: [{ employee_id: 30, error: 'Current tax setup needs review.' }] } });
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  expect(await screen.findByText('1 employee needs attention after refreshing setup.')).toBeTruthy();
  expect(screen.getByText('Current tax setup needs review.')).toBeTruthy();
  expect(screen.queryByText(/Current setup applied to the saved employees and inputs/)).toBeNull();
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  expect(screen.queryByRole('region', { name: 'Payroll entry for Other Cruz' })).toBeNull();
});

it('clears previous employee refresh failures before the next deferred request', async () => {
  await renderLoanWorksheet('approved');
  apiMocks.refreshSetup.mockResolvedValueOnce({ results: { success: [], skipped: [], errors: [{ employee_id: 30, error: 'Old setup outcome.' }] } });
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  await screen.findByText('Old setup outcome.');
  let resolve!: (value: unknown) => void;
  apiMocks.refreshSetup.mockImplementationOnce(() => new Promise(success => { resolve = success; }));
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  expect(screen.queryByText('Old setup outcome.')).toBeNull();
  expect(screen.queryByRole('heading', { name: 'Resolve these employees before approval' })).toBeNull();
  await act(async () => resolve({ results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } }));
  expect(await screen.findByText(/Current setup applied to the saved employees and inputs/)).toBeTruthy();
  expect(screen.queryByText('Old setup outcome.')).toBeNull();
});


it.each([
  ['mobile', 'calculated'], ['desktop', 'calculated'], ['mobile', 'draft'], ['desktop', 'draft'],
] as const)('shows the appropriate saved or current rate in the %s %s worksheet', async (surface, status) => {
  await renderLoanWorksheet(status, undefined, 0, { profile: 27, saved: 25 });
  const entry = surface === 'mobile'
    ? screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' })
    : screen.getAllByRole('row').find(row => within(row).queryByRole('link', { name: 'Ana Cruz' }))!;
  const expected = status === 'calculated' ? '$25.00/hr' : '$27.00/hr';
  const other = status === 'calculated' ? '$27.00/hr' : '$25.00/hr';
  expect(within(entry).getByText(expected)).toBeTruthy();
  expect(within(entry).queryByText(other)).toBeNull();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  expect(apiMocks.refreshSetup).not.toHaveBeenCalled();
});


const correctionOriginal = { ...initialPayPeriod, payroll_items: [{ id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 25, hours_worked: 4, overtime_hours: 0, gross_pay: 100, net_pay: 77.35, voided: false }],
  time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } as unknown as PayPeriod;
const correctionCanonical = { ...correctionOriginal, notes: 'Canonical voided instruments and history', correction_status: 'voided',
  payroll_items: correctionOriginal.payroll_items!.map(item => ({ ...item, voided: true })) } as PayPeriod;

async function renderCorrectionRefresh() {
  vi.clearAllMocks();
  apiMocks.get.mockResolvedValue({ pay_period: correctionCanonical });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: { status: 'posted', postings: [{}] } });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  function Page() {
    const navigate = useNavigate();
    return <><button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Other run</button>
      <button onClick={() => navigate('/companies/8/pay-runs/12/work')}>Other company</button>
      <PayPeriodDetail initialPayPeriod={correctionOriginal} /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Tab activity' }));
  await screen.findByRole('button', { name: 'Finish correction' });
}

function enableFinalRecord() {
  componentMocks.finalRecordEnabled = true;
  apiMocks.payrollFinalRecord.mockResolvedValue({ final_record: { ...payrollFinalRecordFixture,
    company: { id: 7, name: 'Synthetic correction client' }, pay_period: { ...payrollFinalRecordFixture.pay_period, id: 12 } } });
}

it('refreshes the real final record immediately after same-ID void even when the pay-run reload fails', async () => {
  enableFinalRecord();
  await renderCorrectionRefresh();
  await screen.findByText('$750.00 net');
  let finish!: (value: { final_record: typeof voidedFinalRecordFixture }) => void;
  apiMocks.payrollFinalRecord.mockReturnValueOnce(new Promise(resolve => { finish = resolve; }));
  apiMocks.get.mockRejectedValueOnce(new Error('Surrounding payroll could not reload'));
  fireEvent.click(payRunButton('Finish correction'));
  await waitFor(() => expect(apiMocks.payrollFinalRecord).toHaveBeenCalledTimes(2));
  expect(screen.queryByText('$750.00 net')).toBeNull();
  expect((payRunButton('Export final payroll record') as HTMLButtonElement).disabled).toBe(true);
  await act(async () => finish({ final_record: { ...voidedFinalRecordFixture,
    company: { id: 7, name: 'Synthetic correction client' }, pay_period: { ...voidedFinalRecordFixture.pay_period, id: 12 } } }));
  expect(await screen.findByText('$0.00 net')).toBeTruthy();
  expect(screen.getByText('0 checks open · 0 direct deposit')).toBeTruthy();
  expect(screen.getByText('$0.00 outstanding')).toBeTruthy();
  expect(screen.queryByText('$750.00 net')).toBeNull();
  expect(apiMocks.commit).not.toHaveBeenCalled();
});

it('refreshes final payment settlement after the checks callback without relying on a correction token', async () => {
  enableFinalRecord();
  await renderCorrectionRefresh();
  await screen.findByText('0 of 1 reconciled');
  apiMocks.get.mockResolvedValue({ pay_period: correctionOriginal });
  apiMocks.payrollFinalRecord.mockResolvedValueOnce({ final_record: { ...payrollFinalRecordFixture,
    company: { id: 7, name: 'Synthetic correction client' }, pay_period: { ...payrollFinalRecordFixture.pay_period, id: 12 },
    employee_payments: { ...payrollFinalRecordFixture.employee_payments, reconciled_count: 1, outstanding_count: 0 } } });
  fireEvent.click(payRunButton('Saved employee check changed'));
  expect(await screen.findByText('1 of 1 reconciled')).toBeTruthy();
  expect(screen.getByText('0 checks open · 0 direct deposit')).toBeTruthy();
});

it('refreshes final liability totals when the non-employee check observer reports saved state', async () => {
  enableFinalRecord();
  await renderCorrectionRefresh();
  await screen.findByText('$316.50 outstanding');
  // The checks panel's initial load doesn't fetch the final record a second time.
  expect(apiMocks.payrollFinalRecord).toHaveBeenCalledTimes(1);
  apiMocks.payrollFinalRecord.mockResolvedValueOnce({ final_record: { ...payrollFinalRecordFixture,
    company: { id: 7, name: 'Synthetic correction client' }, pay_period: { ...payrollFinalRecordFixture.pay_period, id: 12 },
    liabilities: { ...payrollFinalRecordFixture.liabilities, paid_amount: '316.5', outstanding_amount: '0.0' } } });
  fireEvent.click(payRunButton('Saved liability check changed'));
  expect(await screen.findByText('$316.50 paid')).toBeTruthy();
  expect(screen.getByText('$0.00 outstanding')).toBeTruthy();
  expect(apiMocks.get).not.toHaveBeenCalled();
});

it('invalidates final liability truth after a saved check without requiring a successful check-list reload', async () => {
  enableFinalRecord();
  await renderCorrectionRefresh();
  await screen.findByText('$316.50 outstanding');
  apiMocks.payrollFinalRecord.mockRejectedValueOnce(new Error('Final record reload unavailable'));
  fireEvent.click(payRunButton('Liability saved without a list reload'));
  fireEvent.click(payRunButton('Tab reports'));
  expect((await screen.findByRole('alert')).textContent).toContain('Final record reload unavailable');
  expect(screen.queryByText('$316.50 outstanding')).toBeNull();
  expect((payRunButton('Export final payroll record') as HTMLButtonElement).disabled).toBe(true);
  apiMocks.payrollFinalRecord.mockResolvedValueOnce({ final_record: { ...payrollFinalRecordFixture,
    company: { id: 7, name: 'Synthetic correction client' }, pay_period: { ...payrollFinalRecordFixture.pay_period, id: 12 },
    liabilities: { ...payrollFinalRecordFixture.liabilities, paid_amount: '316.5', outstanding_amount: '0.0' } } });
  fireEvent.click(payRunButton('Reload final payroll record'));
  expect(await screen.findByText('$316.50 paid')).toBeTruthy();
  expect(apiMocks.get).not.toHaveBeenCalled();
  expect(apiMocks.commit).not.toHaveBeenCalled();
});

it('reloads saved instruments, journal liabilities and source history after a partial correction response', async () => {
  await renderCorrectionRefresh();
  expect(screen.getByTestId('saved-instrument-state').textContent).toBe('Assigned');
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: { status: 'reversed', postings: [{}, {}] } });
  let resolve!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.get.mockImplementationOnce(() => new Promise(success => { resolve = success; }));
  fireEvent.click(payRunButton('Finish correction'));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledExactlyOnceWith(12));
  expect(within(screen.getByLabelText('Pay run identity')).getByText('Voided', { selector: 'span' })).toBeTruthy();
  await act(async () => resolve({ pay_period: correctionCanonical }));
  expect(await screen.findByText('Canonical voided instruments and history')).toBeTruthy();
  expect(screen.getByTestId('saved-instrument-state').textContent).toBe('Voided');
  expect(screen.getByTestId('saved-liability-state').textContent).toBe('reversed:2');
  expect(screen.getByTestId('processing-check-list-refresh-token').textContent).toBe('1');
  for (const id of ['source-cockpit-revision', 'source-holds-revision', 'source-reconciliation-revision']) {
    expect(screen.getByTestId(id).getAttribute('data-revision')).toBe('1');
  }
  expect(apiMocks.commit).not.toHaveBeenCalled();
});

it.each(['Other run', 'Other company'])('ignores a late correction response after switching to %s', async label => {
  await renderCorrectionRefresh();
  const oldCallback = componentMocks.correctionCallback.mock.calls.at(-1)![0] as (updated: PayPeriod) => void;
  const other = { ...correctionOriginal, id: label === 'Other run' ? 13 : 12, company_id: label === 'Other company' ? 8 : 7, notes: 'Different active scope' };
  apiMocks.get.mockResolvedValue({ pay_period: other });
  fireEvent.click(payRunButton(label));
  await screen.findByText('Different active scope');
  const calls = apiMocks.get.mock.calls.length;
  act(() => oldCallback(correctionCanonical));
  expect(apiMocks.get.mock.calls.length).toBe(calls);
  expect(screen.getByText('Different active scope')).toBeTruthy();
  expect(screen.queryByText('Canonical voided instruments and history')).toBeNull();
});

it('does not apply a pending correction reload after navigating to another run', async () => {
  await renderCorrectionRefresh();
  let resolve!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.get.mockImplementationOnce(() => new Promise(success => { resolve = success; }));
  fireEvent.click(payRunButton('Finish correction'));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  apiMocks.get.mockResolvedValue({ pay_period: { ...correctionOriginal, id: 13, notes: 'New run remains current' } });
  fireEvent.click(payRunButton('Other run'));
  await screen.findByText('New run remains current');
  await act(async () => resolve({ pay_period: correctionCanonical }));
  expect(screen.getByText('New run remains current')).toBeTruthy();
  expect(screen.queryByText('Canonical voided instruments and history')).toBeNull();
});


async function renderRefreshNavigation() {
  vi.clearAllMocks();
  const original = { ...correctionOriginal, status: 'approved' as const };
  apiMocks.get.mockResolvedValue({ pay_period: { ...original, id: 13, notes: 'New active refresh scope' } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  function Page() {
    const navigate = useNavigate();
    const [refreshToken, setRefreshToken] = useState(0);
    return <><button onClick={() => setRefreshToken(token => token + 1)}>Sibling refresh</button>
      <button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Next refresh run</button>
      <button onClick={() => navigate('/companies/8/pay-runs/12/work')}>Next refresh company</button>
      <PayPeriodDetail initialPayPeriod={original} refreshToken={refreshToken} /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} /></Routes></MemoryRouter>);
  await screen.findByRole('button', { name: 'Refresh current setup' });
  return original;
}

function submitRefreshNavigation() {
  fireEvent.click(payRunButton('Refresh current setup'));
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Refresh and recalculate' }));
  const reason = screen.queryByLabelText('Reason for calculating without imported hours');
  if (reason) {
    fireEvent.change(reason, { target: { value: 'Manually verified hours for this synthetic payroll.' } });
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('checkbox'));
    fireEvent.click(payRunButton('Calculate without imported hours'));
  }
}

it.each(['run', 'company'])('does not reload the old run or clear a new busy refresh after a deferred POST and %s navigation', async scope => {
  const original = await renderRefreshNavigation();
  let finishOld!: (value: unknown) => void;
  let finishNew!: (value: unknown) => void;
  apiMocks.refreshSetup.mockImplementationOnce(() => new Promise(resolve => { finishOld = resolve; }))
    .mockImplementationOnce(() => new Promise(resolve => { finishNew = resolve; }));
  submitRefreshNavigation();
  const next = { ...original, id: scope === 'run' ? 13 : 12, company_id: scope === 'company' ? 8 : 7, notes: 'New active refresh scope' };
  apiMocks.get.mockResolvedValue({ pay_period: next });
  fireEvent.click(payRunButton(scope === 'run' ? 'Next refresh run' : 'Next refresh company'));
  await screen.findByText('New active refresh scope');
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect((payRunButton('Refresh current setup') as HTMLButtonElement).disabled).toBe(false);
  submitRefreshNavigation();
  const calls = apiMocks.get.mock.calls.length;
  await act(async () => finishOld({ results: { success: [], skipped: [], errors: [{ employee_id: 30, error: 'Old run failure must stay behind.' }] } }));
  expect(apiMocks.get.mock.calls.length).toBe(calls);
  expect(screen.queryByText('Old run failure must stay behind.')).toBeNull();
  expect(screen.getByText('New active refresh scope')).toBeTruthy();
  expect((within(screen.getByRole('dialog', { name: 'Refresh current setup' })).getByRole('button', { name: 'Refreshing…' }) as HTMLButtonElement).disabled).toBe(true);
  await act(async () => finishNew({ results: { success: [], skipped: [], errors: [] } }));
  await screen.findByText(/Current setup applied to the saved employees and inputs/);
});

it('does not add old refresh outcome feedback after its deferred canonical GET and navigation', async () => {
  const original = await renderRefreshNavigation();
  let finishGet!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.refreshSetup.mockResolvedValue({ results: { success: [], skipped: [], errors: [{ employee_id: 30, error: 'Prior run reload error.' }] } });
  apiMocks.get.mockImplementationOnce(() => new Promise(resolve => { finishGet = resolve; }));
  submitRefreshNavigation();
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  apiMocks.get.mockResolvedValue({ pay_period: { ...original, id: 13, notes: 'New active refresh scope' } });
  fireEvent.click(payRunButton('Next refresh run'));
  await screen.findByText('New active refresh scope');
  await act(async () => finishGet({ pay_period: { ...original, notes: 'Old canonical refresh result' } }));
  expect(screen.getByText('New active refresh scope')).toBeTruthy();
  expect(screen.queryByText('Prior run reload error.')).toBeNull();
  expect(screen.queryByText('1 employee needs attention after refreshing setup.')).toBeNull();
  expect(screen.queryByText('Old canonical refresh result')).toBeNull();
});

it('keeps a late refresh POST rejection out of the new run', async () => {
  await renderRefreshNavigation();
  let reject!: (error: Error) => void;
  apiMocks.refreshSetup.mockImplementationOnce(() => new Promise((_resolve, failure) => { reject = failure; }));
  submitRefreshNavigation();
  fireEvent.click(payRunButton('Next refresh run'));
  await screen.findByText('New active refresh scope');
  await act(async () => reject(new Error('Old refresh request was rejected.')));
  expect(screen.queryByText('Old refresh request was rejected.')).toBeNull();
  expect(screen.getByText('New active refresh scope')).toBeTruthy();
});

it('allows approval with a calculated linked payment and an unrelated standalone deduction', async () => {
  await renderLoanWorksheet('calculated', undefined, 340, undefined, 40, 300);
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(false);
});

it('allows a separate standalone deduction when the named repayment is explicitly skipped', async () => {
  await renderLoanWorksheet('calculated', undefined, 40, undefined, 40, 0, 0);
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(false);
});

it('blocks approval when a standalone deduction has replaced the due named repayment', async () => {
  await renderLoanWorksheet('calculated', undefined, 40, undefined, 40);
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
});

it('keeps a missing linked repayment warning after unrelated edits to a saved positive override', async () => {
  const card = await renderLoanWorksheet('calculated', undefined, 40, undefined, 40, 0, 300);
  expect(within(document.getElementById('payroll-loan-inputs')!).getByText(/Clear the standalone one-time deduction/)).toBeTruthy();
  fireEvent.change(within(card!).getByLabelText('Regular hours'), { target: { value: '81' } });
  expect(within(document.getElementById('payroll-loan-inputs')!).getByText(/Clear the standalone one-time deduction/)).toBeTruthy();
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment amount'), { target: { value: '200' } });
  expect(within(document.getElementById('payroll-loan-inputs')!).queryByText(/Clear the standalone one-time deduction/)).toBeNull();
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
});

it('saves both named and standalone amounts through worksheet recalculation', async () => {
  await renderLoanWorksheet('calculated', undefined, 340, undefined, 40, 300, 300);
  fireEvent.click(payRunButton('Recalculate'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].named_loan_payments).toEqual({ '30': { '2': { mode: 'override', amount: 300 } } });
  expect(apiMocks.runPayroll.mock.calls[0][1].loan_deductions).toEqual({ '30': 40 });
});

it('updates the separate-deduction warning for a staged zero skip while requiring recalculation', async () => {
  const card = await renderLoanWorksheet('calculated', undefined, 40, undefined, 40);
  expect(within(document.getElementById('payroll-loan-inputs')!).getByText(/Clear the standalone one-time deduction/)).toBeTruthy();
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment choice'), { target: { value: 'override' } });
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment amount'), { target: { value: '0' } });
  fireEvent.change(within(card!).getByLabelText('Standalone one-time deduction'), { target: { value: '40' } });
  expect(within(document.getElementById('payroll-loan-inputs')!).queryByText(/Clear the standalone one-time deduction/)).toBeNull();
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
});

it('accepts a staged positive linked request alongside a separate amount without warning to clear it', async () => {
  const card = await renderLoanWorksheet('calculated', undefined, 40, undefined, 40);
  fireEvent.change(within(card!).getByLabelText('Employee Loan repayment choice'), { target: { value: 'override' } });
  fireEvent.change(within(card!).getByLabelText('Standalone one-time deduction'), { target: { value: '40' } });
  expect(within(document.getElementById('payroll-loan-inputs')!).queryByText(/Clear the standalone one-time deduction/)).toBeNull();
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
});

it.each(['mobile', 'desktop'])('retains both imported earning buckets and captured rates on the %s worksheet and calculate request', async surface => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 99, pay_frequency: 'semimonthly', status: 'active', wage_rates: [{ id: 1, label: 'Current profile', rate: 99, is_primary: true, active: true }] } as unknown as Employee;
  const buckets = [
    { employee_wage_rate_id: 1, source_bucket_key: 'carry', label: 'Carryover Oct10', rate: 10, regular_hours: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: true, active: true },
    { employee_wage_rate_id: 1, source_bucket_key: 'current', label: 'Current Oct20', rate: 25, regular_hours: 2, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: false, active: true },
  ];
  const item = { id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 25, hours_worked: 6, overtime_hours: 0, gross_pay: 90, net_pay: 83.11, import_source: 'time_tracking:custom:1:BATCH', wage_rate_hours: buckets };
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'adjustment', includes_recurring_items: false, includes_base_salary: false, payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  const entry = surface === 'mobile' ? screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' }) : screen.getAllByRole('row').find(row => within(row).queryByRole('link', { name: 'Ana Cruz' }))!;
  expect(within(entry).getAllByText(/Carryover Oct10/).length).toBeGreaterThan(0);
  expect(within(entry).getAllByText(/Current Oct20/).length).toBeGreaterThan(0);
  expect(within(entry).queryByText('$99.00/hr')).toBeNull();
  const hourInputs = within(entry).getAllByRole('textbox').filter(input => ['4', '2'].includes((input as HTMLInputElement).value));
  expect(hourInputs.length).toBe(2);
  expect(hourInputs.every(input => (input as HTMLInputElement).disabled)).toBe(true);
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual({ regular: 6, overtime: 0, wage_rates: buckets });
});

it.each([25, 10])('describes retained earning entries accurately when one wage ID captured $%i and $25 rates', async carryRate => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 25, status: 'active' } as Employee;
  const buckets = [
    { employee_wage_rate_id: 1, source_bucket_key: 'carry', label: 'Carryover Nov2', rate: carryRate, regular_hours: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: true, active: true },
    { employee_wage_rate_id: 1, source_bucket_key: 'current', label: 'Current Nov16', rate: 25, regular_hours: 2, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: false, active: true },
  ];
  const originalBuckets = JSON.stringify(buckets);
  const gross = carryRate * 4 + 50;
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 25,
    hours_worked: 6, overtime_hours: 0, gross_pay: gross, net_pay: gross - 10, wage_rate_hours: buckets };
  const period = { ...initialPayPeriod, payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('checkbox', { name: 'Show tax detail' }));
  const badge = await screen.findByText('Multiple earnings');
  const row = badge.closest('tr')!;
  const mobile = screen.getByRole('region', { name: 'Payroll result for Ana Cruz' });
  for (const container of [row, mobile]) {
    expect(within(container).getAllByText(/Carryover Nov2/).length).toBeGreaterThan(0);
    expect(within(container).getAllByText(/Current Nov16/).length).toBeGreaterThan(0);
    expect(within(container).getByText(`$${gross.toFixed(2)}`)).toBeTruthy();
  }
  expect(within(row).getAllByText('$25.00/hr').length).toBe(carryRate === 25 ? 2 : 1);
  if (carryRate !== 25) expect(within(row).getByText('$10.00/hr')).toBeTruthy();
  expect(screen.queryByText('Multi-rate')).toBeNull();
  expect(JSON.stringify(buckets)).toBe(originalBuckets);
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it.each(['mobile', 'desktop'])('calculates unchanged signed captured buckets and displays their recorded context on %s', async surface => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 99, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const buckets = [6, -1].map((hours, index) => ({ employee_wage_rate_id: 1, source_bucket_key: `bucket-${index}`, label: 'Regular', rate: 25,
    regular_hours: hours, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: true, active: true,
    source_lines: [{ source_time_entry_id: `line-${index}`, line_key: 'REG', source_time_entry_version: 1,
      source_kind: index === 0 ? 'current' : 'correction', original_work_date: index === 0 ? '2026-10-20' : '2026-10-10', total_hours: hours, regular_hours: hours, overtime_hours: 0 }] }));
  const item = { id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 25, hours_worked: 5, overtime_hours: 0, gross_pay: 125, net_pay: 115.44,
    import_source: 'time_tracking:custom:1:BATCH', wage_rate_hours: buckets };
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'adjustment', includes_recurring_items: false, includes_base_salary: false, payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  const entry = surface === 'mobile' ? screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' }) : screen.getAllByRole('row').find(row => within(row).queryByRole('link', { name: 'Ana Cruz' }))!;
  expect(within(entry).getAllByText('Current-period hours · Oct 20, 2026').length).toBeGreaterThan(0);
  expect(within(entry).getAllByText('Correction · Oct 10, 2026').length).toBeGreaterThan(0);
  expect(within(entry).getByRole('textbox', { name: 'Regular hours for Ana Cruz · Regular · Current-period hours · Oct 20, 2026' })).toHaveProperty('disabled', true);
  expect(within(entry).getByRole('textbox', { name: 'Overtime hours for Ana Cruz · Regular · Correction · Oct 10, 2026' })).toHaveProperty('disabled', true);
  const signedInput = within(entry).getByRole('textbox', { name: 'Regular hours for Ana Cruz · Regular · Correction · Oct 10, 2026' }) as HTMLInputElement;
  expect(signedInput.disabled).toBe(true);
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual({ regular: 5, overtime: 0, wage_rates: buckets });
  expect(screen.queryByText('Hours must be between 0 and 200 per period')).toBeNull();
});

it.each([false, true])('shows committed legacy imports with server correction hold %s without inventing missing evidence', async (held): Promise<void> => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly',
    pay_rate: 99, pay_frequency: 'semimonthly', status: 'active' } as Employee;
  const reason = 'Review retained original pay basis before recalculation.';
  const historicalWarning = 'Historical workweek evidence requires review.';
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 25,
    hours_worked: 3, overtime_hours: 0, gross_pay: 75, total_deductions: 5.74, net_pay: 69.26,
    withholding_tax: 0, additional_withholding: 0, import_source: 'time_tracking:custom:1:LEGACY',
    correction_pay_basis_hold: held ? { reason } : null };
  const period = { ...initialPayPeriod, cycle: 'regular', payroll_items: [item], compliance_warnings: [historicalWarning] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByRole('button', { name: 'Details' });
  const totals = screen.getByRole('region', { name: 'Saved payroll totals' });
  for (const label of held ? ['Saved gross pay', 'Saved deductions', 'Saved net pay', 'Saved DRT deposit']
    : ['Gross pay', 'Total deductions', 'Net pay', 'DRT deposit']) {
    expect(within(totals).getByText(label)).toBeTruthy();
  }
  expect(within(totals).getByText('$75.00')).toBeTruthy();
  expect(within(totals).getByText('$5.74')).toBeTruthy();
  expect(within(totals).getByText('$69.26')).toBeTruthy();
  expect(Boolean(within(totals).queryByText(/held correction records/))).toBe(held);
  expect(Boolean(screen.queryAllByText((text): boolean => text.includes(reason)).length)).toBe(held);
  expect(screen.queryByText(/Retained Source earning evidence is unavailable/)).toBeNull();
  expect(screen.getByText(historicalWarning, { exact: false })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Calculate Payroll' })).toBeNull();
  expect(screen.queryAllByRole('button', { name: 'Recalculate' })).toHaveLength(0);
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it.each(['draft', 'calculated', 'committed'])('shows retained correction holds and saved amounts without current salary forecasts in %s', async (status): Promise<void> => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'salary', salary_type: 'annual', pay_rate: 52000, pay_frequency: 'semimonthly', status: 'active' } as Employee;
  const reason = 'Review original payroll evidence: retained hourly pay basis differs from current salary setup.';
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', pay_rate: 25, hours_worked: 3, overtime_hours: 0,
    gross_pay: 75, net_pay: 69.26, timekeeping_source: 'correction_reference', correction_pay_basis_hold: { reason } };
  const period = { ...initialPayPeriod, status, run_purpose: 'correction', includes_base_salary: true, includes_recurring_items: false, payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByText('Saved gross pay');
  await waitFor(() => expect(screen.getAllByText(text => text.includes(reason)).length).toBeGreaterThan(0));
  expect(screen.queryByText('$1.04/period')).toBeNull();
  expect(screen.queryByText('$2,166.67/period')).toBeNull();
  expect(screen.getAllByText('$75.00').length).toBeGreaterThan(0);
  if (status !== 'committed') {
    const mobile = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
    expect(within(mobile).getByText(reason)).toBeTruthy();
    const row = screen.getAllByRole('row').find(row => within(row).queryByRole('link', { name: 'Ana Cruz' }) && within(row).queryByText(reason))!;
    expect(within(row).getByText('Retained pay basis · review required')).toBeTruthy();
    const calculate = payRunButton(status === 'draft' ? 'Calculate Payroll' : 'Recalculate') as HTMLButtonElement;
    expect(calculate.disabled).toBe(true);
    fireEvent.click(calculate);
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
    if (status === 'calculated') expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  } else {
    expect(screen.getAllByRole('button', { name: 'Details' }).length).toBeGreaterThan(0);
    expect(screen.queryAllByRole('button', { name: 'Recalculate' })).toHaveLength(0);
  }
});

it.each([
  { status: 'draft', shape: 'changed basis' },
  { status: 'calculated', shape: 'changed basis' },
  { status: 'draft', shape: 'missing legacy buckets' },
  { status: 'calculated', shape: 'missing legacy buckets' },
])('holds $status imported $shape without synthesizing profile rates or new salary forecasts', async ({ status, shape }): Promise<void> => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: shape === 'changed basis' ? 'salary' : 'hourly',
    salary_type: 'annual', pay_rate: shape === 'changed basis' ? 52000 : 99, pay_frequency: 'semimonthly', status: 'active',
    wage_rates: [{ id: 1, label: 'Current primary profile', rate: 99, is_primary: true, active: true },
      { id: 2, label: 'Current secondary profile', rate: 150, is_primary: false, active: true }] } as unknown as Employee;
  const item = { id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 25, hours_worked: 3, overtime_hours: 0, gross_pay: 75, net_pay: 69.26,
    import_source: 'time_tracking:custom:1:BATCH', wage_rate_hours: shape === 'changed basis' ? [{ employee_wage_rate_id: 1, label: 'Retained regular', rate: 25,
      source_bucket_key: 'retained', regular_hours: 3, overtime_hours: 0, holiday_hours: 0, pto_hours: 0 }] : [] };
  const period = { ...initialPayPeriod, status, run_purpose: 'adjustment', includes_base_salary: true, includes_recurring_items: false, payroll_items: [item] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  const mobile = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect(within(mobile).getByText('Retained pay basis · review required')).toBeTruthy();
  const reason = shape === 'changed basis' ? /Retained Source pay basis differs/ : /Retained Source earning evidence is unavailable/;
  expect(within(mobile).getByText(reason)).toBeTruthy();
  const row = screen.getAllByRole('row').find(candidate => within(candidate).queryByRole('link', { name: 'Ana Cruz' }))!;
  expect(within(row).getByText(reason)).toBeTruthy();
  expect(within(row).getByText('$75.00')).toBeTruthy();
  expect(screen.queryByText('$1.04/period')).toBeNull();
  expect(screen.queryByText('Current primary profile')).toBeNull();
  expect(screen.queryByText('Current secondary profile')).toBeNull();
  expect(screen.getByText('Saved gross pay')).toBeTruthy();
  expect(screen.getByText(/held correction records/)).toBeTruthy();
  const calculate = payRunButton(status === 'draft' ? 'Calculate Payroll' : 'Recalculate');
  expect((calculate as HTMLButtonElement).disabled).toBe(true);
  fireEvent.click(calculate);
  if (status === 'calculated') expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it.each(['resolve', 'reject'])('retains a newer same-run reload when the setup GET is superseded then %s', async completion => {
  const original = await renderRefreshNavigation();
  let finish!: (value: { pay_period: PayPeriod }) => void;
  let reject!: (error: Error) => void;
  apiMocks.refreshSetup.mockResolvedValue({ results: { success: [], skipped: [], errors: [] } });
  apiMocks.get.mockImplementationOnce(() => new Promise((resolve, failure) => { finish = resolve; reject = failure; }));
  submitRefreshNavigation();
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  apiMocks.get.mockResolvedValue({ pay_period: { ...original, status: 'calculated', notes: 'Latest same-run payroll' } });
  fireEvent.click(payRunButton('Sibling refresh'));
  await screen.findByText('Latest same-run payroll');
  await act(async () => completion === 'resolve'
    ? finish({ pay_period: { ...original, notes: 'Old canonical setup' } })
    : reject(new Error('Old setup GET failed')));
  expect(screen.getByText('Latest same-run payroll')).toBeTruthy();
  expect(screen.queryByText(/Setup changed, but the updated payroll could not load/)).toBeNull();
  expect(screen.queryByText(/Current setup applied to the saved employees/)).toBeNull();
  expect(screen.queryByText('Old setup GET failed')).toBeNull();
});

it('rejects the saved-payment callback when the current canonical reload fails', async () => {
  await renderRefreshNavigation();
  apiMocks.get.mockRejectedValueOnce(new Error('Saved method read failed'));
  const callback = componentMocks.paymentMethodSaved.mock.calls.at(-1)![0] as () => Promise<void>;
  await act(async () => { await expect(callback()).rejects.toThrow('Saved payment method could not refresh.'); });
  expect(await screen.findByText('Saved method read failed')).toBeTruthy();
});

it('retains saved-import context, blocks stale approval/commit and retries canonical payroll without reapplying', async () => {
  const original = await renderRefreshNavigation();
  const callback = componentMocks.timeTrackingImport.mock.calls.at(-1)![0].onImportComplete as () => Promise<boolean>;
  apiMocks.get.mockRejectedValueOnce(new Error('Saved source payroll read unavailable'));
  await act(async () => { expect(await callback()).toBe(false); });
  expect(await screen.findByText(/Your changes were saved, but the current payroll could not load/)).toBeTruthy();
  expect((payRunButton('Commit') as HTMLButtonElement).disabled).toBe(true);
  expect(screen.queryByRole('button', { name: 'Refresh current setup' })).toBeNull();
  expect(apiMocks.commit).not.toHaveBeenCalled();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  apiMocks.get.mockResolvedValue({ pay_period: { ...original, status: 'calculated', notes: 'Canonical saved source hours' } });
  fireEvent.click(payRunButton('Reload saved payroll'));
  await screen.findByText('Canonical saved source hours');
  expect(screen.queryByText(/What you saved isn't on this page yet/)).toBeNull();
  expect(screen.queryByText(/Your changes were saved, but the current payroll could not load/)).toBeNull();
  expect((payRunButton('Refresh current setup') as HTMLButtonElement).disabled).toBe(false);
  expect(apiMocks.commit).not.toHaveBeenCalled();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it('accepts a newer successful canonical read when the saved-import reload is superseded', async () => {
  const original = await renderRefreshNavigation();
  let finish!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.get.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
  const callback = componentMocks.timeTrackingImport.mock.calls.at(-1)![0].onImportComplete as () => Promise<boolean>;
  let pending!: Promise<boolean>;
  act(() => { pending = callback(); });
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  apiMocks.get.mockResolvedValue({ pay_period: { ...original, status: 'calculated', notes: 'Fresh canonical imported payroll' } });
  fireEvent.click(payRunButton('Sibling refresh'));
  await screen.findByText('Fresh canonical imported payroll');
  await act(async () => { finish({ pay_period: original }); expect(await pending).toBe(true); });
  expect(screen.getByText('Fresh canonical imported payroll')).toBeTruthy();
  expect(screen.queryByText(/Your changes were saved, but the current payroll could not load/)).toBeNull();
  expect(screen.queryByText(/What you saved isn't on this page yet/)).toBeNull();
});

it('requires the saved-import worksheet before clearing the hold and preserves saved field, loan and retirement context', async () => {
  const field = { id: 8, company_id: 7, name: 'Retained allowance', kind: 'addition', tax_treatment: 'taxable_addition', category: 'allowance', amount_type: 'fixed', default_amount: 75, active: true, show_in_payroll_grid: true, sort_order: 0 };
  const extras = { fields: [field], assignments: [{ employee_id: 30, payroll_field_definition_id: 8, amount_type: 'fixed', assigned_amount: 75, default_amount: 75, suggested_amount: 75, requested_amount: 75, editable: true, overridden: true }],
    retained_manual_entries: [{ employee_id: 30, field_id: 9, label: 'Retained 401(k)', requested_amount: 50, applied_amount: 50, source: 'manual' }] };
  const card = await renderLoanWorksheet('calculated', undefined, 300, undefined, 0, 300, 300, extras);
  const fieldInput = within(card!).getByLabelText('Retained allowance') as HTMLInputElement;
  fireEvent.change(fieldInput, { target: { value: '88' } });
  fireEvent.blur(fieldInput);
  const loanInput = within(card!).getByLabelText('Employee Loan repayment amount') as HTMLInputElement;
  fireEvent.change(loanInput, { target: { value: '125' } });
  const callback = componentMocks.timeTrackingImport.mock.calls.at(-1)![0].onImportComplete as () => Promise<boolean>;
  apiMocks.payrollFieldInputs.mockRejectedValueOnce(new Error('Worksheet unavailable'));
  await act(async () => { expect(await callback()).toBe(false); });
  expect(await screen.findByText(/Your changes were saved, but the current payroll could not load/)).toBeTruthy();
  expect((payRunButton('Recalculate') as HTMLButtonElement).disabled).toBe(true);
  expect((payRunButton('Approve') as HTMLButtonElement).disabled).toBe(true);
  expect(screen.getAllByText('Retained allowance').length).toBeGreaterThan(0);
  expect((within(screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' })).getByLabelText('Retained allowance') as HTMLInputElement).value).toBe('88.00');
  expect((within(screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' })).getByLabelText('Employee Loan repayment amount') as HTMLInputElement).value).toBe('125.00');
  expect(within(screen.getByRole('region', { name: 'Retained manual retirement entries' })).getByText(/Retained 401\(k\).*requested \$50.00, applied \$50.00/)).toBeTruthy();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  fireEvent.click(payRunButton('Reload saved payroll'));
  await waitFor(() => expect(screen.queryByText(/Your changes were saved, but the current payroll could not load/)).toBeNull());
  expect((payRunButton('Recalculate') as HTMLButtonElement).disabled).toBe(false);
  expect((within(screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' })).getByLabelText('Retained allowance') as HTMLInputElement).value).toBe('75.00');
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it('keeps the saved-import hold when a newer superseding read fails its required worksheet', async () => {
  const original = await renderRefreshNavigation();
  let finish!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.get.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
  apiMocks.payrollFieldInputs.mockResolvedValueOnce({ payroll_field_inputs: { fields: [], assignments: [] } })
    .mockRejectedValueOnce(new Error('Newer required worksheet unavailable'));
  const callback = componentMocks.timeTrackingImport.mock.calls.at(-1)![0].onImportComplete as () => Promise<boolean>;
  let pending!: Promise<boolean>;
  act(() => { pending = callback(); });
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  apiMocks.get.mockResolvedValue({ pay_period: { ...original, status: 'calculated', notes: 'Incomplete newer read' } });
  fireEvent.click(payRunButton('Sibling refresh'));
  await screen.findByText('Saved payroll worksheet could not load: Newer required worksheet unavailable');
  await act(async () => { finish({ pay_period: original }); expect(await pending).toBe(false); });
  expect(screen.queryByText('Incomplete newer read')).toBeNull();
  expect((payRunButton('Commit') as HTMLButtonElement).disabled).toBe(true);
  expect(screen.queryByRole('button', { name: 'Refresh current setup' })).toBeNull();
  fireEvent.click(payRunButton('Reload saved payroll'));
  await screen.findByText('Incomplete newer read');
  expect(screen.queryByText(/What you saved isn't on this page yet/)).toBeNull();
  expect(apiMocks.commit).not.toHaveBeenCalled();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it('names each ordinary regular and overtime hours input for its employee on phone cards and desktop rows', async () => {
  await renderLoanWorksheet('draft');
  const regular = screen.getAllByRole('textbox', { name: 'Regular hours for Ana Cruz' });
  const overtime = screen.getAllByRole('textbox', { name: 'Overtime hours for Ana Cruz' });
  expect(regular).toHaveLength(2);
  expect(overtime).toHaveLength(2);
  expect(regular.every(input => (input as HTMLInputElement).value === '80.3')).toBe(true);
  expect(overtime.every(input => (input as HTMLInputElement).value === '14')).toBe(true);
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});


it('submits initial server roster defaults alongside connected hourly items without selecting other employees', async () => {
  vi.clearAllMocks();
  const period = { ...initialPayPeriod, status: 'draft', cycle: 'regular', includes_base_salary: true,
    default_employee_ids: [30, 31], payroll_items: [{ id: 101, employee_id: 30, employee_name: 'Ben Imported', employment_type: 'hourly', hours_worked: 4, overtime_hours: 0, pay_rate: 25 }] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [
    { id: 30, first_name: 'Ben', last_name: 'Imported', employment_type: 'hourly', pay_rate: 25 },
    { id: 31, first_name: 'Dana', last_name: 'Salary', employment_type: 'salary', salary_type: 'annual', pay_rate: 52000, pay_frequency: 'biweekly' },
    { id: 32, first_name: 'Not', last_name: 'Selected', employment_type: 'hourly', pay_rate: 25 },
  ], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await findPayRunButton('Calculate Payroll');
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].employee_ids.sort()).toEqual([30, 31]);
});

it('honors a server default roster on an empty regular draft without expanding to every employee', async () => {
  vi.clearAllMocks();
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'regular', cycle: 'regular',
    includes_base_salary: false, default_employee_ids: [30], payroll_items: [] } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [
    { id: 30, first_name: 'Ben', last_name: 'Hourly', employment_type: 'hourly', pay_rate: 25 },
    { id: 31, first_name: 'Dana', last_name: 'Salary', employment_type: 'salary', pay_rate: 52000 },
  ], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await findPayRunButton('Calculate Payroll'));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].employee_ids).toEqual([30]);
});

it('keeps whole-period AIRE readiness out of a selected-only adjustment', async () => {
  vi.clearAllMocks();
  const period = { ...initialPayPeriod, run_purpose: 'adjustment', time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByText('Manual adjustment · selected employees only');
  expect(screen.queryByTestId('source-cockpit-revision')).toBeNull();
  expect(screen.getByTestId('source-reconciliation-revision')).toBeTruthy();
});

async function calculateWithCoverage(): Promise<void> {
  fireEvent.click(payRunButton('Calculate Payroll'));
  const reason = screen.queryByLabelText('Reason for calculating without imported hours');
  if (!reason) return;
  fireEvent.change(reason, { target: { value: 'Manually verified hours for this synthetic payroll.' } });
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('checkbox'));
  fireEvent.click(payRunButton('Calculate without imported hours'));
}

it('requires a reason and acknowledgement for a scheduled connected run before import, then calculates the saved salary roster', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'salary', salary_type: 'per_period', pay_rate: 1000, pay_frequency: 'semimonthly', status: 'active' } as Employee;
  const period = { ...initialPayPeriod, status: 'draft', cycle: 'regular', includes_base_salary: true, default_employee_ids: [30],
    time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: { ...sourceCalendar, cutoff_at: '2026-09-22T07:00:00Z', finalized_batch: null, cutoff_state: 'cutoff_due' } } } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated', payroll_items: [] }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await findPayRunButton('Review & add hours');
  expect(within(document.querySelector('section[aria-label="Payroll processing actions"]') as HTMLElement).getByRole('button', { name: 'Review & add hours' }).className).toContain('bg-primary-700');
  expect((payRunButton('Calculate Payroll') as HTMLButtonElement).disabled).toBe(true);
  fireEvent.click(payRunButton('Review source coverage'));
  const dialog = await screen.findByRole('dialog');
  const calculate = within(dialog).getByRole('button', { name: 'Calculate without imported hours' }) as HTMLButtonElement;
  expect(calculate.disabled).toBe(true);
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  fireEvent.change(within(dialog).getByLabelText('Reason for calculating without imported hours'), { target: { value: 'Salary-only run; hourly time will be paid in the next run.' } });
  expect(calculate.disabled).toBe(true);
  fireEvent.click(within(dialog).getByRole('checkbox'));
  fireEvent.click(calculate);
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledOnce());
  expect(apiMocks.runPayroll.mock.calls[0][1]).toMatchObject({ employee_ids: [30], source_coverage_reason: 'Salary-only run; hourly time will be paid in the next run.' });
});


it.each(['draft', 'calculated', 'approved'] as const)('requires fresh coverage acknowledgement for %s setup refresh and resumes its selected scope', async status => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'contractor', pay_rate: 1000, pay_frequency: 'semimonthly', status: 'active' } as Employee;
  const item = { id: 1, employee_id: 30, employment_type: 'contractor', pay_rate: 1000, gross_pay: 1000, net_pay: 1000 };
  const period = { ...initialPayPeriod, status, cycle: 'regular', run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true, payroll_items: [item],
    time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: { ...sourceCalendar, cutoff_at: '2026-09-22T07:00:00Z', finalized_batch: null, cutoff_state: 'cutoff_due' } } } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.get.mockResolvedValue({ pay_period: { ...period, status: 'calculated' } });
  apiMocks.refreshSetup.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Refresh current setup' }));
  fireEvent.click(screen.getByLabelText('Include everyone’s usual deductions and extras'));
  fireEvent.click(payRunButton('Refresh and recalculate'));
  let dialog = screen.getByRole('dialog', { name: 'Calculate without time tracking hours?' });
  let confirm = within(dialog).getByRole('button', { name: 'Calculate without imported hours' }) as HTMLButtonElement;
  expect(apiMocks.refreshSetup).not.toHaveBeenCalled();
  fireEvent.change(within(dialog).getByLabelText('Reason for calculating without imported hours'), { target: { value: 'Manual contractor fee only' } });
  expect(confirm.disabled).toBe(true);
  fireEvent.change(within(dialog).getByLabelText('Reason for calculating without imported hours'), { target: { value: '' } });
  fireEvent.click(within(dialog).getByRole('checkbox'));
  expect(confirm.disabled).toBe(true);
  fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
  expect(apiMocks.refreshSetup).not.toHaveBeenCalled();
  fireEvent.click(payRunButton('Refresh and recalculate'));
  dialog = screen.getByRole('dialog', { name: 'Calculate without time tracking hours?' });
  expect((within(dialog).getByRole('checkbox') as HTMLInputElement).checked).toBe(false);
  expect((within(dialog).getByLabelText('Reason for calculating without imported hours') as HTMLTextAreaElement).value).toBe('');
  confirm = within(dialog).getByRole('button', { name: 'Calculate without imported hours' }) as HTMLButtonElement;
  fireEvent.change(within(dialog).getByLabelText('Reason for calculating without imported hours'), { target: { value: '  Manual contractor fee only  ' } });
  fireEvent.click(within(dialog).getByRole('checkbox'));
  fireEvent.click(confirm);
  await waitFor(() => expect(apiMocks.refreshSetup).toHaveBeenCalledWith(12, {
    includes_recurring_items: false, includes_base_salary: true, source_coverage_reason: 'Manual contractor fee only', source_coverage_acknowledged: true,
  }));
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  expect(await screen.findByText(/Current setup applied to the saved employees/)).toBeTruthy();
  fireEvent.click(payRunButton('Review source coverage'));
  expect(screen.getByRole('dialog', { name: 'Calculate without time tracking hours?' })).toBeTruthy();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it('previews holiday hours and a saved per-period salary override using the same gross values as calculation', async () => {
  vi.clearAllMocks();
  const hourly = { id: 30, company_id: 7, first_name: 'Holiday', last_name: 'Employee', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const salary = { ...hourly, id: 31, first_name: 'Salary', employment_type: 'salary', salary_type: 'per_period', pay_rate: 1000 } as Employee;
  const period = { ...initialPayPeriod, status: 'draft', includes_base_salary: true, includes_recurring_items: false,
    payroll_items: [{ id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 15, hours_worked: 0, overtime_hours: 0, holiday_hours: 8, gross_pay: 0 },
      { id: 2, employee_id: 31, employment_type: 'salary', pay_rate: 1000, salary_override: 725, hours_worked: 0, overtime_hours: 0, gross_pay: 0 }] } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [hourly, salary], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByText('Enter Hours');
  expect(screen.getAllByText('$120.00').length).toBeGreaterThan(0);
  expect(screen.getAllByText('$725.00').length).toBeGreaterThan(0);
  const sort = screen.getByRole('option', { name: 'Est. Gross Low-High' }).closest('select')!;
  fireEvent.change(sort, { target: { value: 'gross:desc' } });
  const salaryRow = screen.getAllByRole('link', { name: 'Salary Employee' }).map(link => link.closest('tr')).find(Boolean)!;
  expect(within(salaryRow.closest('table')!).getAllByRole('link')[0].textContent).toBe('Salary Employee');
  expect(within(salaryRow).getByText('$725.00')).toBeTruthy();
});

// Usability 4a-ii: a bonus run is about amounts, so the amount leads and the page says what comes next.
it('leads a bonus run with the bonus amount, names the worksheet for it and says what comes next', async () => {
  vi.clearAllMocks();
  const worker = { id: 30, company_id: 7, first_name: 'Bonus', last_name: 'Worker', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const period = { ...initialPayPeriod, status: 'draft', run_purpose: 'bonus', includes_base_salary: false, includes_recurring_items: false,
    payroll_items: [{ id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 15, hours_worked: 0, overtime_hours: 0, gross_pay: 0 }] } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [worker], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);

  await screen.findByText('Enter bonus amounts');
  expect(screen.queryByText('Enter Hours')).toBeNull();
  expect(screen.getByText('What comes next')).toBeTruthy();
  expect(screen.getByText(/Choose who gets it/)).toBeTruthy();
  const bonusHead = screen.getByRole('columnheader', { name: 'Bonus this payroll' });
  expect(within(bonusHead.closest('tr')!).getAllByRole('columnheader').map(cell => cell.textContent).slice(0, 2)).toEqual(['Employee', 'Bonus this payroll']);
  expect(screen.queryByRole('button', { name: /Tips & Deductions ✓/ })).toBeNull();
});

it('includes automatic hidden taxable fields in the estimate without adding worksheet controls', async (): Promise<void> => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const period = { ...initialPayPeriod, status: 'draft', includes_recurring_items: true,
    payroll_items: [{ id: 1, employee_id: 30, employment_type: 'hourly', pay_rate: 15, hours_worked: 8, overtime_hours: 0 }] } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [],
    estimate_only_assignments: [{ employee_id: 30, payroll_field_definition_id: 8, amount_type: 'fixed', default_amount: 25, tax_treatment: 'taxable_addition', editable: false }] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  const mobileCard = await screen.findByRole('region', { name: 'Payroll entry for Ana Cruz' });
  expect(within(mobileCard).getByText('Estimated gross: $145.00')).toBeTruthy();
  const row = screen.getAllByRole('link', { name: 'Ana Cruz' }).map(link => link.closest('tr')).find(Boolean)!;
  expect(within(row).getByText('$145.00')).toBeTruthy();
  expect(screen.queryByText('Hidden allowance')).toBeNull();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});


it('keeps staged worksheet values when a delivery-method save refreshes the moved Checks tab', async () => {
  const { field, regular, bonus } = await editPayrollDrafts();
  apiMocks.get.mockResolvedValue({ pay_period: { ...initialPayPeriod, status: 'draft', notes: 'Delivery method saved', time_tracking: { active_source_types: ['aire_services'], linked_aire_records: [], aire_calendar: sourceCalendar } } });
  const callback = componentMocks.paymentMethodSaved.mock.calls.at(-1)![0] as () => Promise<void>;
  await act(async () => callback());
  expect(regular.value).toBe('19');
  expect(bonus.value).toBe('77.00');
  expect(field.value).toBe('888.00');
});


it('counts prepared paper checks separately from direct-deposit stubs in the header', async () => {
  vi.clearAllMocks();
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  const period = { ...initialPayPeriod, payroll_items: [
    { id: 1, employee_id: 30, employee_name: 'Paper Check', employment_type: 'hourly', gross_pay: 100, net_pay: 90, check_status: 'prepared', effective_payment_delivery_method: 'paper_check' },
    { id: 2, employee_id: 31, employee_name: 'Deposit Stub', employment_type: 'hourly', gross_pay: 100, net_pay: 90, check_status: 'prepared', effective_payment_delivery_method: 'direct_deposit' },
  ] } as unknown as PayPeriod;
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  expect(await screen.findByRole('link', { name: '1 check prepared, not issued' })).toBeTruthy();
});


it('reveals actual withholding and FICA fields in phone tax detail', async () => {
  await renderLoanWorksheet('calculated');
  fireEvent.click(screen.getByRole('checkbox', { name: 'Show tax detail' }));
  const result = screen.getByRole('region', { name: /^Payroll result for / });
  for (const label of ['Guam income tax', 'Additional Guam income tax (W-4 4c)', 'Social Security', 'Employee Medicare', 'Employer Medicare']) expect(within(result).getByText(label, { exact: true })).toBeTruthy();
  expect(within(result).getByText('Net pay', { exact: true })).toBeTruthy();
});

it('uses the singular saved employee record count', async () => {
  await renderLoanWorksheet('calculated');
  expect(screen.getByText('1 person paid · Review saved pay')).toBeTruthy();
});

it('opens the completed Hours step from a blocking loan approval reason', async () => {
  await renderLoanWorksheet('calculated', undefined, 0, undefined, 300, 0);
  const hours = document.getElementById('payroll-hours') as HTMLDetailsElement;
  hours.open = false;
  // Said once, beside the one Approve button.
  expect((screen.getByRole('button', { name: 'Approve', hidden: true }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.click(screen.getAllByRole('link', { name: 'Review loan inputs', hidden: true })[0]);
  expect(hours.open).toBe(true);
  expect(document.activeElement?.id).toBe('payroll-loan-inputs');
});

it.each([0, 1])('warns before leaving unsaved draft hours through employee link %s and retains hours on Cancel', async (index) => {
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  try {
    const card = await renderLoanWorksheet('draft');
    const input = within(card!).getByLabelText(/Regular hours/);
    fireEvent.change(input, { target: { value: '17' } });
    fireEvent.click(screen.getAllByRole('link', { name: 'Ana Cruz' })[index]);
    expect(confirm).toHaveBeenCalledWith(expect.stringContaining('unsaved payroll changes'));
    expect((input as HTMLInputElement).value).toBe('17');
    expect(screen.getByRole('region', { name: 'Payroll entry for Ana Cruz' })).toBeTruthy();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  } finally { confirm.mockRestore(); }
});

it.each(['Sidebar Employees', 'Back'])('guards dirty hours through %s, preserving Cancel and honoring Leave', async (link) => {
  const card = await renderLoanWorksheet('draft');
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  try {
    const input = within(card!).getByLabelText(/Regular hours/);
    fireEvent.change(input, { target: { value: '17' } });
    fireEvent.click(screen.getAllByRole('link', { name: link })[0]);
    expect(confirm).toHaveBeenCalledOnce();
    expect((input as HTMLInputElement).value).toBe('17');
    confirm.mockReturnValue(true);
    fireEvent.click(screen.getAllByRole('link', { name: link })[0]);
    await screen.findByText('Left payroll worksheet');
  } finally { confirm.mockRestore(); }
});

it.each([false, true])('refuses calculation with saved hours on a removed/inactive job (removed=%s)', async removed => {
  vi.clearAllMocks();
  const employee = { id: 24, company_id: 7, first_name: 'Mia', last_name: 'Santos', employment_type: 'hourly',
    pay_rate: 15, pay_frequency: 'biweekly', status: 'active', wage_rates: [
      { id: 2, label: 'Server', rate: 15, is_primary: true, active: true },
      ...(removed ? [] : [{ id: 1, label: 'Retired', rate: 10, is_primary: false, active: false }]),
    ] } as Employee;
  const period = { ...initialPayPeriod, status: 'draft', payroll_items: [{ id: 1, employee_id: 24,
    employment_type: 'hourly', pay_rate: 10, hours_worked: 4, overtime_hours: 0, gross_pay: 40, net_pay: 35,
    wage_rate_hours: [{ employee_wage_rate_id: 1, label: 'Retired', rate: 10, regular_hours: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true }],
  }] } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByRole('region', { name: 'Payroll entry for Mia Santos' });
  await calculateWithCoverage();
  expect((await screen.findAllByText(/Saved hours for Mia Santos use an inactive or removed job/)).length).toBeGreaterThan(0);
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});

it('submits the saved legacy job bucket when configured jobs have different labels', async () => {
  vi.clearAllMocks();
  const employee = { id: 24, company_id: 7, first_name: 'Mia', last_name: 'Santos', employment_type: 'hourly',
    pay_rate: 15, pay_frequency: 'biweekly', status: 'active', wage_rates: [
      { id: 1, label: 'New primary', rate: 15, is_primary: true, active: true },
      { id: 2, label: 'Server', rate: 15, is_primary: false, active: true },
    ] } as Employee;
  const legacy = { label: 'Legacy kitchen', rate: 12, regular_hours: 3,
    overtime_hours: 1, holiday_hours: 2, pto_hours: 4, is_primary: false, active: true };
  const period = { ...initialPayPeriod, status: 'draft', payroll_items: [{ id: 1, employee_id: 24,
    employment_type: 'hourly', pay_rate: 12, hours_worked: 3, overtime_hours: 1, holiday_hours: 2, pto_hours: 4,
    gross_pay: 126, net_pay: 110, wage_rate_hours: [legacy],
  }] } as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  await screen.findByRole('region', { name: 'Payroll entry for Mia Santos' });
  await calculateWithCoverage();
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledOnce());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['24'].wage_rates).toContainEqual(legacy);
});

it('clears staff email attestation when the reviewed revision changes', async () => {
  vi.clearAllMocks();
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  const reviewed = { ...initialPayPeriod, status: 'approved',
    payroll_review: { id: 91, revision: 1, status: 'pending', published_at: '2026-11-17', acknowledgement: 'Exact revision' } } as PayPeriod;
  let controller: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
  function AttestationHarness() {
    const result = usePayRunController({ initialPayPeriod: reviewed });
    if (result.status !== 'ready') return null;
    controller = result.sections;
    return <output>{controller.dialogs.clientApprovalConfirmed ? 'confirmed' : 'unconfirmed'}:{controller.dialogs.clientApprovalEvidence}</output>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<AttestationHarness />} /></Routes></MemoryRouter>);
  await screen.findByText('unconfirmed:');
  // The render that shows "unconfirmed:" is the one where the initial load
  // sets the pay period (review id none -> 91). It also schedules the effect
  // that clears the attestation for a new review. findByText can see that
  // render before React has run the effect; the act() below then runs the
  // pending effect after the confirmation, wiping it (CI run 44867811384).
  // Flush pending effects before confirming.
  await act(async () => {});
  act(() => { controller.dialogs.setClientApprovalOpen(true); controller.dialogs.setClientApprovalConfirmed(true); controller.dialogs.setClientApprovalEvidence('Email for revision 1'); });
  expect(screen.getByText('confirmed:Email for revision 1')).toBeTruthy();
  act(() => { controller.dialogs.setPayPeriod(current => current && { ...current, payroll_review: { ...current.payroll_review!, id: 92, revision: 2 } }); });
  await screen.findByText('unconfirmed:');
  expect(apiMocks.recordClientApproval).not.toHaveBeenCalled();
});

it('restores a removed expected-hours employee and keeps inline hours entry enabled through calculation', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Manual', last_name: 'Worker', employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly',
    wage_rates: [{ id: 3, label: 'Regular', rate: 15, is_primary: true, active: true }] } as Employee;
  const field = { id: 4, employee_id: 30, employee_wage_rate_id: 3, wage_rate: '15', label: 'Manual worker hours', kind: 'extra_hours', required: true, allow_none: true, status: 'excluded', value: '0' };
  const period = { ...initialPayPeriod, status: 'calculated', run_purpose: 'regular', excluded_employee_ids: [30],
    excluded_employees: [{ employee_id: 30, name: 'Manual Worker', reason: 'No hours received' }],
    expected_entries: { fields: [field], missing_regulars: [], outstanding: [] } } as unknown as PayPeriod;
  const restored = { ...period, excluded_employee_ids: [], excluded_employees: [], expected_entries: { fields: [{ ...field, status: 'missing' }], missing_regulars: [], outstanding: ['Manual worker hours'] } } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.restoreEmployee.mockResolvedValue({});
  apiMocks.get.mockResolvedValue({ pay_period: restored });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...restored, expected_entries: { ...restored.expected_entries, fields: [{ ...field, status: 'filled', value: '16' }], outstanding: [] } }, results: { success: [], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Add back to this run' }));
  await waitFor(() => expect(apiMocks.restoreEmployee).toHaveBeenCalledWith(12, 30));
  const hours = await screen.findByLabelText('Hours: Manual worker hours');
  await waitFor(() => expect(hours).toHaveProperty('disabled', false));
  fireEvent.change(hours, { target: { value: '16' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save and calculate' }));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledOnce());
  const payload = apiMocks.runPayroll.mock.calls[0][1];
  expect(payload.employee_ids).toContain(30);
  expect(payload.hours['30'].wage_rates).toContainEqual(expect.objectContaining({ employee_wage_rate_id: 3, regular_hours: 16 }));
  expect(await screen.findByText('Manual worker hours · Filled: 16 h')).toBeTruthy();
});

it('treats a row the add-back rebuilt from the import as saved, so hours entry stays enabled and the loan is kept', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Avery', last_name: 'Monroe', employment_type: 'hourly', pay_rate: 35, status: 'active', pay_frequency: 'biweekly',
    wage_rates: [{ id: 3, label: 'Maintenance', rate: 35, is_primary: true, active: true }] } as Employee;
  const field = { id: 4, employee_id: 30, employee_wage_rate_id: 3, wage_rate: '35', label: 'Avery Monroe · maintenance hours', kind: 'extra_hours', required: true, allow_none: true, status: 'excluded', value: '0' };
  const period = { ...initialPayPeriod, status: 'calculated', run_purpose: 'regular', payroll_items: [], excluded_employee_ids: [30],
    excluded_employees: [{ employee_id: 30, name: 'Avery Monroe', reason: 'Removed from pay period' }],
    expected_entries: { fields: [field], missing_regulars: [], outstanding: [] } } as unknown as PayPeriod;
  const restoredItem = { id: 91, employee_id: 30, employee_name: 'Avery Monroe', employment_type: 'hourly', pay_rate: 35, hours_worked: 0, overtime_hours: 0,
    loan_deduction: 0, requested_loan_deduction: 150, reported_tips: 0, tips_paid_out: 0, bonus: 0, gross_pay: 0, net_pay: 0, wage_rate_hours: [], import_source: 'mosa_revel' };
  const restored = { ...period, status: 'draft', payroll_items: [restoredItem], excluded_employee_ids: [], excluded_employees: [],
    expected_entries: { fields: [{ ...field, status: 'missing' }], missing_regulars: [], outstanding: ['Avery Monroe · maintenance hours'] } } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.restoreEmployee.mockResolvedValue({ add_back: { employee_id: 30, employee_name: 'Avery Monroe', restored: [{ kind: 'loan', label: 'Loan', amount: '150.0' }], not_restored: [] } });
  apiMocks.get.mockResolvedValue({ pay_period: restored });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: restored, results: { success: [], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Add back to this run' }));
  // Shown in the row and announced by the mounted live region.
  expect(await screen.findAllByText(/Avery Monroe is back\. Restored from the import: Loan \$150\.00\./)).toHaveLength(2);
  const hours = await screen.findByLabelText('Hours: Avery Monroe · maintenance hours');
  await waitFor(() => expect(hours).toHaveProperty('disabled', false));
  fireEvent.change(hours, { target: { value: '40' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save and calculate' }));
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledOnce());
  const payload = apiMocks.runPayroll.mock.calls[0][1];
  expect(payload.hours['30'].wage_rates).toContainEqual(expect.objectContaining({ employee_wage_rate_id: 3, regular_hours: 40 }));
  expect(payload.loan_deductions?.['30'] ?? 150).toBe(150);
});

it('keeps what was not brought back on screen when the reload after an add-back fails', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Avery', last_name: 'Monroe', employment_type: 'hourly', pay_rate: 35, status: 'active', pay_frequency: 'biweekly',
    wage_rates: [{ id: 3, label: 'Maintenance', rate: 35, is_primary: true, active: true }] } as Employee;
  const field = { id: 4, employee_id: 30, employee_wage_rate_id: 3, wage_rate: '35', label: 'Avery Monroe · maintenance hours', kind: 'extra_hours', required: true, allow_none: true, status: 'excluded', value: '0' };
  const period = { ...initialPayPeriod, status: 'calculated', run_purpose: 'regular', payroll_items: [], excluded_employee_ids: [30],
    excluded_employees: [{ employee_id: 30, name: 'Avery Monroe', reason: 'Removed from pay period' }],
    expected_entries: { fields: [field], missing_regulars: [], outstanding: [] } } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.restoreEmployee.mockResolvedValue({ add_back: { employee_id: 30, employee_name: 'Avery Monroe', restored: [],
    not_restored: [{ key: 'loan', kind: 'loan', label: 'Loan', amount: '150.0', enter_by_hand: true, reason: 'The import was replaced by newer files. Apply the current import review, or enter it by hand. Enter it under Hours → Tips & Deductions.' }] } });
  apiMocks.get.mockRejectedValue(new Error('Network down'));
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Add back to this run' }));
  expect(await screen.findByText('Employee added back, but the run could not reload. Try Add back again to refresh it.')).toBeTruthy();
  expect(screen.getByText(/Loan \$150\.00: The import was replaced by newer files\./)).toBeTruthy();
});

it('keeps the roster add-back notice after the run returns to draft', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Avery', last_name: 'Monroe', employment_type: 'hourly', pay_rate: 35, status: 'active', pay_frequency: 'biweekly' } as Employee;
  const period = { ...initialPayPeriod, status: 'calculated', run_purpose: 'regular', payroll_items: [], excluded_employee_ids: [30],
    excluded_employees: [{ employee_id: 30, name: 'Avery Monroe', reason: 'Removed from pay period' }] } as unknown as PayPeriod;
  const restoredItem = { id: 91, employee_id: 30, employee_name: 'Avery Monroe', employment_type: 'hourly', pay_rate: 35, hours_worked: 0, overtime_hours: 0,
    loan_deduction: 0, requested_loan_deduction: 150, gross_pay: 0, net_pay: 0, wage_rate_hours: [], import_source: 'mosa_revel' };
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.restoreEmployee.mockResolvedValue({ add_back: { employee_id: 30, employee_name: 'Avery Monroe', restored: [{ kind: 'loan', label: 'Loan', amount: '150.0' }], not_restored: [] } });
  apiMocks.get.mockResolvedValue({ pay_period: { ...period, status: 'draft', payroll_items: [restoredItem], excluded_employee_ids: [], excluded_employees: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Add back Avery Monroe' }));
  await waitFor(() => expect(apiMocks.restoreEmployee).toHaveBeenCalledExactlyOnceWith(12, 30));
  expect(await screen.findAllByText("Avery Monroe is back. Restored from the import: Loan $150.00. Hours aren't brought back. Enter hours, then calculate.")).toHaveLength(2);
});

it('honors a fresh dialog confirmation when the page still has an older client-review blocker', async () => {
  vi.clearAllMocks();
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  const committed = { ...initialPayPeriod, status: 'committed' } as PayPeriod;
  apiMocks.commit.mockResolvedValue({ pay_period: committed });
  apiMocks.get.mockResolvedValue({ pay_period: committed });
  let controller!: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
  function FreshCommitHarness() {
    const result = usePayRunController({ initialPayPeriod: { ...initialPayPeriod, status: 'approved',
      client_payroll_approval_required: true, payroll_review: { status: 'changes_requested', change_request_note: 'Old client decision' } } as PayPeriod });
    if (result.status !== 'ready') return null;
    controller = result.sections;
    return <output>Ready to confirm</output>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<FreshCommitHarness />} /></Routes></MemoryRouter>);
  await screen.findByText('Ready to confirm');
  act(() => controller.dialogs.setCommitPeriodId(12));
  await act(async () => controller.dialogs.handleCommit(12, { acknowledged_outstanding_file_request_ids: [] }));
  expect(apiMocks.commit).toHaveBeenCalledExactlyOnceWith(12, { acknowledged_outstanding_file_request_ids: [] });
});


it('restores a former worker on an adjustment run, then enters pay and calculates', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Former', last_name: 'Worker', employment_type: 'hourly',
    pay_rate: 15, status: 'terminated', termination_date: '2026-08-31', pay_frequency: 'biweekly' } as Employee;
  const period = { ...initialPayPeriod, status: 'calculated', run_purpose: 'adjustment', payroll_items: [],
    excluded_employee_ids: [30], excluded_employees: [{ employee_id: 30, name: 'Former Worker', reason: 'No pay entered' }] } as unknown as PayPeriod;
  const restored = { ...period, excluded_employee_ids: [], excluded_employees: [] };
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.restoreEmployee.mockResolvedValue({});
  apiMocks.get.mockResolvedValue({ pay_period: restored });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...restored, payroll_items: [{ id: 90, employee_id: 30,
    employee_name: 'Former Worker', employment_type: 'hourly', pay_rate: 15, hours_worked: 16, overtime_hours: 0, gross_pay: 240, net_pay: 220 }] },
    results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Add back Former Worker' }));
  await screen.findByText('No pay in this period for 1 eligible employee');
  expect(apiMocks.restoreEmployee).toHaveBeenCalledExactlyOnceWith(12, 30);
  expect(apiMocks.employeesList).toHaveBeenLastCalledWith({ eligible_pay_period_id: 12, per_page: 100, page: 1 });
  fireEvent.click(screen.getByRole('button', { name: 'Enter pay' }));
  const card = await screen.findByRole('region', { name: 'Payroll entry for Former Worker' });
  fireEvent.change(within(card).getByLabelText('Regular hours'), { target: { value: '16' } });
  fireEvent.click(screen.getByRole('button', { name: 'Recalculate with 1 added' }));
  await screen.findByText('Payroll calculated for 1 employee. Review the results before approval.');
  expect(apiMocks.runPayroll).toHaveBeenCalledOnce();
  expect(apiMocks.runPayroll.mock.calls[0][1]).toEqual(expect.objectContaining({ employee_ids: [30], hours: { '30': expect.objectContaining({ regular: 16 }) } }));
});

it('preserves staged worksheet hours when undoing an approved-run expected-entry resolution', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly' } as Employee;
  const field = { id: 4, employee_id: 30, label: 'Manual hours', kind: 'extra_hours', required: true, allow_none: true, status: 'none', value: '0' };
  const period = { ...initialPayPeriod, status: 'approved', payroll_items: [{ id: 90, employee_id: 30,
    employment_type: 'hourly', hours_worked: 4, overtime_hours: 0, pay_rate: 15, gross_pay: 60, net_pay: 55 }],
    expected_entries: { fields: [field], missing_regulars: [], outstanding: [] } } as unknown as PayPeriod;
  const updated = { ...period, expected_entries: { fields: [{ ...field, status: 'missing' }], missing_regulars: [], outstanding: ['Manual hours'] } } as unknown as PayPeriod;
  apiMocks.get.mockResolvedValue({ pay_period: updated });
  apiMocks.delete.mockResolvedValue({});
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  let controller!: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
  function Page() {
    const result = usePayRunController({ initialPayPeriod: period });
    if (result.status !== 'ready') return null;
    controller = result.sections;
    return <><output aria-label="Staged hours">{controller.hours.hoursMap['30']?.regular}</output>
      <PayRunSteps sections={controller} /></>;
  }
  // Stage through the real controller setter while approved UI correctly keeps pay inputs read-only.
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} /></Routes></MemoryRouter>);
  await screen.findByRole('button', { name: 'Undo none for Manual hours' });
  act(() => controller.roster.setHoursMap(previous => ({ ...previous, '30': { ...previous['30'], regular: 19 } })));
  fireEvent.click(screen.getByRole('button', { name: 'Undo none for Manual hours' }));
  await screen.findByText('Manual hours · Missing');
  expect(apiMocks.delete).toHaveBeenCalledExactlyOnceWith('/admin/pay_periods/12/entry_resolutions', { data: { employee_id: 30, payroll_standing_change_id: 4, note: '' } });
  expect(screen.getByLabelText('Staged hours').textContent).toBe('19');
});


it('calculates from a saved new paycheck, and waits for a reload when the page could not catch up', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly' } as Employee;
  const period = { ...initialPayPeriod, status: 'calculated', payroll_items: [] } as unknown as PayPeriod;
  const saved = { id: 90, employee_id: 30, employee_name: 'Ana Cruz', employment_type: 'hourly', hours_worked: 80, overtime_hours: 0, pay_rate: 15 } as unknown as PayrollItem;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  let controller!: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
  function Page() {
    const result = usePayRunController({ initialPayPeriod: period });
    if (result.status !== 'ready') return null;
    controller = result.sections;
    return <output aria-label="Worksheet hours">{controller.hours.hoursMap['30']?.regular}</output>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} /></Routes></MemoryRouter>);
  await waitFor(() => expect(screen.getByLabelText('Worksheet hours').textContent).toBe('0'));

  apiMocks.get.mockRejectedValueOnce(new Error('Payroll read unavailable'));
  await act(async () => { controller.dialogs.handlePayrollItemSaved(saved); });
  expect(screen.getByLabelText('Worksheet hours').textContent).toBe('80');
  await waitFor(() => expect(controller.feedback.savedImportReloadRequired).toBe(true));
  expect(controller.feedback.error).toMatch(/Your changes were saved, but the current payroll could not load/);

  apiMocks.get.mockResolvedValue({ pay_period: { ...period, payroll_items: [saved] } });
  await act(async () => { await controller.feedback.reloadSavedSourceImport(); });
  expect(controller.feedback.savedImportReloadRequired).toBe(false);
  expect(screen.getByLabelText('Worksheet hours').textContent).toBe('80');

  // The paycheck loads but the worksheet's loans and fields don't: that is not caught up either.
  apiMocks.payrollFieldInputs.mockRejectedValueOnce(new Error('Worksheet unavailable'));
  await act(async () => { controller.dialogs.handlePayrollItemSaved(saved); });
  await waitFor(() => expect(controller.feedback.savedImportReloadRequired).toBe(true));
});

it('supersedes an old input-preserving reload while the new run is still loading', async () => {
  vi.clearAllMocks();
  const oldPeriod = { ...initialPayPeriod, status: 'draft' } as PayPeriod;
  const newPeriod = { ...oldPeriod, id: 13, notes: 'New run loaded', payroll_items: [{ id: 91, employee_id: 31, hours_worked: 8, overtime_hours: 0 }] } as unknown as PayPeriod;
  const employee = { id: 31, company_id: 7, first_name: 'New', last_name: 'Worker', employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly' } as Employee;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  let controller!: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
  function Page() {
    const navigate = useNavigate();
    const result = usePayRunController({ initialPayPeriod: oldPeriod });
    if (result.status !== 'ready') return <output>Run loading</output>;
    controller = result.sections;
    return <><button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Next run</button>
      <output>{controller.processing.payPeriod.notes || 'Old run loaded'}</output>
      <output aria-label="Current run hours">{controller.hours.hoursMap['31']?.regular}</output></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} /></Routes></MemoryRouter>);
  await screen.findByText('Old run loaded');
  let finishOld!: (value: { pay_period: PayPeriod }) => void;
  let finishNew!: (value: { pay_period: PayPeriod }) => void;
  apiMocks.get.mockImplementationOnce(() => new Promise(resolve => { finishOld = resolve; }))
    .mockImplementationOnce(() => new Promise(resolve => { finishNew = resolve; }));
  const oldReload = controller.roster.loadPayPeriod;
  let pending!: ReturnType<typeof oldReload>;
  act(() => { pending = oldReload(12, true, true); });
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
  fireEvent.click(screen.getByRole('button', { name: 'Next run' }));
  await screen.findByText('Run loading');
  await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(13));
  await act(async () => {
    finishOld({ pay_period: { ...oldPeriod, notes: 'Stale resolution reload' } });
    expect(await pending).toBe('superseded');
    // An old callback that starts after navigation must not supersede the new request either.
    expect(await oldReload(12, true, true)).toBe('superseded');
  });
  expect(screen.getByText('Run loading')).toBeTruthy();
  expect(screen.queryByText('Stale resolution reload')).toBeNull();
  expect(apiMocks.get).toHaveBeenCalledTimes(2);
  await act(async () => { finishNew({ pay_period: newPeriod }); });
  await screen.findByText('New run loaded');
  expect(screen.getByLabelText('Current run hours').textContent).toBe('8');
  expect(controller.processing.payPeriod.id).toBe(13);
  expect(controller.hours.employees).toEqual([employee]);
});

it('ignores a completed client override after navigating to another run', async () => {
  vi.clearAllMocks();
  const previous = { ...initialPayPeriod, status: 'approved', notes: 'Previous override run' } as PayPeriod;
  const next = { ...initialPayPeriod, id: 13, notes: 'Current override run' } as PayPeriod;
  apiMocks.get.mockImplementation(async (id: number) => ({ pay_period: id === 13 ? next : previous }));
  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });

  let reloadReview!: () => void;
  function Page() {
    const navigate = useNavigate();
    const result = usePayRunController({ initialPayPeriod: previous });
    if (result.status !== 'ready') return null;
    reloadReview = result.sections.blockers.reloadClientReview;
    return <><button onClick={() => navigate('/companies/7/pay-runs/13/work')}>Next override run</button>
      <output>{result.sections.blockers.payPeriod.notes}</output></>;
  }

  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} />
  </Routes></MemoryRouter>);
  await screen.findByText('Previous override run');
  const finishOverride = reloadReview;
  fireEvent.click(screen.getByRole('button', { name: 'Next override run' }));
  await screen.findByText('Current override run');
  apiMocks.get.mockClear();

  await act(async () => { finishOverride(); });

  expect(apiMocks.get).not.toHaveBeenCalled();
  expect(screen.getByText('Current override run')).toBeTruthy();
});

describe('B-06 saved worksheet draft in the pay run', () => {
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Sample', employment_type: 'hourly', pay_rate: 16, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const item = { id: 1, employee_id: 30, employee_name: 'Ana Sample', employment_type: 'hourly', pay_rate: 16, hours_worked: 4, overtime_hours: 0, gross_pay: 64, net_pay: 60 };
  const draftRun = (extra: Record<string, unknown> = {}) => ({ ...initialPayPeriod, status: 'draft', cycle: 'regular', run_purpose: 'adjustment',
    payroll_items: [item], ...extra } as unknown as PayPeriod);

  function renderRun(period: PayPeriod) {
    apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
    apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
    apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
    apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated', worksheet_revision: 4, worksheet_draft: null }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
    render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<RoutedFeedbackPayRun period={period} />} /></Routes></MemoryRouter>);
  }

  const bonusInput = async () => within(await screen.findByRole('region', { name: 'Payroll entry for Ana Sample' })).getByLabelText('Bonus this payroll for Ana Sample') as HTMLInputElement;

  it('restores the saved draft, autosaves edits, and calculates with the versions it saw when payroll.firm_ops is on', async () => {
    vi.clearAllMocks();
    const user = userEvent.setup();
    const draft = { payload: { employees: { '30': { bonus: 15 } }, additional_employee_ids: [] }, lock_version: 2, pending: true,
      updated_by_name: 'Second Operator', updated_at: '2026-12-07T03:00:00Z', base_calculation_fingerprint: 'fingerprint' };
    apiMocks.saveWorksheetDraft.mockImplementation(async (_id: number, body: { payload: unknown }) => ({
      worksheet_revision: 3, worksheet_draft_enabled: true, worksheet_draft: { ...draft, payload: body.payload, lock_version: 3, updated_at: new Date().toISOString() },
    }));
    renderRun(draftRun({ worksheet_revision: 3, worksheet_draft_enabled: true, worksheet_draft: draft }));

    expect((await bonusInput()).value).toMatch(/^15/);
    expect(screen.getByTestId('worksheet-draft-bar')).toBeTruthy();
    fireEvent.change(await bonusInput(), { target: { value: '40' } });
    await waitFor(() => expect(screen.getByTestId('worksheet-draft-status').textContent).toBe('Unsaved changes'));
    await waitFor(() => expect(apiMocks.saveWorksheetDraft).toHaveBeenCalledTimes(1), { timeout: 4000 });
    expect(apiMocks.saveWorksheetDraft).toHaveBeenCalledWith(12, {
      payload: { employees: { '30': { bonus: 40 } }, additional_employee_ids: [] }, expected_lock_version: 2, expected_worksheet_revision: 3,
    });
    await waitFor(() => expect(screen.getByTestId('worksheet-draft-status').textContent).toBe('Saved just now'));

    await user.click(payRunButton('Calculate Payroll'));
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
    expect(apiMocks.runPayroll.mock.calls[0][1]).toMatchObject({ expected_draft_lock_version: 3, expected_worksheet_revision: 3, bonuses: { '30': 40 } });
  });

  it('keeps a failed row’s saved tips after a partial calculation instead of autosaving them away', async () => {
    vi.clearAllMocks();
    const user = userEvent.setup();
    const retained = { payload: { employees: { '30': { tips: { amount: 12, pool: '' }, loan_deduction: 7 } }, additional_employee_ids: [] },
      lock_version: 2, pending: true, updated_by_name: 'Worksheet Admin', updated_at: '2026-12-07T03:00:00Z', base_calculation_fingerprint: 'fingerprint' };
    const period = draftRun({ worksheet_revision: 3, worksheet_draft_enabled: true, worksheet_draft: retained });
    renderRun(period);
    apiMocks.runPayroll.mockResolvedValue({
      pay_period: { ...period, worksheet_revision: 4, worksheet_draft: { ...retained, lock_version: 3 } },
      results: { success: [], skipped: [], errors: [ { employee_id: 30, name: 'Ana Sample', error: 'Needs review' } ] },
    });

    const tips = async () => within(await screen.findByRole('region', { name: 'Payroll entry for Ana Sample' })).getByLabelText('Reported tips') as HTMLInputElement;
    expect((await tips()).value).toMatch(/^12/);
    await user.click(payRunButton('Calculate Payroll'));
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
    expect(apiMocks.runPayroll.mock.calls[0][1]).toMatchObject({ expected_draft_lock_version: 2, expected_worksheet_revision: 3,
      tips: { '30': { amount: 12, pool: '' } }, loan_deductions: { '30': 7 } });
    await screen.findByText(/1 employee needs attention/);

    await new Promise((resolve) => setTimeout(resolve, 1600));
    expect((await tips()).value).toMatch(/^12/);
    const stripped = apiMocks.saveWorksheetDraft.mock.calls.filter(([, body]) => !body.payload.employees['30']?.tips);
    expect(stripped).toEqual([]);
  });

  it('reloads the run after an OCR timecard apply so the next autosave carries the new versions', async () => {
    vi.clearAllMocks();
    const draft = { payload: { employees: { '30': { bonus: 15 } }, additional_employee_ids: [] }, lock_version: 2, pending: true,
      updated_by_name: 'Worksheet Admin', updated_at: '2026-12-07T03:00:00Z', base_calculation_fingerprint: 'fingerprint' };
    const period = draftRun({ worksheet_revision: 3, worksheet_draft_enabled: true, worksheet_draft: draft });
    renderRun(period);
    apiMocks.get.mockResolvedValue({ pay_period: { ...period, worksheet_revision: 5, worksheet_draft: { ...draft, lock_version: 4 } } });
    apiMocks.saveWorksheetDraft.mockImplementation(async (_id: number, body: { payload: unknown }) => ({
      worksheet_revision: 5, worksheet_draft_enabled: true, worksheet_draft: { ...draft, payload: body.payload, lock_version: 5 },
    }));

    await bonusInput();
    fireEvent.click(payRunButton('Apply timecard fixture'));
    await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(12));
    await waitFor(() => expect(screen.getByTestId('worksheet-draft-status').textContent).toMatch(/Saved/));

    fireEvent.change(await bonusInput(), { target: { value: '40' } });
    await waitFor(() => expect(apiMocks.saveWorksheetDraft).toHaveBeenCalledTimes(1), { timeout: 4000 });
    expect(apiMocks.saveWorksheetDraft.mock.calls[0][1]).toMatchObject({ expected_lock_version: 4, expected_worksheet_revision: 5 });
  });

  it('adopts a bumped worksheet_revision after a loan schedule change without dropping unsaved edits or raising a false conflict', async () => {
    vi.clearAllMocks();
    const draft = { payload: { employees: { '30': { bonus: 15 } }, additional_employee_ids: [] }, lock_version: 2, pending: true,
      updated_by_name: 'Worksheet Admin', updated_at: '2026-12-07T03:00:00Z', base_calculation_fingerprint: 'fingerprint' };
    const period = draftRun({ worksheet_revision: 3, worksheet_draft_enabled: true, worksheet_draft: draft });
    const loanOption = (target: number) => ({
      employee_id: 30, loan_id: 77, name: 'Truck loan', deduction_schedule: 'second_payday_of_month' as const,
      scheduled_amount: 100, target, eligible: true, mode: 'default' as const, requested_amount: null, current_amount: 0,
    });
    apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
    apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
    apiMocks.payrollFieldInputs
      .mockResolvedValueOnce({ payroll_field_inputs: { fields: [], assignments: [], named_loan_options: [loanOption(100)] } })
      .mockResolvedValueOnce({ payroll_field_inputs: { fields: [], assignments: [], named_loan_options: [loanOption(150)] } });
    apiMocks.get.mockResolvedValue({ pay_period: { ...period, worksheet_revision: 4, worksheet_draft: draft } });
    apiMocks.saveWorksheetDraft.mockImplementation(async (_id: number, body: { payload: unknown }) => ({
      worksheet_revision: 4, worksheet_draft_enabled: true, worksheet_draft: { ...draft, payload: body.payload, lock_version: 3 },
    }));

    let controller!: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
    function LoanScheduleHarness() {
      const result = usePayRunController({ initialPayPeriod: period });
      if (result.status !== 'ready') return null;
      controller = result.sections;
      return (
        <>
          <output aria-label="Bonus">{controller.hours.bonusMap['30'] ?? 0}</output>
          <output aria-label="Loan default">{controller.loans.namedLoanDrafts['30']?.['77']?.amount ?? 0}</output>
          <output aria-label="Conflict">{controller.worksheetDraftGuard.conflict ? 'conflict' : 'none'}</output>
        </>
      );
    }

    render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<LoanScheduleHarness />} /></Routes></MemoryRouter>);
    await waitFor(() => expect(screen.getByLabelText('Bonus').textContent).toBe('15'));
    expect(screen.getByLabelText('Loan default').textContent).toBe('100');

    // Stage an unsaved local edit before autosave fires, then trigger a run loan-schedule decision reload.
    act(() => {
      controller.hours.setBonusMap((prev) => ({ ...prev, '30': 40 }));
      controller.hours.setBonusEdits((prev) => ({ ...prev, '30': 40 }));
    });
    await act(async () => {
      await controller.blockers.onLoanScheduleChanged();
    });

    expect(screen.getByLabelText('Conflict').textContent).toBe('none');
    expect(screen.getByLabelText('Bonus').textContent).toBe('40');
    expect(screen.getByLabelText('Loan default').textContent).toBe('150');
    await waitFor(() => expect(apiMocks.saveWorksheetDraft).toHaveBeenCalledTimes(1), { timeout: 4000 });
    expect(apiMocks.saveWorksheetDraft.mock.calls[0][1]).toMatchObject({
      expected_lock_version: 2,
      expected_worksheet_revision: 4,
      payload: { employees: { '30': { bonus: 40 } }, additional_employee_ids: [] },
    });
  });

  it('changes nothing when payroll.firm_ops is off', async () => {
    vi.clearAllMocks();
    const user = userEvent.setup();
    renderRun(draftRun({ worksheet_revision: 0, worksheet_draft_enabled: false, worksheet_draft: null }));

    fireEvent.change(await bonusInput(), { target: { value: '40' } });
    expect(screen.queryByTestId('worksheet-draft-bar')).toBeNull();
    await new Promise((resolve) => setTimeout(resolve, 1500));
    expect(apiMocks.saveWorksheetDraft).not.toHaveBeenCalled();
    // An OCR timecard apply keeps its in-place update without a reload.
    fireEvent.click(payRunButton('Apply timecard fixture'));
    expect(apiMocks.get).not.toHaveBeenCalled();

    await user.click(payRunButton('Calculate Payroll'));
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
    const body = apiMocks.runPayroll.mock.calls[0][1];
    expect(body).not.toHaveProperty('expected_draft_lock_version');
    expect(body).not.toHaveProperty('expected_worksheet_revision');
    expect(body.bonuses).toEqual({ '30': 40 });
  });
});

it('uses the imported hours after the client files are applied, not the ones on screen before', async () => {
  vi.clearAllMocks();
  const employee = { id: 30, company_id: 7, first_name: 'Ana', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 15, status: 'active', pay_frequency: 'biweekly' } as Employee;
  const row = (hours: number) => ({ id: 90, employee_id: 30, employment_type: 'hourly', hours_worked: hours, overtime_hours: 0, pay_rate: 15, gross_pay: hours * 15, net_pay: hours * 14 });
  const period = { ...initialPayPeriod, status: 'draft', cycle: 'regular', payroll_items: [row(10)],
    client_files: { period_id: 3, submission_id: 4, revision: 1, status: 'waiting', submitted_at: '2026-09-21T00:00:00Z' } } as unknown as PayPeriod;
  const imported = { ...period, status: 'calculated', payroll_items: [row(20)], client_files: { ...period.client_files!, status: 'imported' } } as unknown as PayPeriod;
  apiMocks.submissionGet.mockResolvedValue({ data: { id: 3, ref: '3', pay_period_id: 12, submissions: [] } });
  apiMocks.appliedPeriod.mockReturnValue(imported);
  apiMocks.get.mockResolvedValue({ pay_period: imported });
  apiMocks.runPayroll.mockResolvedValue({ pay_period: imported, results: { success: [], skipped: [], errors: [] } });
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  let controller!: Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
  function Page() {
    const result = usePayRunController({ initialPayPeriod: period });
    if (result.status !== 'ready') return null;
    controller = result.sections;
    return <><output aria-label="Staged hours">{controller.hours.hoursMap['30']?.regular}</output><PayRunSteps sections={controller} /></>;
  }
  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<Page />} /></Routes></MemoryRouter>);
  await waitFor(() => expect(screen.getByLabelText('Staged hours').textContent).toBe('10'));
  fireEvent.click(await screen.findByRole('button', { name: 'Use the client’s files' }));
  fireEvent.click(await screen.findByRole('button', { name: 'Apply client files' }));
  await waitFor(() => expect(screen.getByLabelText('Staged hours').textContent).toBe('20'));
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalled());
  expect(screen.getByLabelText('Staged hours').textContent).toBe('20');
  await act(async () => { await controller.processing.handleRunPayroll(); });
  await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalled());
  expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual(expect.objectContaining({ regular: 20 }));
});

// The practice payroll: 400 typed into Regular hours became 200 without a word and was nearly paid.
describe('worksheet hours a two-week period cannot hold', () => {
  const theo = { id: 30, company_id: 7, first_name: 'Theo', last_name: 'Sample', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', status: 'active' } as Employee;
  const savedRow = { id: 1, employee_id: 30, employee_name: 'Theo Sample', employment_type: 'hourly', pay_rate: 15, hours_worked: 80, overtime_hours: 6, holiday_hours: 0, pto_hours: 0, gross_pay: 1335, net_pay: 1200 };
  const tooMany = 'hours is too many for one paycheck. Check the regular, overtime and holiday hours.';

  async function renderTheo(employee: Employee = theo, item: Record<string, unknown> = savedRow, { others = [], start = '2026-12-14', end = '2026-12-27' }: { others?: [Employee, Record<string, unknown>][]; start?: string; end?: string } = {}) {
    vi.clearAllMocks();
    const period = { ...initialPayPeriod, status: 'draft', cycle: 'regular', run_purpose: 'regular', start_date: start, end_date: end, pay_date: '2026-12-31', payroll_items: [item, ...others.map(([, other]) => other)] } as unknown as PayPeriod;
    apiMocks.employeesList.mockResolvedValue({ data: [employee, ...others.map(([other]) => other)], meta: { total_pages: 1 } });
    apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
    apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
    apiMocks.runPayroll.mockResolvedValue({ pay_period: { ...period, status: 'calculated' }, results: { success: [{ employee_id: 30 }], skipped: [], errors: [] } });
    render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes><Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} />} /></Routes></MemoryRouter>);
    await screen.findByRole('region', { name: 'Payroll entry for Theo Sample' });
  }

  const rowFor = (name: string) => screen.getAllByRole('row').find(row => within(row).queryByRole('link', { name }))!;
  const theoRow = () => rowFor('Theo Sample');
  function type(name: string, value: string, row: () => HTMLElement = theoRow): HTMLInputElement {
    const input = within(row()).getByRole('textbox', { name }) as HTMLInputElement;
    fireEvent.focus(input);
    fireEvent.change(input, { target: { value } });
    fireEvent.blur(input);
    return input;
  }

  async function expectRefused(message: string) {
    expect(within(theoRow()).getByText(new RegExp(message.replace('.', '\\.'))).id).toBe('hours-check-row-30');
    fireEvent.click(payRunButton('Calculate Payroll'));
    expect((await screen.findAllByText(`Theo Sample: ${message}`)).length).toBeGreaterThan(0);
    expect(screen.queryByLabelText('Reason for calculating without imported hours')).toBeNull();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  }

  it('keeps 400 regular hours as typed, marks the box and refuses Recalculate, naming the person', async () => {
    await renderTheo();
    const regular = type('Regular hours for Theo Sample', '400');
    expect(regular.value).toBe('400');
    expect(regular.getAttribute('aria-invalid')).toBe('true');
    expect(regular.getAttribute('aria-describedby')).toBe('hours-check-row-30');
    expect((screen.getAllByRole('textbox', { name: 'Regular hours for Theo Sample' }) as HTMLInputElement[]).map(input => input.value)).toEqual(['400', '400']);
    await expectRefused(`406 ${tooMany}`);
  });

  it('refuses regular and overtime that are each possible but add up to more than the period holds', async () => {
    await renderTheo();
    expect(type('Regular hours for Theo Sample', '200').value).toBe('200');
    expect(type('Overtime hours for Theo Sample', '140').value).toBe('140');
    await expectRefused(`340 ${tooMany}`);
  });

  it('keeps 400 typed into one job\'s rate bucket and refuses it', async () => {
    const jobs = { ...theo, wage_rates: [{ id: 1, label: 'Kitchen', rate: 15, is_primary: true, active: true }, { id: 2, label: 'Bar', rate: 17, is_primary: false, active: true }] } as Employee;
    await renderTheo(jobs, { ...savedRow, wage_rate_hours: [
      { employee_wage_rate_id: 1, label: 'Kitchen', rate: 15, regular_hours: 80, overtime_hours: 6, holiday_hours: 0, pto_hours: 0, is_primary: true, active: true },
      { employee_wage_rate_id: 2, label: 'Bar', rate: 17, regular_hours: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: false, active: true },
    ] });
    expect(type('Regular hours for Theo Sample · Kitchen', '400').value).toBe('400');
    await expectRefused(`406 ${tooMany}`);
  });

  it('asks about high but possible hours, then sends them exactly as typed once confirmed', async () => {
    await renderTheo();
    type('Regular hours for Theo Sample', '200');
    expect(within(theoRow()).getByText(/206 hours in 14 days is more than 12 hours a day\. Check them/)).toBeTruthy();
    fireEvent.click(payRunButton('Calculate Payroll'));
    const dialog = within(await screen.findByRole('dialog', { name: 'Check these hours' }));
    expect(dialog.getByText('Theo Sample')).toBeTruthy();
    expect(dialog.getByText('206 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
    fireEvent.click(dialog.getByRole('button', { name: 'Go back and fix' }));
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();

    fireEvent.click(payRunButton('Calculate Payroll'));
    fireEvent.click(within(await screen.findByRole('dialog', { name: 'Check these hours' })).getByRole('button', { name: 'These hours are right' }));
    await waitFor(() => expect(apiMocks.runPayroll.mock.calls.length > 0 || screen.queryByLabelText('Reason for calculating without imported hours')).toBeTruthy());
    const reason = screen.queryByLabelText('Reason for calculating without imported hours');
    if (reason) {
      fireEvent.change(reason, { target: { value: 'Manually verified hours for this synthetic payroll.' } });
      fireEvent.click(within(screen.getByRole('dialog')).getByRole('checkbox'));
      fireEvent.click(payRunButton('Calculate without imported hours'));
    }
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
    const request = apiMocks.runPayroll.mock.calls[0][1];
    expect(request.hours['30']).toEqual(expect.objectContaining({ regular: 200, overtime: 6 }));
    // The server pays high hours only with a confirmation of exactly the hours sent.
    expect(request.high_hours_confirmations).toEqual({ '30': { ...request.hours['30'], holiday: 0 } });
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Check these hours' })).toBeNull());
  });

  it('asks again when the confirmed hours change, even to the same total (200 + 6 does not cover 199 + 7)', async () => {
    await renderTheo();
    type('Regular hours for Theo Sample', '200');
    fireEvent.click(payRunButton('Calculate Payroll'));
    fireEvent.click(within(await screen.findByRole('dialog', { name: 'Check these hours' })).getByRole('button', { name: 'These hours are right' }));
    await waitFor(() => expect(apiMocks.runPayroll.mock.calls.length > 0 || screen.queryByLabelText('Reason for calculating without imported hours')).toBeTruthy());
    const reason = screen.queryByLabelText('Reason for calculating without imported hours');
    if (reason) {
      fireEvent.change(reason, { target: { value: 'Manually verified hours for this synthetic payroll.' } });
      fireEvent.click(within(screen.getByRole('dialog')).getByRole('checkbox'));
      fireEvent.click(payRunButton('Calculate without imported hours'));
    }
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    apiMocks.runPayroll.mockClear();

    type('Regular hours for Theo Sample', '199');
    type('Overtime hours for Theo Sample', '7');
    fireEvent.click(payRunButton('Recalculate'));
    const dialog = within(await screen.findByRole('dialog', { name: 'Check these hours' }));
    expect(dialog.getByText('206 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  });

  async function confirmAndCalculate() {
    fireEvent.click(within(await screen.findByRole('dialog', { name: 'Check these hours' })).getByRole('button', { name: 'These hours are right' }));
    await waitFor(() => expect(apiMocks.runPayroll.mock.calls.length > 0 || screen.queryByLabelText('Reason for calculating without imported hours')).toBeTruthy());
    const reason = screen.queryByLabelText('Reason for calculating without imported hours');
    if (reason) {
      fireEvent.change(reason, { target: { value: 'Manually verified hours for this synthetic payroll.' } });
      fireEvent.click(within(screen.getByRole('dialog')).getByRole('checkbox'));
      fireEvent.click(payRunButton('Calculate without imported hours'));
    }
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
  }

  it('names the saved holiday hours, which are paid beside the typed ones, in the confirmation', async () => {
    await renderTheo(theo, { ...savedRow, holiday_hours: 8 });
    type('Regular hours for Theo Sample', '200');
    fireEvent.click(payRunButton('Calculate Payroll'));
    await confirmAndCalculate();
    const request = apiMocks.runPayroll.mock.calls[0][1];
    expect(request.hours['30']).not.toHaveProperty('holiday');
    expect(request.high_hours_confirmations).toEqual({ '30': { regular: 200, overtime: 6, holiday: 8 } });
  });

  it.each([
    ['its job isn\'t the main one, so its row starts empty', false, []],
    ['holiday hours were added beside its saved job row', true, [{ employee_wage_rate_id: 1, label: 'Kitchen', rate: 15, regular_hours: 80, overtime_hours: 6, holiday_hours: 0, pto_hours: 0, is_primary: true, active: true }]],
  ])('counts saved holiday hours for a person with one job when %s', async (_name, primary, rows) => {
    const oneJob = { ...theo, wage_rates: [{ id: 1, label: 'Kitchen', rate: 15, is_primary: primary, active: true }] } as Employee;
    await renderTheo(oneJob, { ...savedRow, holiday_hours: 100, wage_rate_hours: rows });
    type('Regular hours for Theo Sample', '100');
    type('Overtime hours for Theo Sample', '0');
    expect(within(theoRow()).getByText(/200 hours in 14 days is more than 12 hours a day/)).toBeTruthy();
    fireEvent.click(payRunButton('Calculate Payroll'));
    await confirmAndCalculate();
    const request = apiMocks.runPayroll.mock.calls[0][1];
    expect(request.hours['30']).toEqual({ regular: 100, overtime: 0 });
    expect(request.high_hours_confirmations).toEqual({ '30': { regular: 100, overtime: 0, holiday: 100 } });
  });

  it('asks again after Calculate succeeds, even for the same hours as before', async () => {
    await renderTheo();
    type('Regular hours for Theo Sample', '200');
    fireEvent.click(payRunButton('Calculate Payroll'));
    await confirmAndCalculate();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    apiMocks.runPayroll.mockClear();

    type('Regular hours for Theo Sample', '200');
    fireEvent.click(payRunButton('Recalculate'));
    expect(within(await screen.findByRole('dialog', { name: 'Check these hours' })).getByText('206 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  });

  it('asks again when a person\'s hours change and come back to the confirmed ones', async () => {
    await renderTheo();
    apiMocks.runPayroll.mockRejectedValueOnce(new Error('The server could not calculate this run.'));
    type('Regular hours for Theo Sample', '200');
    fireEvent.click(payRunButton('Calculate Payroll'));
    await confirmAndCalculate();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    apiMocks.runPayroll.mockClear();

    type('Regular hours for Theo Sample', '80');
    type('Regular hours for Theo Sample', '200');
    fireEvent.click(payRunButton('Calculate Payroll'));
    expect(within(await screen.findByRole('dialog', { name: 'Check these hours' })).getByText('206 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
  });

  it('says plainly when the hours are more than the dates of a one-week run hold', async () => {
    await renderTheo(theo, savedRow, { start: '2026-12-21', end: '2026-12-27' });
    type('Regular hours for Theo Sample', '194');
    expect(within(theoRow()).getByText(/200 hours is more than the 168 hours in these 7 days\. Only continue if this pays missed hours from before\./)).toBeTruthy();
    fireEvent.click(payRunButton('Calculate Payroll'));
    const dialog = within(await screen.findByRole('dialog', { name: 'Check these hours' }));
    expect(dialog.getByText('200 hours is more than the 168 hours in these 7 days. Only continue if this pays missed hours from before.')).toBeTruthy();
  });

  it('lets a correction paycheck that takes 8 hours back calculate', async () => {
    await renderTheo(theo, { ...savedRow, correction_for_payroll_item_id: 9, hours_worked: -8, overtime_hours: 0, gross_pay: -120, net_pay: -110 });
    await calculateWithCoverage();
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
    expect(screen.queryByText(/below zero/)).toBeNull();
  });

  it('keeps -5 as typed, marks it and stops Calculate, naming the person', async () => {
    await renderTheo();
    const regular = type('Regular hours for Theo Sample', '-5');
    expect(regular.value).toBe('-5');
    expect(regular.getAttribute('aria-invalid')).toBe('true');
    await expectRefused('Hours can\'t be below zero. Enter 0 or more.');
  });

  it('rounds hours to hundredths when you leave the box, so the preview is what the server pays', async () => {
    await renderTheo();
    const regular = type('Regular hours for Theo Sample', '80.125');
    expect(regular.value).toBe('80.13');
    // 80.13 x $15 + 6 x $22.50, as the server saves 80.125 (to hundredths) and pays it.
    expect(within(screen.getByRole('region', { name: 'Payroll entry for Theo Sample' })).getByText('Estimated gross: $1,336.95')).toBeTruthy();
    await calculateWithCoverage();
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
    expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual(expect.objectContaining({ regular: 80.13, overtime: 6 }));
  });

  it('puts back one person\'s saved hours and keeps everyone else\'s edits', async () => {
    const mia = { ...theo, id: 31, first_name: 'Mia', last_name: 'Example' } as Employee;
    await renderTheo(theo, savedRow, { others: [[mia, { ...savedRow, id: 2, employee_id: 31, employee_name: 'Mia Example' }]] });
    const miaRow = () => rowFor('Mia Example');
    type('Regular hours for Mia Example', '81', miaRow);
    type('Regular hours for Theo Sample', '400');
    fireEvent.click(within(theoRow()).getByRole('button', { name: 'Put back the saved hours for Theo Sample' }));

    expect((within(theoRow()).getByRole('textbox', { name: 'Regular hours for Theo Sample' }) as HTMLInputElement).value).toBe('80');
    expect(within(theoRow()).queryByRole('alert')).toBeNull();
    expect((within(miaRow()).getByRole('textbox', { name: 'Regular hours for Mia Example' }) as HTMLInputElement).value).toBe('81');

    type('Regular hours for Theo Sample', '200');
    expect(within(theoRow()).getByRole('button', { name: 'Put back the saved hours for Theo Sample' })).toBeTruthy();
  });

  it('sends usual hours unchanged, with no warning or question', async () => {
    await renderTheo();
    const regular = type('Regular hours for Theo Sample', '81.25');
    expect(regular.getAttribute('aria-invalid')).toBeNull();
    expect(screen.queryByText(/is more than 12 hours a day|too many for one paycheck/)).toBeNull();
    await calculateWithCoverage();
    await waitFor(() => expect(apiMocks.runPayroll).toHaveBeenCalledTimes(1));
    expect(apiMocks.runPayroll.mock.calls[0][1].hours['30']).toEqual(expect.objectContaining({ regular: 81.25, overtime: 6 }));
    expect(apiMocks.runPayroll.mock.calls[0][1]).not.toHaveProperty('high_hours_confirmations');
    expect(screen.queryByRole('dialog', { name: 'Check these hours' })).toBeNull();
  });
});

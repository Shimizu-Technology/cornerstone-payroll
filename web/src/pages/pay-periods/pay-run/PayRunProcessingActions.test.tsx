// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import type { ComponentProps } from 'react';
import { PayRunProcessingActions, PayRunStepAction } from './PayRunProcessingActions';

afterEach(cleanup);

function calculatedHeader(overrides: Partial<ComponentProps<typeof PayRunProcessingActions>> = {}) {
  return {
    companyId: 1, payRunId: 2, payPeriod: { id: 2, status: 'calculated', run_purpose: 'regular' },
    isCalculated: true, canEditPayPeriod: true, hasManualHours: true,
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [],
    handleRunPayroll: vi.fn(),
    ...overrides,
  } as ComponentProps<typeof PayRunProcessingActions>;
}

it.each(['draft', 'calculated'] as const)('hides More payroll actions for a %s with no menu entries', (status) => {
  const props = calculatedHeader({
    isDraft: status === 'draft', isCalculated: status === 'calculated', canEditPayPeriod: status === 'draft', payrollItems: [],
  });
  props.payPeriod.status = status;
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  expect(screen.queryByLabelText('More payroll actions')).toBeNull();
});

it('offers a single Revel import and labels the secondary file imports', async () => {
  const props = calculatedHeader({ isCalculated: false, isDraft: true, payrollItems: [] });
  props.payPeriod.hours_sources = {
    primary: { key: 'mosa_revel', label: 'Revel hours + change workbook' },
    secondary: [{ key: 'spike_email', label: 'Spike hours' }],
    available_primary_keys: ['mosa_revel', 'spike_email'],
    portal_format: null,
  };
  props.enabledIntakeAdapters = [
    { key: 'mosa_revel' }, { key: 'spike_email' },
  ] as typeof props.enabledIntakeAdapters;
  props.openIntakeAdapter = vi.fn();
  render(<MemoryRouter>
    <PayRunProcessingActions {...props} />
    <PayRunStepAction {...props} step="hours" />
  </MemoryRouter>);

  await userEvent.click(screen.getByLabelText('More payroll actions'));
  const revel = screen.getByRole('button', { name: 'Import Revel hours' });
  expect(revel.getAttribute('aria-description')).toBe('Primary hours source');
  expect(revel.closest('details')).toBeNull();
  expect(screen.getByText('Secondary').closest('button')?.getAttribute('aria-description')).toBe('Secondary hours source');
  await userEvent.click(revel);
  expect(props.openIntakeAdapter).toHaveBeenCalledWith('mosa_revel');
});

it('offers Recalculate in More payroll actions for a calculated run', async () => {
  const props = calculatedHeader();
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  const menu = screen.getByLabelText('More payroll actions');
  expect(menu.closest('details')).toHaveProperty('open', false);
  expect(screen.getAllByRole('button', { name: 'Recalculate' }).every(action => menu.closest('details')?.contains(action))).toBe(true);
  await userEvent.click(menu);
  const action = within(menu.closest('details')!).getByRole('button', { name: 'Recalculate' });
  await userEvent.click(action);
  expect(props.handleRunPayroll).toHaveBeenCalledOnce();
  expect(screen.getByRole('button', { name: 'Approve' }).classList.contains('bg-primary-700')).toBe(true);
});

it.each([
  ['stale', 'Recalculate payroll with the updated employee details'],
  ['staged', 'Recalculate the staged payroll changes before approval'],
] as const)('promotes Recalculate and explains why Approve is disabled for a %s run', (state, reason) => {
  const props = calculatedHeader({ hasPendingCalculationChanges: state === 'staged' });
  if (state === 'stale') props.payPeriod.stale_calculation_employees = [
    { employee_id: 1, payroll_item_id: 1, name: 'Example Worker', reason: 'Pay changed' },
  ];
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  const primary = screen.getAllByRole('button', { name: 'Recalculate' }).find(action => !action.closest('details'));
  expect(primary?.classList.contains('bg-primary-700')).toBe(true);
  const approve = screen.getByRole('button', { name: 'Approve' });
  expect(approve).toHaveProperty('disabled', true);
  expect(approve.classList.contains('bg-primary-700')).toBe(false);
  expect(approve.getAttribute('title')).toBe(reason);
  expect(screen.getByText(reason, { exact: false })).toBeTruthy();
});

it('gives the promoted Recalculate its own visible hold reason', () => {
  const props = calculatedHeader({ financialActionsHeld: true, hasPendingCalculationChanges: true });
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  const actions = screen.getAllByRole('button', { name: 'Recalculate' });
  const primary = actions.find(action => !action.closest('details'));
  const menu = actions.find(action => action.closest('details'));

  expect(primary).toHaveProperty('disabled', true);
  const reason = document.getElementById(primary!.getAttribute('aria-describedby')!);
  expect(reason?.textContent).toBe('Resolve the payroll hold before continuing');
  expect(reason?.closest('details')).toBeNull();
  expect(primary!.getAttribute('aria-describedby')).not.toBe(menu!.getAttribute('aria-describedby'));
});

it('uses the same hold for Recalculate in More payroll actions and the Hours step', async () => {
  const props = calculatedHeader({ financialActionsHeld: true });
  render(<MemoryRouter>
    <PayRunProcessingActions {...props} />
    <PayRunStepAction {...props} step="hours" />
  </MemoryRouter>);
  await userEvent.click(screen.getByLabelText('More payroll actions'));
  const actions = screen.getAllByRole('button', { name: 'Recalculate' });
  expect(actions).toHaveLength(2);
  const reason = document.getElementById(actions[0].getAttribute('aria-describedby') ?? '');
  expect(reason?.textContent).toBe('Resolve the payroll hold before continuing');
  expect(reason?.closest('details')?.open).toBe(true);
  for (const action of actions) {
    expect(action).toHaveProperty('disabled', true);
    expect(action.getAttribute('title')).toBe('Resolve the payroll hold before continuing');
  }
});

it.each([
  ['draft', 'hours', 'Calculate Payroll'],
  ['calculated', 'results', 'Approve'],
  ['approved', 'commit', 'Commit'],
  ['committed', 'results', 'Paychecks'],
] as const)('keeps only the header action filled for %s while the step stays usable', async (status, step, label) => {
  const run = vi.fn(), approve = vi.fn(), commit = vi.fn();
  const props = { step, companyId: 1, payPeriod: { id: 2, status, run_purpose: 'regular' }, isDraft: status === 'draft', isCalculated: status === 'calculated', isApproved: status === 'approved', isCommitted: status === 'committed', hasManualHours: true, calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [], handleRunPayroll: run, handleApprove: approve, setCommitPeriodId: commit } as unknown as ComponentProps<typeof PayRunStepAction>;
  render(<MemoryRouter><PayRunStepAction {...props} header /><PayRunStepAction {...props} /></MemoryRouter>);
  const actions = screen.getAllByRole(status === 'committed' ? 'link' : 'button', { name: label });
  // Paychecks is a tab and the header's button already, so the finished step doesn't repeat it.
  expect(actions).toHaveLength(status === 'committed' ? 1 : 2);
  expect(actions.filter(action => action.classList.contains('bg-primary-700'))).toHaveLength(1);
  if (status === 'committed') { expect(actions[0].getAttribute('href')).toContain('/checks'); return; }
  const secondary = actions.find(action => !action.classList.contains('bg-primary-700'))!;
  await userEvent.click(secondary);
  if (status === 'draft') expect(run).toHaveBeenCalledOnce();
  if (status === 'calculated') expect(approve).toHaveBeenCalledOnce();
  if (status === 'approved') expect(commit).toHaveBeenCalledWith(2);
});

it('explains a loan conflict beside disabled approval and links to its inputs', () => {
  const props = { step: 'results', companyId: 1, payPeriod: { id: 2, status: 'calculated', run_purpose: 'regular' }, isCalculated: true, calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [{ employee_id: 1 }] } as unknown as ComponentProps<typeof PayRunStepAction>;
  render(<MemoryRouter><PayRunStepAction {...props} header /><PayRunStepAction {...props} /></MemoryRouter>);
  const approve = screen.getByRole('button', { name: 'Approve' }) as HTMLButtonElement;
  expect(approve.disabled).toBe(true);
  expect(screen.getByText(/Clear the standalone one-time deduction/)).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Review loan inputs' }).getAttribute('href')).toContain('#payroll-loan-inputs');
});

it.each([true, false])('blocks Commit over client changes with setting %s', required => {
  const commit = vi.fn();
  const props = { step: 'commit', companyId: 1, payPeriod: { id: 2, status: 'approved', run_purpose: 'regular', client_payroll_approval_required: required,
    payroll_review: { status: 'changes_requested', changes_requested_by_name: 'MoSa Approver', change_request_note: 'Add two hours' } }, isApproved: true,
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [], setCommitPeriodId: commit } as unknown as ComponentProps<typeof PayRunStepAction>;
  render(<MemoryRouter><PayRunStepAction {...props} /></MemoryRouter>);
  expect(screen.getByRole('button', { name: 'Commit' })).toHaveProperty('disabled', true);
  expect(screen.getByText('MoSa Approver requested changes: Add two hours. Unapprove to make changes.')).toBeTruthy();
  expect(commit).not.toHaveBeenCalled();
});

it('sends the request it unapproves for, so a request taken back meanwhile is refused', () => {
  const unapprove = vi.fn();
  const props = { companyId: 1, payRunId: 2, payPeriod: { id: 2, status: 'approved', run_purpose: 'regular', excluded_employee_ids: [7],
    payroll_review: { id: 44, status: 'changes_requested', changes_requested_by_name: 'Pat', change_request_note: 'Add hours' } }, isApproved: true,
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [], handleUnapprove: unapprove } as unknown as ComponentProps<typeof PayRunProcessingActions>;
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  fireEvent.click(screen.getByRole('button', { name: 'Unapprove to make changes' }));
  expect(unapprove).toHaveBeenLastCalledWith(44);
  fireEvent.click(screen.getByRole('button', { name: 'Unapprove to add someone back' }));
  expect(unapprove).toHaveBeenLastCalledWith();
});

it('tells staff to unapprove an approved regular run with removed employees', () => {
  const props = { companyId: 1, payRunId: 2, payPeriod: { id: 2, status: 'approved', run_purpose: 'regular', excluded_employee_ids: [7] }, isApproved: true,
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [], handleUnapprove: vi.fn() } as unknown as ComponentProps<typeof PayRunProcessingActions>;
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  expect(screen.getByText('1 removed from this run. Unapprove to add someone back.')).toBeTruthy();
});

it.each(['approved', 'calculated'] as const)('shows the %s header blocker with a direct link to expected entries', status => {
  const props = { companyId: 1, payRunId: 2, payPeriod: { id: 2, status, run_purpose: 'regular', expected_entries: { outstanding: ['Regular Worker'] } }, isApproved: status === 'approved', isCalculated: status === 'calculated',
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [] } as unknown as ComponentProps<typeof PayRunProcessingActions>;
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  expect(screen.getByText('1 entry is still to settle: Regular Worker', { exact: false })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Settle what’s missing' }).getAttribute('href')).toContain('#expected-payroll-entries');
  expect(screen.getByRole('button', { name: status === 'approved' ? 'Commit' : 'Approve' })).toHaveProperty('disabled', true);
});

it.each(['ready', 'parallel', 'voided', 'held'] as const)('shows Commit help only in the header when committing is available (%s)', (state) => {
  const props = calculatedHeader({
    isCalculated: false, isApproved: true, isVoided: state === 'voided', sourceHold: state === 'held' ? 'Review time' : undefined,
  });
  props.payPeriod = { ...props.payPeriod, status: 'approved', parallel_run: state === 'parallel' };
  render(<MemoryRouter><PayRunProcessingActions {...props} /><PayRunStepAction {...props} step="commit" /></MemoryRouter>);

  const help = screen.queryAllByText('Commit locks this payroll in.');
  expect(help).toHaveLength(state === 'ready' ? 1 : 0);
  if (state === 'ready') {
    const header = within(screen.getByRole('region', { name: 'Payroll processing actions' }));
    expect(header.getByText('Commit locks this payroll in.')).toBe(help[0]);
    expect(header.getByRole('button', { name: 'Commit' }).getAttribute('aria-describedby')).toBe(help[0].id);
  }
});

it('links the unapproved commit reason directly to results and opens collapsed approval controls', async () => {
  const props = { step: 'commit', companyId: 1, payPeriod: { id: 2, status: 'calculated', run_purpose: 'regular' }, isCalculated: true, calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [] } as unknown as ComponentProps<typeof PayRunStepAction>;
  render(<MemoryRouter><details id="payroll-results"><summary>Results</summary><button>Approve reviewed payroll</button></details><PayRunStepAction {...props} /></MemoryRouter>);
  const link = screen.getByRole('link', { name: 'Review and approve payroll' });
  expect(link.getAttribute('href')).toContain('#payroll-results');
  await userEvent.click(link);
  expect(document.querySelector<HTMLDetailsElement>('#payroll-results')?.open).toBe(true);
  expect(screen.getByRole('button', { name: 'Approve reviewed payroll' })).toBeTruthy();
});

it.each([
  ['draft', 'hours', 'calculate', 'Calculating…', 'Calculating payroll for 1 employee…'],
  ['calculated', 'hours', 'calculate', 'Recalculating…', 'Recalculating payroll for 1 employee…'],
  ['calculated', 'results', 'approve', 'Approving…', 'Approving payroll…'],
  ['approved', 'commit', 'commit', 'Committing…', 'Committing payroll…'],
] as const)('announces %s %s work only on the action actually in progress', (status, step, processingAction, label, message) => {
  const props = { step, companyId: 1, payPeriod: { id: 2, status, run_purpose: 'regular' }, isDraft: status === 'draft', isCalculated: status === 'calculated', isApproved: status === 'approved', processing: true, processingAction,
    hasManualHours: true, calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [] } as unknown as ComponentProps<typeof PayRunStepAction>;
  render(<MemoryRouter><PayRunStepAction {...props} /></MemoryRouter>);
  const button = screen.getByRole('button', { name: label });
  expect(button).toHaveProperty('disabled', true);
  expect(button.getAttribute('aria-busy')).toBe('true');
  expect(button.querySelector('svg[aria-hidden="true"]')).toBeTruthy();
  const statusLine = screen.getByRole('status');
  expect(statusLine.getAttribute('aria-live')).toBe('polite');
  expect(statusLine.lastElementChild?.textContent).toContain(message);
});

it('does not label approval as busy while a calculation is running', () => {
  const props = { step: 'results', companyId: 1, payPeriod: { id: 2, status: 'calculated' }, isCalculated: true, processing: true, processingAction: 'calculate', calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [] } as unknown as ComponentProps<typeof PayRunStepAction>;
  render(<MemoryRouter><PayRunStepAction {...props} /></MemoryRouter>);
  expect(screen.getByRole('button', { name: 'Approve' })).toHaveProperty('disabled', true);
  expect(screen.getByRole('button', { name: 'Approve' }).getAttribute('aria-busy')).toBeNull();
});

it('shows unapproval feedback without marking Commit as busy', () => {
  const props = { companyId: 1, payRunId: 2, payPeriod: { id: 2, status: 'approved', run_purpose: 'regular', excluded_employee_ids: [7] }, isApproved: true, processing: true, processingAction: 'unapprove',
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [], handleUnapprove: vi.fn() } as unknown as ComponentProps<typeof PayRunProcessingActions>;
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  expect(screen.getAllByRole('button', { name: 'Unapproving…' }).every(button => button.getAttribute('aria-busy') === 'true' && (button as HTMLButtonElement).disabled)).toBe(true);
  expect(screen.getAllByRole('status').some(status => status.lastElementChild?.textContent === 'Unapproving payroll…')).toBe(true);
  expect(screen.getByRole('button', { name: 'Commit' }).getAttribute('aria-busy')).toBeNull();
});

it('closes the menu and focuses its summary before opening the approval dialog', async () => {
  const unapprove = vi.fn(() => {
    expect(document.activeElement).toBe(screen.getByLabelText('More payroll actions'));
  });
  const props = { companyId: 1, payRunId: 2, payPeriod: { id: 2, status: 'approved', run_purpose: 'regular' }, isApproved: true,
    calculationFailures: [], payrollItems: [{ id: 1 }], standaloneLoanConflicts: [], handleUnapprove: unapprove } as unknown as ComponentProps<typeof PayRunProcessingActions>;
  render(<MemoryRouter><PayRunProcessingActions {...props} /></MemoryRouter>);
  const summary = screen.getByLabelText('More payroll actions');
  await userEvent.click(summary);
  await userEvent.click(screen.getByRole('button', { name: 'Roll back approval' }));
  expect(summary.closest('details')).toHaveProperty('open', false);
  expect(unapprove).toHaveBeenCalledOnce();
});

function finishedHeader(overrides: Partial<ComponentProps<typeof PayRunProcessingActions>> = {}) {
  return calculatedHeader({
    isCalculated: false, isCommitted: true, canEditPayPeriod: false, returnTo: '/companies/1/pay-runs',
    payPeriod: { id: 2, status: 'committed', run_purpose: 'regular', cycle: 'regular', can_issue_corrective_paycheck: true } as ComponentProps<typeof PayRunProcessingActions>['payPeriod'],
    payrollItems: [{ id: 1, employment_type: 'hourly' }] as ComponentProps<typeof PayRunProcessingActions>['payrollItems'],
    ...overrides,
  });
}

it('points a finished regular payroll to Results to fix one person’s pay', () => {
  render(<MemoryRouter><PayRunProcessingActions {...finishedHeader()} /></MemoryRouter>);
  const link = screen.getByRole('link', { name: 'Fix one person’s pay' });
  expect(link.getAttribute('href')).toMatch(/^\/companies\/1\/pay-runs\/2\/work\?.*#payroll-results$/);
  expect(screen.getByRole('link', { name: 'Paychecks' })).toBeTruthy();
});

it.each([
  ['a voided payroll', { isVoided: true }],
  ['a payroll that isn’t finished', { isCommitted: false, isCalculated: true }],
  ['a user who can’t correct paychecks', { payPeriod: { id: 2, status: 'committed', run_purpose: 'regular', cycle: 'regular', can_issue_corrective_paycheck: false } }],
  ['a bonus-only run', { payPeriod: { id: 2, status: 'committed', run_purpose: 'bonus', cycle: 'supplemental', can_issue_corrective_paycheck: true } }],
  ['contractors only', { payrollItems: [{ id: 1, employment_type: 'contractor' }] }],
  ['only voided paychecks', { payrollItems: [{ id: 1, employment_type: 'hourly', voided: true }] }],
  ['only reversed paychecks', { payrollItems: [{ id: 1, employment_type: 'hourly', payroll_included: false }] }],
] as const)('leaves out Fix one person’s pay for %s', (_label, overrides) => {
  render(<MemoryRouter><PayRunProcessingActions {...finishedHeader(overrides as Partial<ComponentProps<typeof PayRunProcessingActions>>)} /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Fix one person’s pay' })).toBeNull();
});

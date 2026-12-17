const labels: Record<string, string> = {
  // No pay period exists yet, so nothing is being prepared.
  not_started: 'Not started yet',
  pending: 'Ready for your review',
  approved: 'Client approved',
  changes_requested: 'Changes requested',
  committed: 'Finalized',
  locked: 'Imported (read-only)',
};

export function clientPayrollStatus(status?: string | null): string {
  return status && Object.hasOwn(labels, status) ? labels[status] : 'Being prepared';
}

/**
 * The badge for a period in Pay period files. Before a pay run exists, where the
 * files stand ("Sent to Cornerstone", "In review") says more than "Not started yet".
 */
export function portalPeriodStatus(period: { status: string; status_label: string; client_payroll_status?: string | null }, acceptsFiles: boolean): string {
  if (!period.client_payroll_status) return period.status_label;
  if (period.client_payroll_status === 'not_started' && (acceptsFiles || period.status !== 'waiting_for_files')) return period.status_label;
  return clientPayrollStatus(period.client_payroll_status);
}

/** Until Cornerstone creates the pay period, its pay date is only expected from the schedule. */
export function payDateLabel(status?: string | null): string {
  return status === 'not_started' ? 'Expected pay date' : 'Pay date';
}

const runPurposeLabels: Record<string, string> = {
  bonus: 'Bonus',
  off_cycle_tips: 'Off-cycle tips',
  commission: 'Commission',
  adjustment: 'Adjustment',
  correction: 'Correction',
  final: 'Final',
};

export function clientRunPurposeLabel(period: {
  run_purpose?: string | null;
  cycle?: string | null;
  correction_status?: string | null;
}): string | null {
  if (period.correction_status === 'correction') return 'Correction';
  if (period.run_purpose && period.run_purpose !== 'regular') {
    if (Object.hasOwn(runPurposeLabels, period.run_purpose)) {
      return runPurposeLabels[period.run_purpose];
    }
    const words = period.run_purpose.replaceAll('_', ' ');
    return words.charAt(0).toUpperCase() + words.slice(1);
  }
  if (period.cycle === 'supplemental') return 'Off-cycle';
  return null;
}

export function clientPayRunStatus(period: {
  status: string;
  test_workspace_role?: string | null;
  client_review_status?: string | null;
}): string {
  if (period.status === 'committed' || period.test_workspace_role === 'baseline') return clientPayrollStatus('committed');
  return clientPayrollStatus(period.client_review_status ??
    (period.status === 'approved' ? 'preparing' : period.status));
}

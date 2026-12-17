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

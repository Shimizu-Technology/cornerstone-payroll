// A pay run's commit or payment release was refused, or a client approval
// hit changed employee time. Time-check panels on every tab reload so none
// keeps showing an outdated answer (p2.10).
export const PAYROLL_SOURCE_FRESHNESS_EVENT = 'payroll:source-freshness-changed';

const PAYROLL_RELEASE_PATH = /\/admin\/(pay_periods\/\d+\/(commit|checks|check_print_runs|override_client_approval|record_client_approval)|payroll_items\/\d+\/(check|reprint|direct_deposit\/confirm_payment)|check_print_runs\/\d+)/;

export function notifyPayrollSourceFreshness() {
  globalThis.window?.dispatchEvent(new CustomEvent(PAYROLL_SOURCE_FRESHNESS_EVENT));
}

export function isPayrollReleaseRefusal(url: string, status: number) {
  return (status === 409 || status === 422) && PAYROLL_RELEASE_PATH.test(url);
}

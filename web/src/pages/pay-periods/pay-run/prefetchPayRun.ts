import { employeesApi, forgetPrefetch, payPeriodsApi, prefetchReads } from '@/services/api';
import type { PayPeriod } from '@/types';

// Opening a pay run used to wait for the run, then for the processing code,
// then for the worksheet's reads, then for the reads that depend on the run's
// status: four round trips before the page was usable. These start the later
// reads as soon as the workspace knows it needs them. Each call must match the
// read it stands in for exactly (same endpoint, parameters in the same order,
// same client), or the screen simply asks again. A prefetch is only a head
// start, so nothing here may stop the pay run from opening.
function headStart(reads: () => void): void {
  try {
    prefetchReads(reads);
  } catch {
    // The screen's own reads still run.
  }
}

// The worksheet reads in usePayRunController's loadPayPeriod, which need only the run's id.
function worksheetReads(payRunId: number): void {
  void employeesApi.list({ eligible_pay_period_id: payRunId, per_page: 100, page: 1 });
  void payPeriodsApi.liabilities(payRunId);
  void payPeriodsApi.payrollFieldInputs(payRunId);
  void payPeriodsApi.getLoanSchedule(payRunId);
}

export function prefetchPayRunWorksheet(payRunId: number): void {
  headStart(() => worksheetReads(payRunId));
}

/**
 * The reads that depend on the run's status, each only where its panel mounts:
 * the commit receipt where the receipt card shows, and the comparison and
 * corrective supplementals where the processing worksheet opens.
 */
export function prefetchPayRunStatusReads(
  payRun: Pick<PayPeriod, 'id' | 'status' | 'cycle'>,
  companyId: number,
  mounts: { worksheet: boolean; receipt: boolean },
): void {
  const regular = payRun.cycle !== 'supplemental';
  headStart(() => {
    if (mounts.receipt && payRun.status === 'committed') void payPeriodsApi.receipt(payRun.id, companyId);
    if (!mounts.worksheet || !regular) return;
    if (['calculated', 'approved', 'committed'].includes(payRun.status)) void payPeriodsApi.comparison(payRun.id);
    if (payRun.status === 'committed') void payPeriodsApi.supplementalPayPeriods(payRun.id);
  });
}

/** For a run whose worksheet won't open (retired, baseline, failed or replaced load): none of its reads may be served later. */
export function forgetPayRunWorksheet(payRunId: number): void {
  try {
    forgetPrefetch(() => worksheetReads(payRunId));
  } catch {
    // Nothing was prefetched.
  }
}

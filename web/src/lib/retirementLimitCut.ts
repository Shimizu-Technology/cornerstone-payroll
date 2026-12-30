import type { PayrollItem } from '@/types';

export interface RetirementLimitCut {
  label: '401(k)' | 'Roth 401(k)';
  requested: number;
  applied: number;
}

const BUCKETS = [['traditional', '401(k)'], ['roth', 'Roth 401(k)']] as const;

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

// The calculator saves which contributions the yearly deferral limit cut on
// this paycheck (the same reason the pay run's 401(k) limit warning uses).
// Older paychecks didn't save it, so nothing is shown for them.
export function retirementLimitCuts(item: Pick<PayrollItem, 'retirement_rule_snapshot'>): RetirementLimitCut[] {
  const snapshot = record(item.retirement_rule_snapshot);
  const limited = Array.isArray(snapshot?.yearly_limit_cut) ? snapshot.yearly_limit_cut.map(String) : [];
  if (!snapshot || limited.length === 0) return [];
  const requested = record(snapshot.requested) ?? {};
  const applied = record(snapshot.applied) ?? {};
  return BUCKETS.flatMap(([bucket, label]) => {
    if (!limited.includes(bucket)) return [];
    const asked = Number(requested[bucket] ?? 0);
    const kept = Number(applied[bucket] ?? 0);
    return Number.isFinite(asked) && Number.isFinite(kept) && asked - kept > 0.005 ? [{ label, requested: asked, applied: kept }] : [];
  });
}

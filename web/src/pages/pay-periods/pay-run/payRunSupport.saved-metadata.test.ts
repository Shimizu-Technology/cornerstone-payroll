import { expect, it } from 'vitest';
import type { PayPeriod } from '@/types';
import { applySavedPayPeriodMetadata } from './payRunSupport';

const loaded = {
  id: 9, status: 'calculated', run_purpose: 'bonus',
  supplemental_withholding: { resolution: { method: 'flat_rate', source: 'platform' } },
  payroll_items: [ { id: 1, employee_id: 7, withholding_tax: 55 } ],
} as unknown as PayPeriod;

it('returns a run to draft after a method change even when the reload fails, keeping its paychecks', () => {
  const saved = { id: 9, status: 'draft', run_purpose: 'bonus',
    supplemental_withholding: { resolution: { method: 'aggregate', source: 'run' } } } as unknown as PayPeriod;
  const applied = applySavedPayPeriodMetadata(loaded, saved)!;

  expect(applied.status).toBe('draft');
  expect(applied.supplemental_withholding?.resolution.method).toBe('aggregate');
  expect(applied.payroll_items).toBe(loaded.payroll_items);
});

it('ignores a saved run that is no longer the one on screen', () => {
  expect(applySavedPayPeriodMetadata(loaded, { id: 10, status: 'draft' } as unknown as PayPeriod)).toBe(loaded);
  expect(applySavedPayPeriodMetadata(null, { id: 9 } as unknown as PayPeriod)).toBeNull();
});

import { expect, it } from 'vitest';
import { usualDeductionsTaken } from './usual-deductions-taken';

const regular = { id: 1, record_type: 'native' as const, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'committed' as const, includes_recurring_items: true };
const bonus = (pay_date: string) => ({ start_date: '', end_date: '', pay_date });

it('finds the payday that already took them: same payday, or the period the new payday falls in', () => {
  expect(usualDeductionsTaken([regular], bonus('2026-12-31'))?.id).toBe(1);
  expect(usualDeductionsTaken([regular], bonus('2026-12-20'))?.id).toBe(1);
  expect(usualDeductionsTaken([regular], { start_date: '2026-12-20', end_date: '2027-01-02', pay_date: '2027-01-05' })?.id).toBe(1);
  expect(usualDeductionsTaken([regular], bonus('2027-01-05'))).toBeNull();
  expect(usualDeductionsTaken([regular], bonus(''))).toBeNull();
});

it('leaves out runs that took none, were voided or never pay anyone, and the run itself', () => {
  const others = [
    { ...regular, includes_recurring_items: false }, { ...regular, correction_status: 'voided' as const }, { ...regular, parallel_run: true },
    { ...regular, test_workspace_role: 'practice' as const }, { ...regular, record_type: 'imported' as const },
  ];
  expect(usualDeductionsTaken(others, bonus('2026-12-31'))).toBeNull();
  expect(usualDeductionsTaken([regular], { ...bonus('2026-12-31'), id: 1 })).toBeNull();
});

it('names a finished payday before one still being worked on', () => {
  const draft = { ...regular, id: 2, status: 'draft' as const };
  expect(usualDeductionsTaken([draft, regular], bonus('2026-12-31'))?.id).toBe(1);
  expect(usualDeductionsTaken([draft], bonus('2026-12-31'))?.id).toBe(2);
});

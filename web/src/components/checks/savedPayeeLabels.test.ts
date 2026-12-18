// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import { savedPayeeError } from '@/services/check-payees';
import { defaultTemplatePeriod, memoPatternProblem, periodLabel, renderMemoPattern } from './savedPayeeLabels';

describe('saved payee helpers', () => {
  it('defaults to the last full period, so January defaults to December of the prior year', () => {
    expect(defaultTemplatePeriod('month', '2027-01-05')).toEqual({ tax_year: 2026, tax_month: 12 });
    expect(defaultTemplatePeriod('month', '2026-12-18')).toEqual({ tax_year: 2026, tax_month: 11 });
    expect(defaultTemplatePeriod('quarter', '2027-02-01')).toEqual({ tax_year: 2026, tax_quarter: 4 });
    expect(defaultTemplatePeriod('quarter', '2026-12-18')).toEqual({ tax_year: 2026, tax_quarter: 3 });
    expect(defaultTemplatePeriod('year', '2026-12-18')).toEqual({ tax_year: 2025 });
    expect(defaultTemplatePeriod('none', '2026-12-18')).toEqual({});
  });

  it('renders memo patterns like the server and flags placeholders the period can’t fill', () => {
    expect(renderMemoPattern('{Month} {Year} GRT', { tax_year: 2026, tax_month: 11 })).toBe('November 2026 GRT');
    expect(renderMemoPattern('{Quarter}  {Year}', { tax_year: 2026, tax_quarter: 3 })).toBe('Q3 2026');
    expect(memoPatternProblem('{Month} {Year} GRT', 'month')).toBeNull();
    expect(memoPatternProblem('{Month} GRT', 'year')).toBe('{Month} needs a monthly template.');
    expect(memoPatternProblem('{Day} GRT', 'month')).toMatch(/isn't a placeholder/);
    expect(memoPatternProblem('{Year GRT', 'year')).toBe('A brace is missing its pair.');
    expect(periodLabel({ payment_period_type: 'quarter', tax_year: 2026, tax_month: null, tax_quarter: 2 })).toBe('Q2 2026');
  });

  it('turns refusals into inline messages', () => {
    expect(savedPayeeError(new ApiError('x', 409, undefined, { code: 'organization_changed' }))).toMatchObject({ needsRefresh: true });
    expect(savedPayeeError(new ApiError('x', 422, undefined, { errors: ['Name can\'t be blank'] })))
      .toEqual({ message: 'Name can\'t be blank', needsRefresh: false, validation: ['Name can\'t be blank'] });
    expect(savedPayeeError(new ApiError('Saved payee not found', 404, undefined, { error: 'Saved payee not found' }))).toMatchObject({ needsRefresh: true });
    expect(savedPayeeError(new Error('offline')).message).toBe('offline');
  });
});

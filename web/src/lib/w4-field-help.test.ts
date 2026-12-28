import { describe, expect, it } from 'vitest';
import { w4FieldHelp } from './w4-field-help';

describe('w4FieldHelp', () => {
  it('names where to look on a 2019 or older W-4 as well as a 2020 one', () => {
    expect(w4FieldHelp.extra_withholding).toMatch(/line 4\(c\).*line 6 on a 2019 or older W-4/);
    expect(w4FieldHelp.filing_status).toMatch(/Step 1\(c\).*line 3 on a 2019 or older W-4/);
    for (const key of ['multiple_jobs', 'dependent_credit', 'other_income', 'deductions'] as const) {
      expect(w4FieldHelp[key]).toContain('2019 or older W-4');
    }
  });
});

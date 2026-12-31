import { describe, expect, it } from 'vitest';
import { checkNumberNamedInError, sequentialCheckNumbers, checkNumberConflictHelp, nextFreeNumbersLabel, putBackCheckNumbersLabel } from './checkNumberDrafts';

describe('sequentialCheckNumbers', () => {
  it('counts up from the first number and keeps its leading zeros', () => {
    expect(sequentialCheckNumbers('03127', 4)).toEqual({ numbers: ['03127', '03128', '03129', '03130'] });
    expect(sequentialCheckNumbers(' 0999 ', 2)).toEqual({ numbers: ['0999', '1000'] });
    expect(sequentialCheckNumbers('3127', 2)).toEqual({ numbers: ['3127', '3128'] });
  });

  it('refuses a start that is not a usable check number', () => {
    expect(sequentialCheckNumbers('', 2)).toHaveProperty('error');
    expect(sequentialCheckNumbers('31a', 2)).toHaveProperty('error');
    expect(sequentialCheckNumbers('0', 2)).toHaveProperty('error');
    expect(sequentialCheckNumbers('9999999', 2)).toHaveProperty('error');
  });
});

describe('checkNumberNamedInError', () => {
  it('finds the number a collision refusal names', () => {
    expect(checkNumberNamedInError('Check number 3129 is already used by another non-employee check')).toBe('3129');
    expect(checkNumberNamedInError('Could not save')).toBeNull();
  });
});

describe('help after a refused check number', () => {
  it('names the numbers on each button', () => {
    expect(putBackCheckNumbersLabel(['3066', '3063', '3065', '3064'])).toBe('Put back 3063–3066');
    expect(putBackCheckNumbersLabel(['3063'])).toBe('Put back 3063');
    expect(putBackCheckNumbersLabel([''])).toBe('Clear this number');
    expect(putBackCheckNumbersLabel(['', '3063'])).toBe('Put back saved numbers');
    expect(nextFreeNumbersLabel(['3067'])).toBe('Use 3067');
    expect(nextFreeNumbersLabel(['3067', '3069'])).toBe('Use 3067, 3069');
    expect(nextFreeNumbersLabel(['1', '3', '5', '7', '9'])).toBe('Use the next free numbers, from 1');
  });

  it("says a voided check's number can't be used again, and only offers what the screen has", () => {
    const voided = { number: '3059', description: 'voided check #3059', live: false };
    expect(checkNumberConflictHelp(voided, { canPutBack: true, canUseNext: true }))
      .toBe("Check #3059 can't be used again. It belongs to voided check #3059. Put back the saved numbers, or use the next free numbers.");
    expect(checkNumberConflictHelp(voided, { canPutBack: false, canUseNext: false }))
      .toBe("Check #3059 can't be used again. It belongs to voided check #3059. Type a different number.");
  });
});

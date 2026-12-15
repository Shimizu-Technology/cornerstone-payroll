import { describe, expect, it } from 'vitest';
import { checkNumberNamedInError, sequentialCheckNumbers } from './checkNumberDrafts';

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

// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { itemKeyFor } from './closeout-checklists';

describe('itemKeyFor', () => {
  it('builds a valid firm key from a name, never in the company namespace', () => {
    expect(itemKeyFor('Confirm EFTPS deposit', [])).toBe('confirm_eftps_deposit');
    expect(itemKeyFor('941 filing', [])).toBe('item_941_filing');
    expect(itemKeyFor('Company match', [])).toBe('firm_company_match');
    expect(itemKeyFor('!!!', [])).toBe('item');
    // Accents fold into their letters instead of splitting the word.
    expect(itemKeyFor('Résumé review', [])).toBe('resume_review');
  });

  it('prefixes company items and keeps keys unique and within 64 characters', () => {
    expect(itemKeyFor('401(k) remittance', [], 'company_')).toBe('company_401_k_remittance');
    expect(itemKeyFor('Remit dues', ['company_remit_dues'], 'company_')).toBe('company_remit_dues_2');
    expect(itemKeyFor('', [], 'company_')).toBe('company_item');
    const long = itemKeyFor('a'.repeat(200), []);
    expect(long.length).toBeLessThanOrEqual(64);
    expect(long).toMatch(/^[a-z][a-z0-9_]*$/);
  });
});

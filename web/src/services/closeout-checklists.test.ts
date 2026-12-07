// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { itemKeyFor, newFirmItemKey } from './closeout-checklists';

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

describe('newFirmItemKey', () => {
  it('adds a random suffix so a re-added name never reuses an archived item’s key', () => {
    const first = newFirmItemKey('Confirm EFTPS deposit', ['confirm_eftps_deposit']);
    expect(first).toMatch(/^confirm_eftps_deposit_[a-z0-9]{6}$/);
    expect(first).not.toBe('confirm_eftps_deposit');
    expect(newFirmItemKey('Confirm EFTPS deposit', [])).not.toBe(first);
  });

  it('stays within the API key format and out of the company namespace', () => {
    for (const label of ['a'.repeat(200), 'Company match', '401(k)', '']) {
      const key = newFirmItemKey(label, []);
      expect(key).toMatch(/^[a-z][a-z0-9_]{0,63}$/);
      expect(key.startsWith('company_')).toBe(false);
    }
  });
});

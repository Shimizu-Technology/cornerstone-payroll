// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { isViewOnlyLink } from '@/services/tax-portal';
import { basisChoices, parseProfileId, portalPath, profileLabels, returnTitle } from './tax-portal';

describe('portalPath', () => {
  it('keeps the acting profile and extra values in the query', () => {
    expect(portalPath('/returns', 11)).toBe('/returns?profile=11');
    expect(portalPath('/returns', null)).toBe('/returns');
    expect(portalPath('/consents/4', 11, { signed: '1' })).toBe('/consents/4?signed=1&profile=11');
  });
});

describe('parseProfileId', () => {
  it('accepts positive whole numbers only', () => {
    expect(parseProfileId('12')).toBe(12);
    expect(parseProfileId('0')).toBeNull();
    expect(parseProfileId('-1')).toBeNull();
    expect(parseProfileId('1e3')).toBeNull();
    expect(parseProfileId(null)).toBeNull();
  });
});

describe('profileLabels', () => {
  it('names each profile and numbers look-alikes', () => {
    const labels = profileLabels([
      { id: 1, relationship: 'self' }, { id: 2, relationship: 'business_owner' }, { id: 3, relationship: 'business_owner' },
    ]);
    expect([...labels.values()]).toEqual(['Your own taxes', 'Your business (1)', 'Your business (2)']);
  });
});

describe('returnTitle', () => {
  it('reads as a person would say it', () => {
    expect(returnTitle({ tax_year: 2026, return_type: 'individual', form_type: '1040' })).toBe('2026 Individual return (Form 1040)');
    expect(returnTitle({ tax_year: 2025, return_type: 'notice', form_type: null })).toBe('2025 Response to a tax notice');
  });
});

describe('isViewOnlyLink', () => {
  it('treats Form 8821 and consent-to-share links as view only', () => {
    expect(isViewOnlyLink({ authorization_basis: 'form_8821' })).toBe(true);
    expect(isViewOnlyLink({ authorization_basis: 'sec_7216_disclosure_consent' })).toBe(true);
    expect(isViewOnlyLink({ authorization_basis: 'form_2848_poa' })).toBe(false);
    expect(isViewOnlyLink({ authorization_basis: 'self' })).toBe(false);
  });
});

describe('basisChoices', () => {
  const individual = { client_type: 'individual' as const, filing_status: 'single' };
  it('needs no basis for the taxpayer', () => {
    expect(basisChoices('self', individual)).toEqual([]);
  });
  it('offers a joint-return spouse only on a joint individual return', () => {
    expect(basisChoices('spouse', { client_type: 'individual', filing_status: 'married_filing_jointly' })[0]).toBe('joint_return_spouse');
    expect(basisChoices('spouse', individual)).not.toContain('joint_return_spouse');
  });
  it('offers a business officer only on a business client', () => {
    expect(basisChoices('business_owner', { client_type: 'business', filing_status: null })[0]).toBe('entity_officer');
    expect(basisChoices('business_owner', individual)).not.toContain('entity_officer');
    expect(basisChoices('parent', individual)).toEqual(['form_2848_poa', 'form_8821', 'sec_7216_disclosure_consent']);
  });
});

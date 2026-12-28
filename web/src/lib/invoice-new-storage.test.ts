// @vitest-environment jsdom

import { beforeEach, describe, expect, it } from 'vitest';
import { clearPriorProviderDrafts } from '@/services/api';
import { invoiceNewStorageKey } from './invoice-new-storage';

beforeEach(() => sessionStorage.clear());

describe('new invoice browser storage', () => {
  it('names the signed-in person, so another sign-in never reads it', () => {
    expect(new Set([invoiceNewStorageKey(3, 1, 7), invoiceNewStorageKey(9, 1, 7), invoiceNewStorageKey(3, 2, 7), invoiceNewStorageKey(3, 1, 8)]).size).toBe(4);
  });

  it('is cleared on sign-out with the other staff drafts', () => {
    sessionStorage.setItem(invoiceNewStorageKey(3, 1, 7), '{"key":"sample"}');
    sessionStorage.setItem('unrelated-key', 'kept');
    clearPriorProviderDrafts();
    expect(sessionStorage.getItem(invoiceNewStorageKey(3, 1, 7))).toBeNull();
    expect(sessionStorage.getItem('unrelated-key')).toBe('kept');
  });
});

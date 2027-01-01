// @vitest-environment jsdom

import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { clearPriorProviderDrafts } from '@/services/api';
import { clientListReturnKey, clientListReturnPath, newClientDraftKey, readReturnsView, writeReturnsView } from './tax-practice';

const mine = { user_id: 3, organization_id: 1 };
const someoneElse = { user_id: 9, organization_id: 1 };
const otherOrganization = { user_id: 3, organization_id: 2 };

beforeEach(() => sessionStorage.clear());

describe('Tax Practice browser storage', () => {
  it('names the user and organization, so another sign-in or organization never reads it', () => {
    sessionStorage.setItem(clientListReturnKey(mine), '?q=sample');
    expect(clientListReturnPath(mine)).toBe('/tax/clients?q=sample');
    expect(clientListReturnPath(someoneElse)).toBe('/tax/clients');
    expect(clientListReturnPath(otherOrganization)).toBe('/tax/clients');
    expect(new Set([newClientDraftKey(mine), newClientDraftKey(someoneElse), newClientDraftKey(otherOrganization)]).size).toBe(3);
  });

  it('is cleared on sign-out with the other staff drafts', () => {
    sessionStorage.setItem(clientListReturnKey(mine), '?q=sample');
    sessionStorage.setItem(newClientDraftKey(mine), '{"first_name":"Sample"}');
    sessionStorage.setItem('unrelated-key', 'kept');
    clearPriorProviderDrafts();
    expect(sessionStorage.getItem(clientListReturnKey(mine))).toBeNull();
    expect(sessionStorage.getItem(newClientDraftKey(mine))).toBeNull();
    expect(sessionStorage.getItem('unrelated-key')).toBe('kept');
  });
});

describe('Returns as a List or a Board', () => {
  beforeEach(() => localStorage.clear());
  afterEach(() => vi.restoreAllMocks());

  it('keeps each person’s own choice in each firm, and keeps it after signing out', () => {
    expect(readReturnsView(mine)).toBeUndefined();
    writeReturnsView(mine, 'board');
    clearPriorProviderDrafts();
    expect(readReturnsView(mine)).toBe('board');
    expect(readReturnsView(someoneElse)).toBeUndefined();
    expect(readReturnsView(otherOrganization)).toBeUndefined();
  });

  it('carries on without a choice when the browser keeps nothing', () => {
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => { throw new Error('blocked'); });
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new Error('blocked'); });
    expect(() => writeReturnsView(mine, 'board')).not.toThrow();
    expect(readReturnsView(mine)).toBeUndefined();
  });
});

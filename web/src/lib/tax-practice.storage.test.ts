// @vitest-environment jsdom

import { beforeEach, describe, expect, it } from 'vitest';
import { clearPriorProviderDrafts } from '@/services/api';
import { clientListReturnKey, clientListReturnPath, newClientDraftKey } from './tax-practice';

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

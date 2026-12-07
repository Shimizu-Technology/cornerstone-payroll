// @vitest-environment jsdom
import { afterEach, expect, it } from 'vitest';
import { authApi } from './api';
afterEach(() => sessionStorage.clear());
it('clears all users and clients history drafts on logout while preserving unrelated session data', () => {
  sessionStorage.setItem('prior-provider-history:1:10', 'private payroll');
  sessionStorage.setItem('prior-provider-history:2:11', 'another payroll');
  sessionStorage.setItem('pay-item-draft:v1:1:10:42', '{"name":"Bonus","dirty":true}');
  sessionStorage.setItem('shared-pay-field-draft:v1:1:10', '{"draft":{"name":"Loan"}}');
  sessionStorage.setItem('unrelated', 'keep');
  authApi.logout();
  expect(sessionStorage.getItem('prior-provider-history:1:10')).toBeNull();
  expect(sessionStorage.getItem('prior-provider-history:2:11')).toBeNull();
  expect(sessionStorage.getItem('pay-item-draft:v1:1:10:42')).toBeNull();
  expect(sessionStorage.getItem('shared-pay-field-draft:v1:1:10')).toBeNull();
  expect(sessionStorage.getItem('unrelated')).toBe('keep');
});

it('clears company and organization package drafts on logout (sign-out and a rejected 401 session both log out)', () => {
  sessionStorage.setItem('company-package-draft:7', '{"reason":"Upgrade"}');
  sessionStorage.setItem('organization-package-draft:1:1', '{"reason":"Firm limit"}');
  sessionStorage.setItem('organization-package-draft:2:5', '{"reason":"Other login"}');
  sessionStorage.setItem('unrelated', 'keep');
  authApi.logout();
  expect(sessionStorage.getItem('company-package-draft:7')).toBeNull();
  expect(sessionStorage.getItem('organization-package-draft:1:1')).toBeNull();
  expect(sessionStorage.getItem('organization-package-draft:2:5')).toBeNull();
  expect(sessionStorage.getItem('unrelated')).toBe('keep');
});

it('clears firm defaults, firm checklist and company checklist drafts on logout', () => {
  sessionStorage.setItem('firm-defaults-draft:2:1', '{"reason":"New tip default"}');
  sessionStorage.setItem('firm-checklist-draft:2:1', '{"templates":[]}');
  sessionStorage.setItem('company-checklist-draft:2:7', '{"items":[]}');
  sessionStorage.setItem('unrelated', 'keep');
  authApi.logout();
  expect(sessionStorage.getItem('firm-defaults-draft:2:1')).toBeNull();
  expect(sessionStorage.getItem('firm-checklist-draft:2:1')).toBeNull();
  expect(sessionStorage.getItem('company-checklist-draft:2:7')).toBeNull();
  expect(sessionStorage.getItem('unrelated')).toBe('keep');
});

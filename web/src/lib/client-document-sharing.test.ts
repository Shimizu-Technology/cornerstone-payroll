import { expect, it } from 'vitest';
import { clientSharing, clientVisibilityLabel, uploadSuccessMessage } from './client-document-sharing';

it.each([
  ['identity', true, false, false],
  ['identity', false, false, false],
  ['employee_onboarding', true, true, false],
  ['employee_onboarding', false, false, false],
  ['direct_deposit', true, true, false],
  ['direct_deposit', undefined, false, false],
  ['misc', false, true, true],
  ['tax_notice', undefined, true, true],
])('%s with the setting %s: can share %s, starts shared %s', (category, setting, canShare, startsShared) => {
  const sharing = clientSharing(category, setting);
  expect(sharing).toMatchObject({ canShare, startsShared });
  if (!canShare) expect(sharing.reason).toBeTruthy();
});

it('labels what the server says over the stored flag', () => {
  expect(clientVisibilityLabel({ visible_to_client: true, client_visibility: 'staff_only' })).toBe('Staff only');
  expect(clientVisibilityLabel({ visible_to_client: true, client_visibility: 'uploader_only' })).toBe('Only the client user who uploaded it can see it');
  expect(clientVisibilityLabel({ visible_to_client: true })).toBe('Visible to client');
});

it('never says a staff-only file was shared', () => {
  expect(uploadSuccessMessage(1, true)).toBe('Document shared successfully');
  expect(uploadSuccessMessage(3, false)).toBe('3 documents saved. Client users can’t see them.');
});

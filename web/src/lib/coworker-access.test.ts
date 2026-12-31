import { expect, it } from 'vitest';
import { coworkerAccessBlock, messageFirmBlock } from './coworker-access';

const open = { supportSession: false, portalMessagesAllowed: true };

it('lets a view-only login message the firm, and leaves asking for a coworker login to a manager', () => {
  const company = { client_view_only: true };
  expect(messageFirmBlock(company, open)).toBeNull();
  expect(coworkerAccessBlock(company, { ...open, isClientViewer: true })).toBe('view_only');
  expect(coworkerAccessBlock({}, { ...open, isClientViewer: false })).toBeNull();
});

it('blocks messages for support staff, a practice copy and a plan without them', () => {
  expect(messageFirmBlock({}, { ...open, supportSession: true })).toBe('support_session');
  expect(messageFirmBlock({ practice_portal: true }, open)).toBe('practice');
  expect(messageFirmBlock({}, { ...open, portalMessagesAllowed: false })).toBe('no_messages');
});

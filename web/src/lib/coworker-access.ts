import type { CompanyListItem } from '@/services/api';

/** The company fields this reads; the menu's company carries the same ones. */
export type CoworkerAccessCompany = Partial<Pick<CompanyListItem, 'client_view_only' | 'practice_portal' | 'active'
  | 'test_workspace_read_only' | 'test_workspace_expired' | 'test_workspace_archived_at' | 'test_workspace_sealed_at' | 'test_workspace_purpose'>>;

export const PORTALS_MODULE = 'company.portals_and_hr';

/**
 * Why this person can't message the firm from here, or null when they can.
 * Most reasons match places the server refuses the message (practice copy, no
 * writes, plan without portal messages). 'support_session' also covers staff
 * signed in as a client manager, whose ordinary messages the server accepts:
 * the link is hidden because staff shouldn't draft one for the client.
 */
export type MessageFirmBlock = 'support_session' | 'practice' | 'no_writes' | 'no_messages';

/** Why "Give a coworker access" isn't offered: asking is the manager's, and the request goes as a message. */
export type CoworkerAccessBlock = 'view_only' | MessageFirmBlock;

/**
 * portalMessagesAllowed: the company's plan lets the client portal write
 * (useEntitlements().permitsCompanyModule('company.portals_and_hr', ...)),
 * true while unknown. The server refuses the message otherwise
 * (ClientPortalAccess#refuse_unentitled_client_portal_write!).
 */
export function messageFirmBlock(company: CoworkerAccessCompany | null | undefined, { supportSession, portalMessagesAllowed }: {
  supportSession: boolean; portalMessagesAllowed: boolean;
}): MessageFirmBlock | null {
  if (supportSession) return 'support_session';
  // A practice copy's messages stay in the copy; they never reach the firm's inbox.
  if (company?.practice_portal) return 'practice';
  // No company loaded yet: nothing says it can't be sent, and the server still checks.
  if (company && (company.active === false || company.test_workspace_read_only || company.test_workspace_expired
    || company.test_workspace_archived_at || company.test_workspace_sealed_at || company.test_workspace_purpose === 'backup_snapshot')) return 'no_writes';
  if (!portalMessagesAllowed) return 'no_messages';
  return null;
}

export function coworkerAccessBlock(company: CoworkerAccessCompany | null | undefined, { isClientViewer, ...rest }: {
  isClientViewer: boolean; supportSession: boolean; portalMessagesAllowed: boolean;
}): CoworkerAccessBlock | null {
  if (isClientViewer || company?.client_view_only) return 'view_only';
  return messageFirmBlock(company, rest);
}

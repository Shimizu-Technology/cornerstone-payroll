import type { CompanyListItem } from '@/services/api';

/** The company fields this reads; the menu's company carries the same ones. */
export type CoworkerAccessCompany = Partial<Pick<CompanyListItem, 'client_view_only' | 'practice_portal' | 'active'
  | 'test_workspace_read_only' | 'test_workspace_expired' | 'test_workspace_archived_at' | 'test_workspace_sealed_at' | 'test_workspace_purpose'>>;

export const PORTALS_MODULE = 'company.portals_and_hr';

/**
 * Why "Give a coworker access" can't send its message here, or null when it
 * can. The request goes to the firm as a portal message, so it is offered
 * only where that message would be accepted.
 */
export type CoworkerAccessBlock = 'view_only' | 'support_session' | 'practice' | 'no_writes' | 'no_messages';

/**
 * portalMessagesAllowed: the company's plan lets the client portal write
 * (useEntitlements().permitsCompanyModule('company.portals_and_hr', ...)),
 * true while unknown. The server refuses the message otherwise
 * (ClientPortalAccess#refuse_unentitled_client_portal_write!).
 */
export function coworkerAccessBlock(company: CoworkerAccessCompany | null | undefined, { isClientViewer, supportSession, portalMessagesAllowed }: {
  isClientViewer: boolean; supportSession: boolean; portalMessagesAllowed: boolean;
}): CoworkerAccessBlock | null {
  if (isClientViewer || company?.client_view_only) return 'view_only';
  if (supportSession) return 'support_session';
  // A practice copy's messages stay in the copy; they never reach the firm's inbox.
  if (company?.practice_portal) return 'practice';
  // No company loaded yet: nothing says it would be refused, and the server still checks.
  if (company && (company.active === false || company.test_workspace_read_only || company.test_workspace_expired
    || company.test_workspace_archived_at || company.test_workspace_sealed_at || company.test_workspace_purpose === 'backup_snapshot')) return 'no_writes';
  if (!portalMessagesAllowed) return 'no_messages';
  return null;
}

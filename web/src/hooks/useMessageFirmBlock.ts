import { useCompany } from '@/contexts/CompanyContext';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import { messageFirmBlock, PORTALS_MODULE, type MessageFirmBlock } from '@/lib/coworker-access';
import { useSupportSession } from '@/lib/support-session';

/**
 * Why this person can't message the firm about the open company, or null when
 * they can. Any link or button that opens a new message asks this first and
 * shows WhoToCall instead when it's blocked, so nobody writes a message whose
 * Send is refused.
 */
export function useMessageFirmBlock(): MessageFirmBlock | null {
  const { activeCompany, activeCompanyId } = useCompany();
  const supportSession = useSupportSession();
  const { permitsCompanyModule } = useOptionalEntitlements();
  return messageFirmBlock(activeCompany, {
    supportSession, portalMessagesAllowed: permitsCompanyModule(PORTALS_MODULE, activeCompanyId),
  });
}

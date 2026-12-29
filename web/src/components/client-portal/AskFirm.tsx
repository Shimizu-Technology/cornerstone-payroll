import type { ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { MessageSquare } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import { useFirmName } from '@/hooks/useFirmName';
import { coworkerAccessBlock, PORTALS_MODULE } from '@/lib/coworker-access';
import { useSupportSession } from '@/lib/support-session';
import { messageDraftScope, offerDraft } from './messageDrafts';
import { WhoToCall } from './WhoToCall';

/**
 * A way to ask the payroll firm something only it can answer. Where this
 * person can message the firm, the button writes the question into a new
 * message and opens it in Messages, unsent. Everyone else (view-only, a
 * practice copy, no messages on the plan, staff signed in as the client)
 * gets the firm's phone and email instead.
 */
export function AskFirm({ question, subject, body, className = '' }: {
  /** Shown before the firm's phone and email when this person can't message. */
  question: string;
  subject: string;
  body: string;
  className?: string;
}): ReactElement | null {
  const firm = useFirmName();
  const auth = useOptionalAuth();
  const { activeCompany, activeCompanyId } = useCompany();
  const supportSession = useSupportSession();
  const { permitsCompanyModule } = useOptionalEntitlements();
  const navigate = useNavigate();
  const blocked = coworkerAccessBlock(activeCompany, {
    isClientViewer: auth?.isClientViewer === true, supportSession, portalMessagesAllowed: permitsCompanyModule(PORTALS_MODULE, activeCompanyId),
  });
  // Until the company is known there's no conversation to put the question in.
  if (activeCompanyId == null) return null;
  if (blocked) return <WhoToCall question={question} className={className} />;
  return (
    <div className={className}>
      <Button type="button" variant="outline" className="min-h-11"
        // The question only becomes a draft once Messages opens: a page with unsaved changes may ask, and the person may stay.
        onClick={() => navigate('/messages?compose=1', { state: offerDraft(`${messageDraftScope(auth?.user?.id, activeCompanyId)}:new`, { subject, body }) })}>
        <MessageSquare className="mr-2 h-4 w-4" aria-hidden="true" />
        Ask {firm}
      </Button>
    </div>
  );
}

import type { ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { MessageSquare } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useFirmName } from '@/hooks/useFirmName';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { messageDraftScope, offerDraft } from './messageDrafts';
import { WhoToCall } from './WhoToCall';

/**
 * A way to ask the payroll firm something only it can answer. Where this
 * person can message the firm, the button writes the question into a new
 * message and opens it in Messages, unsent. View-only people can too.
 * Everyone else (a practice copy, no messages on the plan, staff signed in as the client)
 * gets the firm's phone and email instead.
 */
export function AskFirm({ question, subject, body, label, className = '' }: {
  /** Shown before the firm's phone and email when this person can't message. */
  question: string;
  subject: string;
  body: string;
  /** What the button says, when "Ask {firm}" wouldn't tell two of them apart. */
  label?: string;
  className?: string;
}): ReactElement | null {
  const firm = useFirmName();
  const auth = useOptionalAuth();
  const { activeCompanyId } = useCompany();
  const navigate = useNavigate();
  const blocked = useMessageFirmBlock();
  // Until the company is known there's no conversation to put the question in.
  if (activeCompanyId == null) return null;
  if (blocked) return <WhoToCall question={question} className={className} />;
  return (
    <div className={className}>
      <Button type="button" variant="outline" className="min-h-11"
        // The question only becomes a draft once Messages opens: a page with unsaved changes may ask, and the person may stay.
        onClick={() => navigate('/messages?compose=1', { state: offerDraft(`${messageDraftScope(auth?.user?.id, activeCompanyId)}:new`, { subject, body }) })}>
        <MessageSquare className="mr-2 h-4 w-4" aria-hidden="true" />
        {label ?? `Ask ${firm}`}
      </Button>
    </div>
  );
}

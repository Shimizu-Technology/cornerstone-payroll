import { useNavigate } from 'react-router';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { messageDraftScope, startDraft } from './messageDrafts';

/** Opens Messages with an unsent message: in the payday's own conversation when it has one, else a new one. */
export function useMessageAboutPayday(threadId: number | null): (message: { subject: string; body: string }) => void {
  const navigate = useNavigate();
  const auth = useOptionalAuth();
  const { activeCompanyId } = useCompany();
  return (message) => {
    const scope = messageDraftScope(auth?.user?.id, activeCompanyId);
    if (threadId) {
      startDraft(`${scope}:thread:${threadId}`, { body: message.body });
      navigate(`/messages?thread_id=${threadId}`);
    } else {
      startDraft(`${scope}:new`, message);
      navigate('/messages');
    }
  };
}

import { useEffect, useState } from 'react';
import { Link } from 'react-router';
import { Header } from '@/components/layout/Header';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import api from '@/services/api';
import { useSupportSession } from '@/lib/support-session';
import { coworkerAccessBlock, PORTALS_MODULE } from '@/lib/coworker-access';
import { useEntitlements } from '@/hooks/useEntitlements';

interface SupportEvent { id: string; description: string; viewed_at: string }

export function SupportAccessLogs() {
  const { activeCompanyId, activeCompany } = useCompany();
  const { isClientViewer } = useAuth();
  const supportSession = useSupportSession();
  const firm = useFirmName();
  // The coworker request goes to the firm as a message, so it's linked only
  // where that message would be accepted (coworkerAccessBlock).
  const { permitsCompanyModule } = useEntitlements();
  const blocked = coworkerAccessBlock(activeCompany, {
    isClientViewer, supportSession, portalMessagesAllowed: permitsCompanyModule(PORTALS_MODULE, activeCompanyId),
  });
  // View-only people can't send messages, so they go through their company's manager.
  const howToAdd = blocked === 'view_only'
    ? `To give a coworker access, ask your company’s manager to contact ${firm}.`
    : blocked === 'practice' || blocked === 'no_writes' || blocked === 'no_messages' ? `To give a coworker access, contact ${firm}.` : null;
  return (
    <>
      <Header title={`Visits from ${firm}`} description={`When ${firm} opens your portal to help you, each visit is listed here. This page doesn't add anyone.${howToAdd ? ` ${howToAdd}` : ''}`} />
      {blocked === null && <p className="px-4 pt-4 text-sm text-neutral-700 sm:px-6 lg:px-8">To add someone at your company, use <Link className="font-semibold text-primary-800 underline" to="/give-coworker-access">Give a coworker access</Link>.</p>}
      {activeCompanyId && <SupportEvents key={activeCompanyId} companyId={activeCompanyId} firm={firm} />}
    </>
  );
}

const date = new Intl.DateTimeFormat('en-US', { dateStyle: 'medium', timeStyle: 'short', timeZone: 'Pacific/Guam' });

function SupportEvents({ companyId, firm }: { companyId: number; firm: string }) {
  const [events, setEvents] = useState<SupportEvent[] | null>(null);
  const [error, setError] = useState(false);
  useEffect(() => {
    const abort = new AbortController();
    void api.get<{ events: SupportEvent[] }>('/client/support_access_logs', undefined, { companyId, signal: abort.signal })
      .then(({ events }) => { if (!abort.signal.aborted) setEvents(events); })
      .catch(() => { if (!abort.signal.aborted) setError(true); });
    return () => abort.abort();
  }, [companyId]);

  return (
    <section className="max-w-3xl p-4 sm:p-6" aria-label="Recent visits">
      {error ? <p role="alert">The visits didn&apos;t load. Refresh the page to try again.</p> :
        events === null ? <p role="status">Loading visits…</p> :
        events.length === 0 ? (
          <div className="space-y-2 text-sm text-neutral-700">
            <p className="font-semibold text-neutral-900">{sentenceStart(firm)} hasn&apos;t opened your portal yet.</p>
            <p>If {firm} opens your portal while helping you, the visit appears here with who opened it and when. These visits are view-only, so nothing can be changed.</p>
          </div>
        ) :
        <ul className="divide-y rounded-lg border bg-white">
          {events.map((event) => (
            <li key={event.id} className="break-words px-4 py-3">
              <p className="font-medium">{event.description}</p>
              <time dateTime={event.viewed_at} className="text-sm text-neutral-600">{date.format(new Date(event.viewed_at))} ChST</time>
            </li>
          ))}
        </ul>}
    </section>
  );
}

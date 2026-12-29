import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { Header } from '@/components/layout/Header';
import { PortalMessagesPanel } from '@/components/client-portal/PortalMessagesPanel';
import { clientPortalThreadsApi, clientDocumentsApi } from '@/services/api';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { useFirmName } from '@/hooks/useFirmName';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';

export function ClientMessages(): ReactElement {
  const firm = useFirmName();
  const viewOnly = useClientViewOnly();
  return (
    <div>
      <Header
        title="Messages"
        description={`All conversations with ${firm}, including pay period questions and file requests.`}
      />
      <div className="space-y-3 p-4 sm:p-6 lg:p-8">
        {/* Change requests are kept apart; this only says where their progress is. */}
        <p className="text-sm text-neutral-700">
          Asked for a change to an employee, like a raise or a new hire? See where it stands in <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2" to="/change-requests">Change requests</Link>.
        </p>
        <PortalMessagesPanel
          api={clientPortalThreadsApi}
          periodApi={clientPayrollSubmissionsApi}
          documents={[]}
          documentsApi={clientDocumentsApi}
          audience="client"
          audienceLabel={firm}
          description={viewOnly ? 'Questions, replies and file requests about your payroll.' : 'Ask a question, reply, or send a file your payroll team asked for.'}
        />
      </div>
    </div>
  );
}

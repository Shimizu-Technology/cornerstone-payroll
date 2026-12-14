import { type ReactElement } from 'react';
import { PageContainer } from '@/components/layout/PageContainer';
import { WorkerStatementsPanel } from '@/components/timekeeping/WorkerStatementsPanel';
import { useCompany } from '@/contexts/CompanyContext';
import { staffStatementsApi } from '@/services/timekeeping-statements';

/**
 * Pay stub requests and links (#880) for staff: requests from the time clock,
 * and a link to any current worker's pay stub at the email on their record.
 * The panel hides itself where the phone clock or pay stubs are off.
 */
export default function TimekeepingPayStubs(): ReactElement {
  const { activeCompanyId } = useCompany();
  return (
    <PageContainer className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Pay stub requests</h1>
        <p className="text-sm text-muted-foreground">
          Requests from the time clock, and pay stub links sent to a worker&apos;s own email.
        </p>
      </div>
      <WorkerStatementsPanel key={activeCompanyId ?? 'none'} statementsApi={staffStatementsApi} audience="staff" />
    </PageContainer>
  );
}

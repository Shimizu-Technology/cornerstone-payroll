

import { PayrollPreviewCard } from '@/components/payroll/PayrollPreviewCard';

import { Button } from '@/components/ui/button';

import { Card } from '@/components/ui/card';

import { ChecksPanel } from '@/components/payroll/ChecksPanel';

import { payRunPath } from '@/lib/routes';

import { PrintHistory } from '@/components/checks/PrintHistory';

import { useLinkedCheck } from '@/components/checks/useLinkedCheck';

import type { PayRunSectionProps } from './usePayRunController';

export function PayRunChecks({
  checkPrintRefreshToken,
  companyId,
  isCommitted,
  loadPayPeriod,
  nonEmployeeChecks,
  paperCheckCount,
  payPeriod,
  returnTo,
  searchTerm,
  setCheckPrintOpen
}: PayRunSectionProps<'checks'>) {
  const linkedCheck = useLinkedCheck();
  return (<>
<PayrollPreviewCard payPeriod={payPeriod} onDownloaded={async () => { await loadPayPeriod(payPeriod.id, true); }} />
{isCommitted && (
          <Card>
            <div className="p-4 border-b flex items-center justify-between gap-3">
              <h3 className="font-semibold text-neutral-900">Checks & direct deposit</h3>
              <Button onClick={() => setCheckPrintOpen(true)} disabled={paperCheckCount === 0 && !nonEmployeeChecks.some((check) => !check.voided)}>Print checks</Button>
            </div>
            <div className="space-y-4 p-4">
              <PrintHistory payPeriodId={payPeriod.id} companyId={companyId} refreshToken={checkPrintRefreshToken} />
              <ChecksPanel {...linkedCheck} onPrintChecks={() => setCheckPrintOpen(true)} timeTrackingReviewHref={`${payRunPath(companyId, payPeriod.id, 'work', { returnTo })}#time-tracking-sync`} payPeriod={payPeriod} searchTerm={searchTerm} refreshToken={checkPrintRefreshToken} onChecksChanged={async () => {
                const result = await loadPayPeriod(payPeriod.id, true);
                if (result === 'failed') throw new Error('Saved checks could not refresh.');
              }} />
            </div>
          </Card>
        )}
  </>);
}

import type { ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { sentenceStart } from '@/lib/firmName';

/** Who is looking at the list, so the help names a step they really have. */
export type NotPaidRecentlyReader =
  | 'staff'
  | 'staff_cannot_end'
  | 'client_managed'
  | 'client_asks_firm'
  | 'client_managed_view_only'
  | 'client_asks_firm_view_only';

/**
 * Said above the "Not paid in 60 days" list: these people may have left, and
 * where someone's employment is ended. That stays on the person's own page.
 */
export function NotPaidRecentlyHelp({ reader, firmName }: { reader: NotPaidRecentlyReader; firmName: string }): ReactElement {
  return (
    <Alert tone="info" className="mb-4">
      <p className="font-semibold">These people may have left</p>
      <p>They’re still active but have no payday in the last 60 days. {nextStep(reader, firmName)}</p>
    </Alert>
  );
}

function nextStep(reader: NotPaidRecentlyReader, firmName: string): ReactElement {
  switch (reader) {
    case 'staff':
      return <>If someone left, open them and choose <strong>Terminate</strong>. If they still work there, there’s nothing to do.</>;
    case 'staff_cannot_end':
      return <>Your login can’t end someone’s employment. If someone left, a manager or admin can do it on the person’s page.</>;
    case 'client_managed':
      return <>If someone left, open them and choose <strong>Terminate</strong>. If they still work for you, there’s nothing to do.</>;
    case 'client_asks_firm':
      return <>If someone left, open them and choose <strong>Someone left</strong>. {sentenceStart(firmName)} takes them off payroll. If they still work for you, there’s nothing to do.</>;
    case 'client_managed_view_only':
      return <>Your login can look but not change anything. If someone left, a manager at your company can end their employment on the person’s page.</>;
    case 'client_asks_firm_view_only':
      return <>Your login can look but not change anything. If someone left, a manager at your company can tell {firmName} on the person’s page.</>;
  }
}

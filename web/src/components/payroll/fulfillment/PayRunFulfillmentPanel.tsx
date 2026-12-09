import { Component, useState, type ReactElement, type ReactNode } from 'react';
import { ClipboardCheck } from 'lucide-react';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { FulfillmentChecklist } from './FulfillmentChecklist';

interface PayRunFulfillmentPanelProps {
  companyId: number;
  payPeriodId: number;
}

class FulfillmentBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  render() {
    return this.state.failed ? null : this.props.children;
  }
}

/**
 * Post-commit fulfillment steps on a committed pay run: editable while Run
 * deadlines & cycle reminders is on, read-only history and proof after, and
 * an Initialize action for a recent run committed before it was turned on.
 */
export function PayRunFulfillmentPanel({ companyId, payPeriodId }: PayRunFulfillmentPanelProps): ReactElement {
  // Hidden until loaded, and for runs with nothing to track or start; real load
  // failures (network/500) still reveal the card so staff see the Retry action.
  const [visible, setVisible] = useState(false);
  const [loadFailed, setLoadFailed] = useState(false);
  return (
    <FulfillmentBoundary>
      <Card className="min-w-0" data-testid="pay-run-fulfillment-panel" hidden={!visible && !loadFailed}>
        <CardHeader>
          <div className="flex items-center gap-3">
            <ClipboardCheck className="h-5 w-5 text-primary-700" aria-hidden="true" />
            <CardTitle>Check prep, drop-off & delivery</CardTitle>
          </div>
        </CardHeader>
        <CardContent>
          <FulfillmentChecklist companyId={companyId} payPeriodId={payPeriodId} hideOnUnavailable
            onLoadError={setLoadFailed}
            onLoaded={view => {
              setLoadFailed(false);
              setVisible(view.steps.length > 0 || view.custom_items.length > 0 || view.can_initialize);
            }} />
        </CardContent>
      </Card>
    </FulfillmentBoundary>
  );
}

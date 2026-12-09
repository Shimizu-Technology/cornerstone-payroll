import type { ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import { TRANSMITTAL_STATUS_LABELS } from '@/lib/tax-practice';
import type { TransmittalStatus } from '@/services/tax-practice-work';

export function TransmittalStatusBadge({ status }: { status: TransmittalStatus }): ReactElement {
  return <Badge variant={status === 'acknowledged' ? 'success' : status === 'sent' ? 'info' : 'default'}>{TRANSMITTAL_STATUS_LABELS[status]}</Badge>;
}

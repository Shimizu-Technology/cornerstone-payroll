import type { ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import type { IntakeSubmissionStatus } from '@/services/tax-intake-review';
import { INTAKE_STATUS_LABELS } from './intakeCopy';

const VARIANTS: Record<IntakeSubmissionStatus, 'warning' | 'success' | 'info' | 'default'> = {
  pending_review: 'warning',
  approved_new: 'success',
  merged: 'info',
  kept_separate: 'info',
  rejected: 'default',
};

export function IntakeStatusBadge({ status }: { status: IntakeSubmissionStatus }): ReactElement {
  return <Badge variant={VARIANTS[status]}>{INTAKE_STATUS_LABELS[status]}</Badge>;
}

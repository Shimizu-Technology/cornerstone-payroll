import { Badge } from '@/components/ui/badge';
import { ATTENDANCE_LABELS, type AttendanceSummary } from '@/services/timekeeping-schedule';

/**
 * Text badge for the attendance evidence captured at clock-in: Early, On
 * time, Late, or unscheduled work that either needs review or is exempt under
 * Flexible hours. The label carries the meaning, never the color alone.
 */
export function AttendanceBadge({ attendance }: { attendance: AttendanceSummary | null | undefined }) {
  if (!attendance) return null;
  if (attendance.status === 'unscheduled') {
    return attendance.unscheduled_review_required
      ? <Badge variant="warning">Unscheduled – needs review</Badge>
      : <Badge variant="outline">Unscheduled – flexible hours</Badge>;
  }
  return <Badge variant={attendance.status === 'late' ? 'danger' : 'success'}>{ATTENDANCE_LABELS[attendance.status]}</Badge>;
}

import { Badge } from '@/components/ui/badge';
import { ATTENDANCE_LABELS, type AttendanceSummary } from '@/services/timekeeping-schedule';

/**
 * Text badge for the attendance evidence captured at clock-in: Early, On
 * time, Late, or work that wasn't on the schedule and needs a look. Someone who works without a set
 * schedule gets no badge: on a whole team of them it sat on every row and said nothing.
 * The label carries the meaning, never the color alone.
 */
export function AttendanceBadge({ attendance }: { attendance: AttendanceSummary | null | undefined }) {
  if (!attendance) return null;
  if (attendance.status === 'unscheduled') {
    return attendance.unscheduled_review_required
      ? <Badge variant="warning">Not on the schedule</Badge>
      : null;
  }
  return <Badge variant={attendance.status === 'late' ? 'danger' : 'success'}>{ATTENDANCE_LABELS[attendance.status]}</Badge>;
}

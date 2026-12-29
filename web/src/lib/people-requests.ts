import { formatDate } from '@/lib/display-date';
import { sentenceStart } from '@/lib/firmName';

// Plain words for EmployeeStatusEvent::TERMINATION_REASONS (words.md), used
// where a client says someone left (piece 2b) and where staff review it.
export const leavingReasons = [
  { value: 'voluntary', label: 'Quit' },
  { value: 'involuntary', label: 'Let go' },
  { value: 'layoff', label: 'Laid off for now' },
  { value: 'reduction_in_force', label: 'Job cut (not enough work)' },
  { value: 'end_of_contract', label: 'Contract ended' },
  { value: 'retirement', label: 'Retired' },
  { value: 'other', label: 'Something else' },
];

export function lastDaySentMessage(date: string, firmName: string): string {
  return `Last day ${formatDate(date)} sent. ${sentenceStart(firmName)} will take them off payroll after that day.`;
}

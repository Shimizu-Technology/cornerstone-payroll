import type { ReactElement } from 'react';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import type { FilesDueEmail } from '@/services/payrollSubmissions';
import { AskFirm } from './AskFirm';

/**
 * Whether the person reading is emailed before files are due. The answer comes
 * from the server, by the rules the daily reminder job sends by, and is about
 * their own mailbox only. The firm decides who is on the list and how many days
 * before, so this asks the firm for a change instead of offering a switch. With
 * no due date on any period yet, no email goes out until the firm sets a payday.
 */
export function FilesReminderNote({ email, hasDueDate }: { email: FilesDueEmail | undefined; hasDueDate: boolean }): ReactElement | null {
  const firm = useFirmName();
  const viewOnly = useClientViewOnly();
  if (!email) return null;
  const days = email.on ? email.days_before_due : null;
  const when = days === 1 ? 'the day' : `${days} days`;
  return (
    <div data-testid="files-reminder" className="flex flex-col gap-2 text-sm text-neutral-700 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
      <p>
        {viewOnly ? 'Reminder emails about files go only to people who can send them.'
          : days ? `${sentenceStart(firm)} emails you ${when} before files are due, ${hasDueDate ? 'if they aren’t in yet' : 'once the pay date is set'}.`
            : 'Reminder emails before files are due are off for you.'}
      </p>
      {!viewOnly && <AskFirm className="shrink-0" subject="Reminder emails for payroll files"
        question="Want reminder emails changed?"
        label={days ? 'Ask to change this' : 'Ask for a reminder email'}
        body={days ? `You email me ${when} before our payroll files are due. Please change that to: `
          : 'Please email me the day before our payroll files are due.'} />}
    </div>
  );
}

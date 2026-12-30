import { useId, useState, type ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import type { PayrollItem } from '@/types';
import { messageDraftScope, startDraft } from './messageDrafts';
import { WhoToCall } from './WhoToCall';

export const MISSING_CHECK_ANCHOR = 'missing-check';

type Payday = {
  pay_date: string;
  start_date: string;
  end_date: string;
  payroll_items?: PayrollItem[];
};

const isDeposit = (item: PayrollItem): boolean => item.payment_method === 'direct_deposit';
const voided = (item: PayrollItem): boolean => item.payment_method === 'paper_check' && item.check_state === 'voided';

/** Says who gets a check, so the reader needn't know it by heart. Everyone stays listed: a deposit can go missing too. */
function personOption(item: PayrollItem): string {
  const how = item.payment_method === 'paper_check' ? 'paper check' : isDeposit(item) ? 'bank deposit' : null;
  return [item.employee_name, how].filter(Boolean).join(' · ');
}

/** The day the money is due: a check's own date, or the payday for a deposit. */
function dueDate(item: PayrollItem, payday: Payday): string {
  return (!isDeposit(item) && item.effective_check_date) || payday.pay_date;
}

/** What the message to the firm says: who, which payday, paper or bank, and whether it is due yet. */
function missingCheckMessage(item: PayrollItem, payday: Payday, today: string): { subject: string; body: string } {
  const name = item.employee_name || 'This person';
  const paid = isDeposit(item) ? 'bank deposit' : 'paper check';
  const date = formatDate(payday.pay_date);
  const period = `pay period ${formatDateRange(payday.start_date, payday.end_date)}`;
  if (voided(item)) {
    return {
      subject: `Paper check shows as voided: ${name}, ${date} payday`,
      body: `${name}'s paper check from the ${date} payday (${period}) shows as voided. Is a new check coming?`,
    };
  }
  const due = dueDate(item, payday);
  if (due > today) {
    return {
      subject: `${sentenceStart(paid)} not due yet: ${name}, ${date} payday`,
      body: `${name}'s ${paid} for the ${date} payday (${period}) is due ${formatDate(due)}. Can you confirm it's on its way?`,
    };
  }
  return {
    subject: `${sentenceStart(paid)} didn't arrive: ${name}, ${date} payday`,
    body: `${name}'s ${paid} from the ${date} payday (${period}) hasn't arrived. Can you look into it?`,
  };
}

/**
 * How the money was meant to reach them and when. A finished payroll doesn't
 * prove a check was printed or a deposit landed, so this says what was set up
 * and its date, and says so when that date hasn't come yet.
 */
function paymentLines(item: PayrollItem, payday: Payday, firm: string, today: string): { how: string; date: string | null; note: string | null } {
  const due = dueDate(item, payday);
  const date = formatDate(due);
  const notYet = due > today;
  switch (item.payment_method) {
    case 'direct_deposit':
      return { how: 'Bank deposit', date: `Deposit date: ${date}`, note: notYet ? `This deposit isn't due yet. It's due ${date}.` : null };
    case 'paper_check':
      if (item.check_state === 'voided') {
        return { how: 'Paper check', date: `Check date: ${date}`, note: `This check shows as voided. Don't cash it. Ask ${firm} whether a new check is coming.` };
      }
      return {
        how: 'Paper check',
        date: `Check date: ${date}`,
        note: [
          item.check_state === 'replaced' ? 'The first check was replaced with a new one. Use the new check, and don\'t cash the old one.' : null,
          notYet ? `This check isn't due yet. It's dated ${date}.` : null,
        ].filter(Boolean).join(' ') || null,
      };
    case 'none':
      return { how: 'No pay this time', date: null, note: 'Nothing was owed on this payday, so there is no check or deposit.' };
    case 'correction':
      return { how: 'A correction, not paid out', date: null, note: 'This line fixes an earlier paycheck, so there is no check or deposit.' };
    default:
      return { how: 'How they were paid isn’t shown for this payday', date: null, note: null };
  }
}

/**
 * "A check didn't arrive?" on a finished payday: how one person's pay was sent
 * and its date, and a message to the firm already about that person and payday. The
 * message opens in Messages unsent, for view-only people too. Where messages
 * can't be sent, it shows the firm's phone and email instead.
 * It shows nothing the payday page doesn't already have: no check numbers and
 * no bank details.
 */
export function MissingCheckPanel({ payday, threadId = null, conversationKnown = true }: {
  payday: Payday;
  threadId?: number | null;
  /** False while the payday's conversation is still being looked up: Tell waits, so the draft lands in it. */
  conversationKnown?: boolean;
}): ReactElement {
  const navigate = useNavigate();
  const firm = useFirmName();
  const auth = useOptionalAuth();
  const { activeCompanyId } = useCompany();
  const blocked = useMessageFirmBlock();
  const selectId = useId();
  const people = [...(payday.payroll_items ?? [])].sort((a, b) => (a.employee_name ?? '').localeCompare(b.employee_name ?? ''));
  const [chosenId, setChosenId] = useState<number | null>(null);
  const chosen = people.find(item => item.id === chosenId) ?? null;
  const today = guamBusinessDate();
  const lines = chosen ? paymentLines(chosen, payday, firm, today) : null;
  const canTell = chosen?.payment_method === 'paper_check' || chosen?.payment_method === 'direct_deposit';

  const tellFirm = (): void => {
    if (!chosen || !conversationKnown) return;
    const message = missingCheckMessage(chosen, payday, today);
    const scope = messageDraftScope(auth?.user?.id, activeCompanyId);
    if (threadId) {
      startDraft(`${scope}:thread:${threadId}`, { body: message.body });
      navigate(`/messages?thread_id=${threadId}`);
    } else {
      startDraft(`${scope}:new`, message);
      navigate('/messages');
    }
  };

  return (
    <Card id={MISSING_CHECK_ANCHOR} className="scroll-mt-24">
      <CardContent className="space-y-4 p-4 sm:p-6">
        <div>
          <h2 className="text-lg font-semibold text-neutral-950">A check didn&apos;t arrive?</h2>
          <p className="mt-1 text-sm text-neutral-600">Choose the person to see how they get paid on this payday, and the date.</p>
        </div>
        <label htmlFor={selectId} className="block max-w-sm text-sm font-medium text-neutral-800">
          Who?
          <Select id={selectId} className="mt-1 w-full" value={chosenId ?? ''} onChange={event => setChosenId(Number(event.target.value) || null)}>
            <option value="">Choose a person</option>
            {people.map(item => <option key={item.id} value={item.id}>{personOption(item)}</option>)}
          </Select>
        </label>
        {chosen && lines && (
          <div aria-live="polite" className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50 p-4">
            <div>
              <p className="font-semibold text-neutral-950">{lines.how}</p>
              {lines.date && <p className="text-sm text-neutral-700">{lines.date}</p>}
            </div>
            {lines.note && <p className="text-sm text-neutral-800">{lines.note}</p>}
            {canTell && (blocked ? (
              <div className="space-y-2">
                {blocked === 'support_session' && (
                  <p className="text-sm text-neutral-700">
                    This is a support visit, so you can&apos;t send messages from here.
                  </p>
                )}
                <WhoToCall question="Questions about this pay?" />
              </div>
            ) : (
              <div className="space-y-1">
                <Button type="button" onClick={tellFirm} disabled={!conversationKnown}>Tell {firm}</Button>
                <p className="text-xs text-neutral-600">This opens a message about {chosen.employee_name || 'this person'} and this payday in Messages. Nothing is sent until you press Send.</p>
              </div>
            ))}
            {canTell && !blocked && <WhoToCall quiet />}
          </div>
        )}
      </CardContent>
    </Card>
  );
}

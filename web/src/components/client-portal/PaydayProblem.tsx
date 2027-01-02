import type { ReactElement } from 'react';
import { MessageSquare } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { paydayProblemMessage, type ProblemPayday } from '@/lib/paydayProblem';
import { cn } from '@/lib/utils';
import { useMessageAboutPayday } from './useMessageAboutPayday';
import { WhoToCall } from './WhoToCall';

/**
 * "Something wrong with this payday?" on a finished payday ("Ken says he was
 * paid 10 hours short"). It opens a message to the firm, unsent, that already
 * says which payday and, from a person's row, who. View-only people can send
 * it too. Where messages can't be sent, the payday's button is the firm's
 * phone and email instead, and the rows have none.
 *
 * A draft still waiting for approval has its own Request changes button
 * (ClientPayrollReview), so this isn't shown there.
 */
export function PaydayProblem({ payday, person, threadId = null, conversationKnown = true, className }: {
  payday: ProblemPayday;
  person?: string | null;
  threadId?: number | null;
  /** False while the payday's conversation is still being looked up, so the message lands in it. */
  conversationKnown?: boolean;
  /** For the button only, which lines its text up with the page. */
  className?: string;
}): ReactElement | null {
  const blocked = useMessageFirmBlock();
  const write = useMessageAboutPayday(threadId);
  if (blocked) return person ? null : <WhoToCall question="Something wrong with this payday?" />;
  return (
    <Button type="button" variant="ghost" size="sm" disabled={!conversationKnown}
      className={cn('h-auto min-h-11 whitespace-normal px-3 text-left text-primary-800 underline underline-offset-4', className)}
      aria-label={person ? `Something wrong with ${person}'s pay?` : undefined}
      onClick={() => write(paydayProblemMessage(payday, person))}>
      <MessageSquare className="mr-2 h-4 w-4 shrink-0" aria-hidden="true" />
      {person ? 'Something wrong?' : 'Something wrong with this payday?'}
    </Button>
  );
}

import { Button } from '@/components/ui/button';
import type { RowInvites } from './useRowInvites';

/** Invite on one person's row, reading and starting through the page's useRowInvites. */

/** The row's invite has been tapped and its email isn't out yet: the row reads "Sending the invite". */
export function sendingInvite(invites: RowInvites, personId: number): boolean {
  const kind = invites.step(personId).kind;
  return kind === 'starting' || kind === 'queued';
}

export function RowInvite({ personId, personName, invites, disabled = false }: {
  personId: number;
  personName: string;
  invites: RowInvites;
  /** Another group of invites is going out; the server would refuse a second. */
  disabled?: boolean;
}) {
  const step = invites.step(personId);
  if (step.kind === 'queued') {
    return <p role="status" className="text-sm text-neutral-700">Sending the invite to {personName}. The email goes out in a minute or so.</p>;
  }
  if (step.kind === 'done') {
    return <p role="status" className={`text-sm ${step.problem ? 'text-danger-700' : 'text-success-800'}`}>{step.text}</p>;
  }
  return (
    <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
      <Button type="button" size="sm" variant="outline" loading={step.kind === 'starting'} disabled={disabled}
        aria-label={`Invite ${personName}`} onClick={() => void invites.invite(personId)}>
        Invite
      </Button>
      {step.kind === 'error' && <p role="alert" className="text-sm text-danger-700">{step.text}</p>}
    </div>
  );
}

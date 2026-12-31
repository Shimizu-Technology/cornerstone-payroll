import type { ReactElement } from 'react';
import { Eye } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';

/** A bill and the documents asked for sit on their return, so the return is what the client opens. */
const RETURN_SHOWS = 'its progress, the documents you ask for and any files marked “Client can see it”';

type Props = { busy: boolean; failure?: string; onShow: () => void } & (
  /** showsBill: the bill is already set to show, so it comes with the return. */
  | { thing: 'return'; showsBill: boolean }
  /** returnShown: the client already sees the return, so only the bill is new. */
  | { thing: 'bill'; returnShown: boolean }
);

function alsoShows(props: Props): string {
  if (props.thing === 'bill') return props.returnShown ? '' : ` Showing this bill also shows the return: ${RETURN_SHOWS}.`;
  return ` Showing this return shows ${RETURN_SHOWS}. ${props.showsBill ? 'It also shows their bill.' : 'It doesn’t show a bill.'}`;
}

/**
 * "The client can't see this yet", with the one button that shows it. The same
 * box for a return and for a bill, right under the section it is about.
 */
export function ShowToClient(props: Props): ReactElement {
  const { thing, busy, failure, onShow } = props;
  return (
    <Alert tone="warning" className="space-y-3">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <p>The client can’t see this {thing === 'bill' ? 'bill' : 'list'} yet.{alsoShows(props)}</p>
        <Button type="button" variant="outline" className="shrink-0" loading={busy} onClick={onShow}>
          <Eye aria-hidden="true" className="mr-2 h-4 w-4" />Show this {thing} to the client
        </Button>
      </div>
      {failure && <p role="alert" className="font-semibold text-danger-800">{failure}</p>}
    </Alert>
  );
}

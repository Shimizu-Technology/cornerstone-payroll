// A contractor's W-9 on Home and in Tax forms (piece 3b, round 1 I3 and I4:
// a W-9 request waited in email and nothing in the app said so). What it is,
// who asked (the company, never a person), why, and one button. When signing
// online isn't on here: the blank IRS form and who to give it to. After
// signing: the day and what happens next.
//
// Reads only the context. The form itself (GET /employee/w9) opens only from
// the button, because opening it can add a draft signing version.
import type { ReactElement } from 'react';
import { ExternalLink } from 'lucide-react';
import type { W9RequestInfo } from './contracts';
import { useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { longDate } from './format';
import { useWhoToTell } from './helpContacts';
import { Card, EmpButtonLink } from './ui';
import { BLANK_W9_URL, W9_FORM_PATH } from './w9-contracts';
import { useW9Request } from './w9Request';

/** The official blank Form W-9 and who to give it to, for when signing online isn't on. Tax forms passes the name it already loaded. */
export function PaperW9({ who: given }: { who?: string } = {}): ReactElement {
  const loaded = useWhoToTell({ enabled: given === undefined });
  const who = given ?? loaded;
  return (
    <div className="space-y-2" data-testid="paper-w9">
      <p className="text-neutral-700">Fill out a paper Form W-9 and give it to {who}.</p>
      <a href={BLANK_W9_URL} target="_blank" rel="noreferrer" className="emp-btn emp-btn-secondary emp-narrow-button">
        <ExternalLink aria-hidden="true" className="size-5" />
        Blank Form W-9 (IRS, PDF)
      </a>
    </div>
  );
}

function W9CardBody({ request, who }: { request: W9RequestInfo; who?: string }): ReactElement {
  const { state: session, readOnly } = useReadySession();
  const company = session.link.companyName;
  if (request.state === 'signed') {
    return (
      <div className="space-y-2" data-testid="w9-signed">
        <p className="font-semibold">{request.signedOn ? `Signed on ${longDate(request.signedOn)}.` : 'Signed.'}</p>
        <p className="text-neutral-700">{company} checks it next. You don't need to do anything else.</p>
      </div>
    );
  }
  const online = request.canSignOnline && !readOnly;
  return (
    <div className="space-y-4" data-testid="w9-waiting">
      <div className="space-y-2">
        <p className="text-neutral-700">
          Form W-9 gives {company} your name, address and taxpayer number. They need it to report what they pay you to the IRS on your 1099-NEC.
        </p>
        {request.requestedOn && <p className="text-neutral-700">Asked on {longDate(request.requestedOn)}.</p>}
      </div>
      {online
        ? <EmpButtonLink to={W9_FORM_PATH} onClick={focusHeadingOnNextScreen}>Fill out your W-9</EmpButtonLink>
        : <PaperW9 who={who} />}
    </div>
  );
}

/** Home and Tax forms show the same card; nothing at all when there's no W-9 to show. */
export function W9RequestCard({ who }: { who?: string } = {}): ReactElement | null {
  const { state: session } = useReadySession();
  const request = useW9Request();
  if (!request) return null;
  const title = request.state === 'signed' ? `Your W-9 for ${session.link.companyName}` : `${session.link.companyName} asked you for a W-9`;
  return <Card title={title}><W9CardBody request={request} who={who} /></Card>;
}

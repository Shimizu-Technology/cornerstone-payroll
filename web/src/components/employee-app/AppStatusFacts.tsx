// The facts shared by the employee app status report and the employee
// profile's Employee app panel: account, terms, and paperless answers.
import { Badge } from '@/components/ui/badge';
import { formatEmployeeAppDate } from '@/services/employee-app-rollout-api';
import {
  accountTone, answerLabels, lastOpenedText, opensCoverageNote,
  type AnswerFact, type AppAccount, type EmployeeAgreements, type TermsAcceptance,
} from '@/services/employee-app-status-api';

export function AccountCell({ account, showLastOpened = false, sending = false }: {
  account: Pick<AppAccount, 'status' | 'label' | 'invite_sent_at' | 'signed_up_at'> & Partial<AppAccount>;
  showLastOpened?: boolean;
  /** Invite was just tapped on this row and its email isn't out yet. */
  sending?: boolean;
}) {
  if (sending) return <div className="space-y-1"><Badge variant="info">Sending the invite</Badge></div>;
  const tone = accountTone(account.status);
  let detail: string | null = null;
  if (account.status === 'active' && account.signed_up_at) detail = `Signed up ${formatEmployeeAppDate(account.signed_up_at)}`;
  else if ((account.status === 'invited' || account.status === 'reinvited' || account.status === 'invite_expired') && account.invite_sent_at) {
    detail = `Sent ${formatEmployeeAppDate(account.invite_sent_at)}`
      + (account.invite_expires_at ? ` · ${account.invite_expired ? 'expired' : 'expires'} ${formatEmployeeAppDate(account.invite_expires_at)}` : '');
  } else if (account.status === 'locked' && account.locked_until) detail = `Locked until ${formatEmployeeAppDate(account.locked_until, true)}`;
  return (
    <div className="space-y-1">
      <Badge variant={tone}>{account.label}</Badge>
      {detail && <p className="text-xs text-neutral-600">{detail}</p>}
      {showLastOpened && (account.signed_up || account.last_opened_at) && (
        <p className="text-xs text-neutral-600">{lastOpenedText(account.last_opened_at ?? null)}</p>
      )}
    </div>
  );
}

/** Nothing to answer yet: the App account beside it already says they haven't signed up. */
export function NothingYet() {
  return <span className="text-sm text-neutral-500"><span aria-hidden="true">—</span><span className="sr-only">Not signed up yet</span></span>;
}

/** notInvited: nobody has asked them yet, so "Not accepted" would read like a refusal. */
export function TermsFact({ terms, notInvited = false }: { terms: TermsAcceptance; notInvited?: boolean }) {
  if (!terms.version || !terms.accepted_at) return <Badge variant="outline">{notInvited ? 'Not asked yet' : 'Not accepted'}</Badge>;
  return (
    <div className="space-y-1">
      <Badge variant={terms.current ? 'success' : 'warning'}>{terms.current ? 'Accepted' : 'Older version'}</Badge>
      <p className="text-xs text-neutral-600 [overflow-wrap:anywhere]">{terms.version} · {formatEmployeeAppDate(terms.accepted_at)}</p>
    </div>
  );
}

/** notAsked: paperless delivery is off, so there is no answer to miss. Answers given earlier still show. */
export function AnswerCell({ fact, notAsked = false }: { fact: AnswerFact; notAsked?: boolean }) {
  if (notAsked && fact.answer === 'not_answered') return <Badge variant="outline">Not applicable</Badge>;
  const tone = fact.answer === 'paperless' ? 'success' : fact.answer === 'keep_paper' ? 'info' : 'outline';
  return (
    <div className="space-y-1">
      <Badge variant={tone}>{answerLabels[fact.answer]}</Badge>
      {fact.answered_at && <p className="text-xs text-neutral-600">{formatEmployeeAppDate(fact.answered_at)}</p>}
    </div>
  );
}


/** The profile panel's list: when they last opened the app, terms, and both paperless answers. */
export function AgreementFacts({ agreements }: { agreements: EmployeeAgreements }) {
  const { account } = agreements;
  const answered = account.signed_up || !!account.last_opened_at || !!account.earlier_employment_last_opened_at || !!agreements.terms.accepted_at
    || !!agreements.pay_statements.answered_at || !!agreements.w2gu.answered_at;
  if (!answered) {
    return <p className="text-sm text-neutral-700">When they last opened the app, and their choices about paper, show here once they sign up.</p>;
  }
  return (
    <dl aria-label="Agreements" className="grid gap-3 rounded-xl border border-neutral-200 p-3 sm:grid-cols-2">
      <Fact label="Opened the app">
        <p className="text-sm text-neutral-900">{lastOpenedText(account.last_opened_at, true)}</p>
        <p className="text-xs text-neutral-600">{opensCoverageNote(agreements.opens_recorded_since)}</p>
        {account.earlier_employment_last_opened_at && (
          <p className="text-xs text-neutral-600">
            During an earlier employment, last opened {formatEmployeeAppDate(account.earlier_employment_last_opened_at)}. Not counted now.
          </p>
        )}
      </Fact>
      <Fact label="Employee App Terms and Privacy"><TermsFact terms={agreements.terms} notInvited={account.status === 'not_invited'} /></Fact>
      <Fact label="Pay stubs"><AnswerCell fact={agreements.pay_statements} notAsked={!agreements.delivery_consent_enabled} /></Fact>
      <Fact label="W-2GU"><AnswerCell fact={agreements.w2gu} notAsked={!agreements.delivery_consent_enabled} /></Fact>
      {!agreements.delivery_consent_enabled && (
        <p className="text-xs text-neutral-600 sm:col-span-2">Employees aren’t asked about paperless yet. Paper copies continue.</p>
      )}
    </dl>
  );
}

function Fact({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <div className="space-y-1">
      <dt className="text-xs font-semibold text-neutral-600">{label}</dt>
      <dd>{children}</dd>
    </div>
  );
}

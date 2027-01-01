import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Mail } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useRefreshMark } from '@/hooks/useRefreshMark';
import { guamDateTime, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxClientEmail, type TaxClientEmailState, type TaxClientEmailStatus } from '@/services/tax-practice';
import { CheckboxRow } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

type StatusStyle = { label: string; variant: 'info' | 'success' | 'outline' | 'danger' };

const STATUS: Record<TaxClientEmailStatus, StatusStyle> = {
  pending: { label: 'Waiting to send', variant: 'info' },
  sent: { label: 'Sent', variant: 'success' },
  skipped: { label: 'Not sent', variant: 'outline' },
  failed: { label: 'Couldn’t send', variant: 'danger' },
};

/** A status this page doesn't know yet (a newer API) still renders. */
const UNKNOWN_STATUS: StatusStyle = { label: 'Unknown', variant: 'outline' };

const LATEST = 3;

function statusStyle({ status, test_capture }: TaxClientEmail): StatusStyle {
  if (test_capture && status === 'pending') return { label: 'Test email waiting', variant: 'info' };
  if (test_capture && status === 'sent') return { label: 'Test email saved', variant: 'success' };
  return Object.hasOwn(STATUS, status) ? STATUS[status as TaxClientEmailStatus] : UNKNOWN_STATUS;
}

/**
 * Reads the client email panel's state defensively: a missing or malformed
 * response (an older API, a test double) becomes an empty list rather than a
 * crash, so the rest of the return page still renders.
 */
function normalizeClientEmailState(raw: unknown): TaxClientEmailState {
  const value = (raw && typeof raw === 'object' ? raw : {}) as Partial<Record<keyof TaxClientEmailState, unknown>>;
  const list = Array.isArray(value.client_emails) ? value.client_emails : [];
  return {
    client_emails: list.filter((item): item is TaxClientEmail => Boolean(item) && typeof item === 'object' && typeof (item as TaxClientEmail).id === 'number'),
    client_emails_off: value.client_emails_off === true,
    client_wants_email: value.client_wants_email !== false,
    client_wants_action_emails_only: value.client_wants_action_emails_only === true,
    client_has_email: value.client_has_email !== false,
  };
}

function detail(email: TaxClientEmail): string {
  if (email.test_capture && email.status === 'sent') return 'No email went to the client.';
  if (email.test_capture && email.status === 'pending') return `Test email runs ${guamDateTime(email.deliver_after)}`;
  if (email.status === 'sent') return `Sent ${guamDateTime(email.sent_at)}${email.sent_to_portal ? ' · with a portal link' : ''}`;
  if (email.status === 'pending') {
    return email.attempts > 0 ? `Trying again soon (${email.attempts} tries so far)` : `Goes out ${guamDateTime(email.deliver_after)}`;
  }
  if (email.status === 'failed') return `Gave up after ${email.attempts} tries`;
  if (email.status === 'skipped') return email.skip_label ?? 'Not sent';
  return '';
}

/** A return's automatic client status emails, and its "Don't email this client" switch. */
export function TaxReturnClientEmails({ returnId, clientHref, refreshKey, onChanged }: {
  returnId: number;
  clientHref?: string;
  /** A new value reads the list again: a move or an ask may have put an email in line. */
  refreshKey?: string;
  /** After an email is stopped or the switch is saved. */
  onChanged?: () => void;
}): ReactElement {
  const [state, setState] = useState<TaxClientEmailState>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [problem, setProblem] = useState<string>();
  const [showAll, setShowAll] = useState(false);
  const [busy, run] = useSingleFlight();
  const byItself = useRefreshMark(state !== undefined, attempt);
  // One still waiting can be stopped, so it always shows.
  const shown = (state?.client_emails ?? []).filter((email, index) => showAll || index < LATEST || email.status === 'pending');

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listClientEmails(returnId, controller.signal, byItself())
      .then((next) => { if (!controller.signal.aborted) setState(normalizeClientEmailState(next)); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [returnId, attempt, refreshKey, byItself]);

  async function setOff(off: boolean): Promise<void> {
    await run(async () => {
      setProblem(undefined);
      try {
        setState(normalizeClientEmailState(await taxPracticeApi.setClientEmailsOff(returnId, off)));
        onChanged?.();
      } catch (error) {
        setProblem(`${validationMessage(error, 'The setting couldn’t be saved.')} Nothing was changed.`);
      }
    });
  }

  async function stop(email: TaxClientEmail): Promise<void> {
    await run(async () => {
      setProblem(undefined);
      try {
        const updated = await taxPracticeApi.skipClientEmail(returnId, email.id);
        setState((current) => current && { ...current, client_emails: current.client_emails.map((item) => (item.id === updated.id ? updated : item)) });
        onChanged?.();
      } catch (error) {
        setProblem(validationMessage(error, 'That email couldn’t be stopped. It may already be on its way.'));
        setAttempt((value) => value + 1);
      }
    });
  }

  return (
    <section aria-labelledby="tax-client-emails-title">
      <div className="flex items-center gap-2">
        <Mail aria-hidden="true" className="h-4 w-4 text-neutral-500" />
        <h3 id="tax-client-emails-title" className="text-base font-bold text-neutral-950">Client emails</h3>
      </div>
      <p className="mt-1 text-sm text-neutral-600">Some stages email the client when the return moves, and so does asking for a document. The emails never include tax details.</p>
      {failed && (
        <Alert tone="error" className="mt-3 flex flex-col items-start gap-3">
          <span>{state ? 'The latest client emails couldn’t load.' : 'Client emails couldn’t load.'}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      )}
      {!state ? !failed && (
        <p className="mt-3 text-sm text-neutral-600" role="status">Loading client emails…</p>
      ) : (
        <>
          <div className="mt-2">
            <CheckboxRow
              label="Don’t email this client about this return"
              hint="For walk-in clients or anyone who doesn’t want email. Staff can still call."
              checked={state.client_emails_off}
              disabled={busy}
              onChange={(value) => { void setOff(value); }}
            />
          </div>
          {!state.client_wants_email && (
            <Alert tone="info" className="mt-2">
              This client is set to no email, so no status emails go out.{clientHref && <> Change it on <Link className="font-semibold underline" to={clientHref}>the client’s page</Link>.</>}
            </Alert>
          )}
          {state.client_wants_email && state.client_wants_action_emails_only && (
            <Alert tone="info" className="mt-2">This client only wants emails when they need to do something or their return is ready. Other status emails don’t go out.</Alert>
          )}
          {state.client_wants_email && !state.client_has_email && (
            <Alert tone="info" className="mt-2">This client has no email address on file, so no status emails go out.</Alert>
          )}
          {state.client_emails.length === 0 ? (
            <p className="text-sm text-neutral-600">No client emails yet.</p>
          ) : (
            <><ul aria-label="Client emails" className="mt-1 divide-y divide-neutral-200">
              {shown.map((email) => (
                <li key={email.id} className="flex flex-col items-start gap-2 py-2.5">
                  <div className="min-w-0 space-y-1">
                    <p className="break-words text-sm font-semibold text-neutral-950">{email.subject || 'Client status email'}</p>
                    <p className="flex flex-wrap items-center gap-1.5 text-xs text-neutral-600">
                      <Badge variant={statusStyle(email).variant}>{statusStyle(email).label}</Badge>
                      {detail(email) && <span>{detail(email)}</span>}
                    </p>
                  </div>
                  {email.status === 'pending' && (
                    <Button type="button" variant="outline" disabled={busy} onClick={() => { void stop(email); }}>{email.test_capture ? 'Stop test email' : 'Don’t send'}</Button>
                  )}
                </li>
              ))}
            </ul>
            {state.client_emails.length > shown.length && (
              <Button type="button" variant="ghost" size="sm" className="-ml-3" onClick={() => setShowAll(true)}>Show all {state.client_emails.length} emails</Button>
            )}</>
          )}
        </>
      )}
      <div aria-live="polite">{problem && <Alert tone="error" className="mt-3">{problem}</Alert>}</div>
    </section>
  );
}

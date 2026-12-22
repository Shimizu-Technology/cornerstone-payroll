import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Mail } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { guamDateTime, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxClientEmail, type TaxClientEmailState, type TaxClientEmailStatus } from '@/services/tax-practice';
import { CheckboxRow } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const STATUS: Record<TaxClientEmailStatus, { label: string; variant: 'info' | 'success' | 'outline' | 'danger' }> = {
  pending: { label: 'Waiting to send', variant: 'info' },
  sent: { label: 'Sent', variant: 'success' },
  skipped: { label: 'Not sent', variant: 'outline' },
  failed: { label: 'Couldn’t send', variant: 'danger' },
};

function detail(email: TaxClientEmail): string {
  if (email.status === 'sent') return `Sent ${guamDateTime(email.sent_at)}${email.sent_to_portal ? ' · with a portal link' : ''}`;
  if (email.status === 'pending') {
    return email.attempts > 0 ? `Trying again soon (${email.attempts} tries so far)` : `Goes out ${guamDateTime(email.deliver_after)}`;
  }
  if (email.status === 'failed') return `Gave up after ${email.attempts} tries`;
  return email.skip_label ?? 'Not sent';
}

/** A return's automatic client status emails, and its "Don't email this client" switch. */
export function TaxReturnClientEmails({ returnId, clientHref }: { returnId: number; clientHref?: string }): ReactElement {
  const [state, setState] = useState<TaxClientEmailState>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [problem, setProblem] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listClientEmails(returnId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setState(next); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [returnId, attempt]);

  async function setOff(off: boolean): Promise<void> {
    await run(async () => {
      setProblem(undefined);
      try {
        setState(await taxPracticeApi.setClientEmailsOff(returnId, off));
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
      } catch (error) {
        setProblem(validationMessage(error, 'That email couldn’t be stopped. It may already be on its way.'));
        setAttempt((value) => value + 1);
      }
    });
  }

  return (
    <section aria-labelledby="tax-client-emails-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex items-center gap-2">
        <Mail aria-hidden="true" className="h-4 w-4 text-neutral-500" />
        <h2 id="tax-client-emails-title" className="text-base font-bold text-neutral-950">Client emails</h2>
      </div>
      <p className="mt-1 text-sm text-neutral-600">Some stages email the client when the return moves. They never include tax details.</p>
      {failed ? (
        <Alert tone="error" className="mt-3 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Client emails couldn’t load.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !state ? (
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
          {state.client_wants_email && !state.client_has_email && (
            <Alert tone="info" className="mt-2">This client has no email address on file, so no status emails go out.</Alert>
          )}
          {state.client_emails.length === 0 ? (
            <p className="mt-3 rounded-xl border border-dashed border-neutral-300 px-4 py-4 text-center text-sm text-neutral-600">No client emails yet.</p>
          ) : (
            <ul aria-label="Client emails" className="mt-3 divide-y divide-neutral-200 rounded-xl border border-neutral-200">
              {state.client_emails.map((email) => (
                <li key={email.id} className="flex flex-col gap-2 px-3 py-3 sm:flex-row sm:items-center sm:justify-between">
                  <div className="min-w-0 space-y-1">
                    <p className="break-words text-sm font-semibold text-neutral-950">{email.subject}</p>
                    <p className="flex flex-wrap items-center gap-1.5 text-xs text-neutral-600">
                      <Badge variant={STATUS[email.status].variant}>{STATUS[email.status].label}</Badge>
                      <span>{detail(email)}</span>
                    </p>
                  </div>
                  {email.status === 'pending' && (
                    <Button type="button" variant="outline" disabled={busy} onClick={() => { void stop(email); }}>Don’t send</Button>
                  )}
                </li>
              ))}
            </ul>
          )}
        </>
      )}
      <div aria-live="polite">{problem && <Alert tone="error" className="mt-3">{problem}</Alert>}</div>
    </section>
  );
}

import { useEffect, useState, type FormEvent } from 'react';
import { Link } from 'react-router';
import { PhoneOff } from 'lucide-react';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { useFeedback } from '@/components/ui/action-feedback';
import { FIRM_CLIENT_CONTACT_TAB, organizationPackagePath } from '@/lib/routes';
import { ApiError } from '@/services/api';
import { useSupportSession } from '@/lib/support-session';
import { changedFirmSupportContact, firmSupportContactApi, type FirmSupportContactSettings } from '@/services/firm-contact';
import type { OrganizationAccess, OrganizationPanelProps } from './access';
import { describeContact, savedMessage } from './supportContactWords';

const fieldError = (problem: unknown, field: string): string | undefined => {
  const value = problem instanceof ApiError ? problem.details?.[field] : undefined;
  return Array.isArray(value) && typeof value[0] === 'string' ? `${field === 'support_phone' ? 'Phone number' : 'Email'} ${value[0]}.` : undefined;
};

/**
 * Who clients call: the firm's phone number and email, shown to its clients'
 * logins. Only the firm's own owner or organization admin changes it.
 */
export function SupportContactPanel({ access }: OrganizationPanelProps) {
  const { notify } = useFeedback();
  // In a support session a 403 is the session, not the person's role: show the server's own words.
  const supportSession = useSupportSession();
  const [data, setData] = useState<FirmSupportContactSettings | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState<unknown>(null);
  const [overwritten, setOverwritten] = useState<FirmSupportContactSettings | null>(null);

  useEffect(() => {
    if (!access.canReadSupportContact) return;
    const controller = new AbortController();
    firmSupportContactApi.get(access.organizationId, controller.signal).then((loaded) => {
      setData(loaded); setPhone(loaded.support_phone ?? ''); setEmail(loaded.support_email ?? '');
    }).catch((error: unknown) => {
      if (controller.signal.aborted) return;
      if (error instanceof ApiError && error.status === 403) {
        setLoadError(supportSession && error.message ? error.message : 'Only this firm’s owner or an organization admin can see and change this.');
      } else {
        setLoadError('The phone number and email couldn’t be loaded. Refresh the page to try again.');
      }
    });
    return () => controller.abort();
  }, [access.canReadSupportContact, access.organizationId, supportSession]);

  const header = (
    <CardHeader>
      <CardTitle>Who clients call</CardTitle>
      <p className="text-sm text-neutral-700">
        The phone number and email your clients’ logins see when they have a question about payroll. Logins that can only look
        see it on Messages, payday pages, draft payroll and file requests, instead of a message box they can’t use. Client
        managers see it small on Messages, for urgent questions. Employees in the employee app don’t see it.
      </p>
    </CardHeader>
  );

  if (!access.canReadSupportContact) {
    return <Card>{header}<CardContent>
      <Alert tone="info">{access.lock?.kind === 'view_as'
        ? 'This isn’t available in a support view.'
        : `Only ${access.organizationName}’s own owner or an organization admin can see and change this.`}</Alert>
    </CardContent></Card>;
  }
  if (loadError) return <Card>{header}<CardContent><Alert tone="error">{loadError}</Alert></CardContent></Card>;
  if (!data) return <WorkspaceLoader label="Loading who clients call" />;

  const changed = phone.trim() !== (data.support_phone ?? '') || email.trim().toLowerCase() !== (data.support_email ?? '');
  const save = async (event: FormEvent) => {
    event.preventDefault();
    if (!access.canManageSupportContact || saving) return;
    setSaving(true); setProblem(null);
    try {
      const saved = await firmSupportContactApi.update(access.organizationId, {
        support_phone: phone.trim() || null, support_email: email.trim() || null,
        expected: { support_phone: data.support_phone, support_email: data.support_email },
      });
      setData(saved); setPhone(saved.support_phone ?? ''); setEmail(saved.support_email ?? ''); setOverwritten(null);
      notify({ tone: 'success', message: savedMessage(saved) });
    } catch (error) {
      const current = changedFirmSupportContact(error);
      if (current) {
        // Someone else saved first. Show what is there now and keep what this
        // person typed, so saving again is their choice.
        setData(current); setOverwritten(current);
      } else {
        setProblem(error);
      }
    } finally {
      setSaving(false);
    }
  };
  const phoneError = fieldError(problem, 'support_phone');
  const emailError = fieldError(problem, 'support_email');

  return (
    <Card>
      {header}
      <CardContent>
        <form onSubmit={save} className="max-w-xl space-y-4" noValidate>
          {overwritten && <Alert tone="warning" role="alert">
            Someone else just changed the phone number or email. Saved now: {describeContact(overwritten)}. What you typed is still in the
            boxes; save again to use it instead.
          </Alert>}
          {!overwritten && !data.support_phone && !data.support_email && <SupportContactMissing />}
          <Input label="Phone number" type="tel" autoComplete="off" inputMode="tel" value={phone} maxLength={40}
            onChange={(event) => setPhone(event.target.value)} disabled={!access.canManageSupportContact || saving}
            error={phoneError} helperText="Digits, spaces, dashes, dots and brackets, with a leading + for another country." />
          <Input label="Email" type="email" autoComplete="off" value={email} maxLength={254}
            onChange={(event) => setEmail(event.target.value)} disabled={!access.canManageSupportContact || saving}
            error={emailError} helperText="Leave a box empty to show nothing for it." />
          {problem !== null && !phoneError && !emailError && <Alert tone="error">{problem instanceof Error ? problem.message : 'Not saved. Try again.'}</Alert>}
          {access.canManageSupportContact
            ? <Button type="submit" disabled={!changed || saving}>{saving ? 'Saving…' : 'Save'}</Button>
            : <p className="text-sm text-neutral-700">Changes are turned off right now; see the note at the top of the page.</p>}
        </form>
      </CardContent>
    </Card>
  );
}

function SupportContactMissing({ link }: { link?: boolean }) {
  return (
    <Alert tone="warning" className="flex gap-3">
      <PhoneOff aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
      <p className="min-w-0">
        Your clients have no number to call. Without a phone number or email, logins that can only look are told to ask a manager at their company.
        {link && <> <Link className="font-semibold underline" to={organizationPackagePath(FIRM_CLIENT_CONTACT_TAB)}>Add them under Who clients call</Link>.</>}
      </p>
    </Alert>
  );
}

/** The one reminder, above every other tab, while clients have no number to call. */
export function SupportContactReminder({ access }: { access: OrganizationAccess }) {
  const [missing, setMissing] = useState(false);
  useEffect(() => {
    if (!access.canReadSupportContact) return;
    const controller = new AbortController();
    firmSupportContactApi.get(access.organizationId, controller.signal)
      .then((loaded) => setMissing(!loaded.support_phone && !loaded.support_email))
      .catch(() => setMissing(false));
    return () => controller.abort();
  }, [access.canReadSupportContact, access.organizationId]);
  return missing ? <SupportContactMissing link /> : null;
}

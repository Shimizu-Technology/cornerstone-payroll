import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { RolesAccessGuidePanel } from '@/components/timekeeping/RolesAccessGuidePanel';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { useAuth } from '@/contexts/AuthContext';
import { cleanEmailInput, pasteCleanEmail } from '@/lib/email-input';
import { invitationNotSent, invitationOutcomeMessage } from '@/lib/invitationOutcome';
import { useCompany } from '@/contexts/CompanyContext';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { PageContainer } from '@/components/layout/PageContainer';
import { ApiError } from '@/services/api';
import { timekeepingRolesAccessApi, type RolesAccessGuide } from '@/services/timekeeping-roles-access';

type LoadState =
  | { status: 'loading' }
  | { status: 'ready'; guide: RolesAccessGuide }
  | { status: 'switched_off' }
  | { status: 'error'; message: string };

function errorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return undefined;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

function errorMessage(error: unknown, fallback: string): string {
  if (error instanceof ApiError && error.data && typeof error.data === 'object') {
    const raw = (error.data as { error?: unknown }).error;
    if (typeof raw === 'string' && raw) return raw;
    // One sentence per problem, each on its own line.
    if (Array.isArray(raw) && raw.every((item) => typeof item === 'string')) {
      return [...new Set(raw)].map((item) => (/[.!?]$/.test(item.trim()) ? item.trim() : `${item.trim()}.`)).join('\n');
    }
  }
  return error instanceof Error && error.message ? error.message : fallback;
}

const DEMO_INVITE_NOTE = 'This person will see demo data and get emails from the demo.';

function InviteTimeSupervisor({ companyId, demo }: { companyId: number; demo: boolean }): ReactElement {
  // Sign in as or View As: no invite goes out (the server refuses it).
  const supportSession = useSupportSession();
  const [name, setName] = useState('');
  const [email, setEmail] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [invited, setInvited] = useState<{ email: string; message: string; notSent: boolean } | null>(null);

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    const address = cleanEmailInput(email);
    setEmail(address);
    if (!address) {
      setError('Enter the email address to send the invitation to.');
      return;
    }
    setSaving(true);
    setError(null);
    setInvited(null);
    try {
      const response = await timekeepingRolesAccessApi.inviteTimeSupervisor({ email: address, name: name.trim(), companyId });
      setInvited({ email: address, message: invitationOutcomeMessage(response), notSent: invitationNotSent(response) });
      setName('');
      setEmail('');
    } catch (err) {
      setError(errorMessage(err, 'The invitation was not sent. Try again.'));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle>Invite a time supervisor</CardTitle>
        <p className="text-sm text-neutral-600">
          They sign in to review team time for this company only. They never see pay, identity or tax details.
        </p>
      </CardHeader>
      <CardContent>
        {supportSession ? <SupportSessionNote /> : <form className="grid gap-4 sm:max-w-md" onSubmit={(event) => { void submit(event); }} noValidate>
          <Input label="Name" value={name} autoComplete="off" onChange={(event) => setName(event.target.value)} disabled={saving} />
          <Input
            label="Email"
            type="email"
            value={email}
            autoComplete="off"
            onChange={(event) => setEmail(event.target.value)}
            onPaste={(event) => pasteCleanEmail(event, setEmail)}
            onBlur={() => setEmail((value) => cleanEmailInput(value))}
            disabled={saving}
            aria-invalid={error ? true : undefined}
          />
          {demo && <p role="note" className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900">{DEMO_INVITE_NOTE}</p>}
          <div className="space-y-2">
            <Button type="submit" loading={saving} loadingLabel="Sending…">Send invitation</Button>
            {error && <p role="alert" className="whitespace-pre-line text-sm text-danger-600">{error}</p>}
          </div>
        </form>}
        {invited && (
          <Alert tone={invited.notSent ? 'warning' : 'success'} className="mt-4">
            {invited.notSent ? (
              <>
                The account for <span className="break-all">{invited.email}</span> was created, but the invitation email was not sent.{' '}
                {invited.message}{' '}
                <Link to="/settings/users" className="font-semibold underline underline-offset-4">Open Users</Link> to resend it.
              </>
            ) : (
              <>
                Account created for <span className="break-all">{invited.email}</span>. {invited.message}
              </>
            )}{' '}
            Next, choose whose time they approve (a review group) in{' '}
            <Link to={`/companies/${companyId}/timekeeping-assignments`} className="font-semibold underline underline-offset-4">Schedules &amp; work choices</Link>.
          </Alert>
        )}
      </CardContent>
    </Card>
  );
}

export default function TimekeepingRolesAccess(): ReactElement {
  const { hasCapability } = useAuth();
  const { activeCompanyId, companies } = useCompany();
  const [state, setState] = useState<LoadState>({ status: 'loading' });

  useEffect(() => {
    let cancelled = false;
    setState({ status: 'loading' });
    timekeepingRolesAccessApi.getAdminGuide().then(
      (guide) => { if (!cancelled) setState({ status: 'ready', guide }); },
      (error: unknown) => {
        if (cancelled) return;
        if (errorCode(error) === 'module_switched_off') setState({ status: 'switched_off' });
        else setState({ status: 'error', message: errorMessage(error, 'The Roles & access guide did not load. Try again.') });
      },
    );
    return () => { cancelled = true; };
  }, [activeCompanyId]);

  return (
    <PageContainer className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Timekeeping access</h1>
        <p className="text-sm text-muted-foreground">Who can see and change this company&apos;s time, and what stays private.</p>
      </div>
      {state.status === 'loading' && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
      {state.status === 'switched_off' && (
        <Alert tone="warning">Timekeeping phone clock is switched off for this company.</Alert>
      )}
      {state.status === 'error' && <Alert tone="error">{state.message}</Alert>}
      {state.status === 'ready' && (
        <>
          {hasCapability('manage_organization') && (
            <InviteTimeSupervisor companyId={state.guide.company.id}
              demo={(companies ?? []).some((company) => company.id === state.guide.company.id && company.demo === true)} />
          )}
          <RolesAccessGuidePanel guide={state.guide} />
        </>
      )}
    </PageContainer>
  );
}

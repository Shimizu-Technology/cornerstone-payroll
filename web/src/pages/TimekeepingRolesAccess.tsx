import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { RolesAccessGuidePanel } from '@/components/timekeeping/RolesAccessGuidePanel';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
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
    if (Array.isArray(raw) && raw.every((item) => typeof item === 'string')) return raw.join(' ');
  }
  return error instanceof Error && error.message ? error.message : fallback;
}

function InviteTimeSupervisor({ companyId }: { companyId: number }): ReactElement {
  const [name, setName] = useState('');
  const [email, setEmail] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [invited, setInvited] = useState<string | null>(null);

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!email.trim()) {
      setError('Enter the email address to send the invitation to.');
      return;
    }
    setSaving(true);
    setError(null);
    setInvited(null);
    try {
      await timekeepingRolesAccessApi.inviteTimeSupervisor({ email: email.trim(), name: name.trim(), companyId });
      setInvited(email.trim());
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
        <form className="grid gap-4 sm:max-w-md" onSubmit={(event) => { void submit(event); }} noValidate>
          <Input label="Name" value={name} autoComplete="off" onChange={(event) => setName(event.target.value)} disabled={saving} />
          <Input
            label="Email"
            type="email"
            value={email}
            autoComplete="off"
            onChange={(event) => setEmail(event.target.value)}
            disabled={saving}
            error={error ?? undefined}
          />
          <div>
            <Button type="submit" loading={saving}>Send invitation</Button>
          </div>
        </form>
        {invited && (
          <Alert tone="success" className="mt-4">
            Invitation sent to <span className="break-all">{invited}</span>. Next, add them as a reviewer on a review group in{' '}
            <Link to={`/companies/${companyId}/timekeeping-assignments`} className="font-semibold underline underline-offset-4">Schedules &amp; work choices</Link>.
          </Alert>
        )}
      </CardContent>
    </Card>
  );
}

export default function TimekeepingRolesAccess(): ReactElement {
  const { hasCapability } = useAuth();
  const { activeCompanyId } = useCompany();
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
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Roles &amp; access</h1>
        <p className="text-sm text-muted-foreground">Who can see and change this company&apos;s time, and what stays private.</p>
      </div>
      {state.status === 'loading' && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
      {state.status === 'switched_off' && (
        <Alert tone="warning">Timekeeping phone clock is switched off for this company.</Alert>
      )}
      {state.status === 'error' && <Alert tone="error">{state.message}</Alert>}
      {state.status === 'ready' && (
        <>
          {hasCapability('manage_organization') && <InviteTimeSupervisor companyId={state.guide.company.id} />}
          <RolesAccessGuidePanel guide={state.guide} />
        </>
      )}
    </div>
  );
}

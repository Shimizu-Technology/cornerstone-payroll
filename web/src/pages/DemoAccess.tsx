import { useCallback, useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { Header } from '@/components/layout/Header';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { cleanEmailInput, pasteCleanEmail } from '@/lib/email-input';
import { formatGuamDate } from '@/lib/utils';
import { demoAccessApi, type DemoAccessCompany, type DemoAccessEntry, type DemoAccessSummary } from '@/services/demo-access-api';

const SOURCE_LABELS: Record<DemoAccessEntry['source'], string> = {
  admin_added: 'Added here',
  client_invite: 'Client portal invite',
  supervisor_invite: 'Time supervisor invite',
};

function errorText(error: unknown, fallback: string): string {
  return error instanceof Error && error.message ? error.message : fallback;
}

function addedLine(entry: DemoAccessEntry): string {
  const when = formatGuamDate(entry.added_at);
  return `${SOURCE_LABELS[entry.source]} by ${entry.added_by_name || 'an admin'} on ${when}`;
}

export function DemoAccess() {
  const emailId = useId();
  const [companies, setCompanies] = useState<DemoAccessCompany[] | null>(null);
  const [companyId, setCompanyId] = useState<number | null>(null);
  // The demo on screen right now, for telling a late save response apart.
  const selectedCompanyId = useRef<number | null>(null);
  selectedCompanyId.current = companyId;
  const [summary, setSummary] = useState<DemoAccessSummary | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [loadAttempt, setLoadAttempt] = useState(0);
  const [email, setEmail] = useState('');
  const [emailError, setEmailError] = useState<string | undefined>();
  const [status, setStatus] = useState<{ tone: 'success' | 'error'; text: string } | null>(null);
  const [busy, setBusy] = useState<'switch' | 'add' | number | null>(null);

  useEffect(() => {
    let active = true;
    setLoadError(null);
    demoAccessApi.companies()
      .then(({ data }) => {
        if (!active) return;
        setCompanies(data.companies);
        setCompanyId((current) => current && data.companies.some((company) => company.id === current) ? current : data.companies[0]?.id ?? null);
      })
      .catch((error) => { if (active) setLoadError(errorText(error, 'Could not load demo companies.')); });
    return () => { active = false; };
  }, [loadAttempt]);

  useEffect(() => {
    if (!companyId) return;
    let active = true;
    setSummary(null);
    setLoadError(null);
    demoAccessApi.show(companyId)
      .then(({ data }) => { if (active) setSummary(data); })
      .catch((error) => { if (active) setLoadError(errorText(error, 'Could not load this demo’s list.')); });
    return () => { active = false; };
  }, [companyId, loadAttempt]);

  const run = useCallback(async (key: 'switch' | 'add' | number, action: () => Promise<{ data: DemoAccessSummary }>, done: string) => {
    const company = selectedCompanyId.current;
    setBusy(key);
    setStatus(null);
    try {
      const { data } = await action();
      // A response for a demo that is no longer selected changes nothing on screen.
      if (data.company.id !== selectedCompanyId.current) return false;
      setSummary(data);
      setStatus({ tone: 'success', text: done });
      return true;
    } catch (error) {
      if (company !== selectedCompanyId.current) return false;
      if (key === 'add') setEmailError(errorText(error, 'Could not add this email.'));
      else setStatus({ tone: 'error', text: errorText(error, 'Could not save. Try again.') });
      return false;
    } finally {
      setBusy(null);
    }
  }, []);

  const toggleOnlyListed = () => {
    if (!summary || busy !== null) return;
    const next = !summary.only_listed_addresses;
    void run('switch', () => demoAccessApi.setOnlyListed(summary.company.id, next),
      next ? 'Invites now accept only emails on the list.' : 'Inviting someone now adds their email to the list.');
  };

  const addEmail = async (event: FormEvent) => {
    event.preventDefault();
    if (!summary || busy !== null) return;
    const cleaned = cleanEmailInput(email);
    setEmail(cleaned);
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(cleaned)) {
      setEmailError('Enter a full email address, like name@example.com.');
      document.getElementById(emailId)?.focus();
      return;
    }
    setEmailError(undefined);
    if (await run('add', () => demoAccessApi.addEmail(summary.company.id, cleaned), `${cleaned} can now be invited to this demo.`)) setEmail('');
  };

  const removeEmail = (entry: DemoAccessEntry) => {
    if (!summary || busy !== null) return;
    const warning = entry.also_on_server
      ? `Remove ${entry.email} from this list? It's also set on the server, so nothing changes for them until it's removed there too.`
      : entry.has_login
        ? `Remove ${entry.email}? Their login to this demo stops working and they stop getting its emails.`
        : `Remove ${entry.email}? They can't be invited to this demo until it's added again.`;
    if (!window.confirm(warning)) return;
    void run(entry.id, () => demoAccessApi.removeEmail(summary.company.id, entry.id), `${entry.email} was removed.`);
  };

  const onlyListed = summary?.only_listed_addresses ?? false;

  return (
    <>
      <Header title="Demo access" description="Choose who can sign in to a demo company and get its emails." organizationWide />
      <div className="mx-auto max-w-3xl space-y-5 px-4 py-5 sm:p-6">
        {loadError && (
          <div role="alert" className="space-y-3 rounded-lg bg-danger-50 p-3 text-sm text-danger-700">
            <p>{loadError}</p>
            <Button type="button" variant="outline" className="min-h-11" onClick={() => setLoadAttempt((attempt) => attempt + 1)}>Try again</Button>
          </div>
        )}

        {!loadError && companies === null && <p role="status" className="text-sm text-neutral-600">Loading demo companies…</p>}

        {companies && companies.length === 0 && (
          <div className="rounded-lg border border-neutral-200 bg-white p-4 text-sm text-neutral-700">
            <p className="font-semibold text-neutral-900">No demo companies</p>
            <p className="mt-1">This page lists approved emails once your organization has a demo company.</p>
          </div>
        )}

        {companies && companies.length > 1 && (
          <Select label="Demo company" value={companyId ?? ''} className="min-h-11" disabled={busy !== null}
            onChange={(event) => { setStatus(null); setEmailError(undefined); setCompanyId(Number(event.target.value)); }}>
            {companies.map((company) => (
              <option key={company.id} value={company.id}>
                {company.name}{company.organization_name ? ` (${company.organization_name})` : ''}
              </option>
            ))}
          </Select>
        )}

        {companies && companies.length > 0 && !summary && !loadError && <p role="status" className="text-sm text-neutral-600">Loading this demo’s list…</p>}

        {summary && (
          <>
            {companies && companies.length === 1 && <h2 className="text-lg font-semibold text-neutral-900">{summary.company.name}</h2>}

            {/* A toast over the page, so a result never moves the controls. */}
            <p role="status" aria-live="polite"
              className={`pointer-events-none fixed inset-x-4 bottom-4 z-20 mx-auto max-w-md rounded-lg px-4 py-3 text-sm shadow-lg [overflow-wrap:anywhere] empty:hidden ${status?.tone === 'error' ? 'bg-danger-50 text-danger-800' : 'bg-success-50 text-success-800'}`}>
              {status?.text}
            </p>

            <section className="flex items-start justify-between gap-4 rounded-lg border border-neutral-200 bg-white p-4">
              <div className="min-w-0">
                <h3 id="demo-only-listed-label" className="font-semibold text-neutral-900">Only allow listed addresses</h3>
                <p className="mt-1 text-sm text-neutral-600">
                  {onlyListed
                    ? 'On. Invites to this demo accept only emails already on the list below.'
                    : 'Off. An admin’s invite adds the email to the list: a client or time supervisor invite in User Management or on a company’s Roles & access page, or adding this demo to an existing login.'}
                </p>
              </div>
              <button
                type="button"
                role="switch"
                aria-checked={onlyListed}
                aria-labelledby="demo-only-listed-label"
                disabled={busy !== null}
                onClick={toggleOnlyListed}
                className="relative inline-flex h-11 w-14 shrink-0 cursor-pointer items-center rounded-full focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-60"
              >
                <span aria-hidden="true" className={`absolute inset-x-1 h-7 rounded-full transition-colors duration-150 motion-reduce:transition-none ${onlyListed ? 'bg-primary-600' : 'bg-neutral-300'}`} />
                <span aria-hidden="true" className={`pointer-events-none relative ml-2 inline-block h-5 w-5 rounded-full bg-white shadow transition-transform duration-150 motion-reduce:transition-none ${onlyListed ? 'translate-x-5' : 'translate-x-0'}`} />
              </button>
            </section>

            <form onSubmit={addEmail} noValidate className="space-y-3 rounded-lg border border-neutral-200 bg-white p-4">
              <h3 className="font-semibold text-neutral-900">Add an email</h3>
              <div className="flex flex-col gap-3 sm:flex-row sm:items-start">
                <div className="min-w-0 flex-1">
                  <Input id={emailId} label="Email address" type="email" autoComplete="off" inputMode="email" className="min-h-11"
                    value={email} error={emailError} disabled={busy !== null}
                    onPaste={(event) => pasteCleanEmail(event, (value) => { setEmail(value); setEmailError(undefined); })}
                    onBlur={() => setEmail((value) => cleanEmailInput(value))}
                    onChange={(event) => { setEmail(event.target.value); setEmailError(undefined); }} />
                </div>
                <Button type="submit" className="min-h-11 sm:mt-7" disabled={busy !== null}>
                  {busy === 'add' ? 'Adding…' : 'Add email'}
                </Button>
              </div>
            </form>

            <section aria-labelledby="demo-approved-heading" className="space-y-3">
              <h3 id="demo-approved-heading" className="font-semibold text-neutral-900">Approved emails</h3>
              {summary.app_entries.length === 0 ? (
                <p className="rounded-lg border border-dashed border-neutral-300 p-4 text-sm text-neutral-600">
                  No emails added here yet. {onlyListed ? 'Add one above before inviting someone.' : 'Inviting someone adds them.'}
                </p>
              ) : (
                <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
                  {summary.app_entries.map((entry) => (
                    <li key={entry.id} className="flex flex-col gap-3 p-4 sm:flex-row sm:items-center sm:justify-between">
                      <div className="min-w-0">
                        <p className="font-medium text-neutral-900 [overflow-wrap:anywhere]">{entry.email}</p>
                        <p className="mt-0.5 text-sm text-neutral-600">{addedLine(entry)}</p>
                        {entry.has_login && <Badge variant="info" className="mt-2">Has a login</Badge>}
                      </div>
                      <Button type="button" variant="outline" className="min-h-11 shrink-0" disabled={busy !== null}
                        aria-label={`Remove ${entry.email}`} onClick={() => removeEmail(entry)}>
                        {busy === entry.id ? 'Removing…' : 'Remove'}
                      </Button>
                    </li>
                  ))}
                </ul>
              )}
            </section>

            {summary.server_entries.length === 0 && summary.server_entry_count > 0 && (
              <section aria-labelledby="demo-server-heading" className="space-y-1">
                <h3 id="demo-server-heading" className="font-semibold text-neutral-900">Set on the server</h3>
                <p className="text-sm text-neutral-600">
                  {summary.server_entry_count === 1 ? '1 more email works' : `${summary.server_entry_count} more emails work`} for every demo. Only a platform admin can see or change them.
                </p>
              </section>
            )}

            {summary.server_entries.length > 0 && (
              <section aria-labelledby="demo-server-heading" className="space-y-3">
                <div>
                  <h3 id="demo-server-heading" className="font-semibold text-neutral-900">Set on the server</h3>
                  <p className="mt-1 text-sm text-neutral-600">These work for every demo. They can only be changed in the server settings.</p>
                </div>
                <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
                  {summary.server_entries.map((entry) => (
                    <li key={entry.email} className="flex flex-wrap items-center gap-2 p-4">
                      <span className="min-w-0 font-medium text-neutral-900 [overflow-wrap:anywhere]">{entry.email}</span>
                      <Badge variant="outline">Set on the server</Badge>
                      {entry.has_login && <Badge variant="info">Has a login</Badge>}
                    </li>
                  ))}
                </ul>
              </section>
            )}

            <p className="text-sm text-neutral-600">
              A demo only sends email to addresses on these lists. Employee app invites go to the email on the employee’s record, so add that email here first. An email on a demo employee or contact is never used unless it’s listed.
            </p>
          </>
        )}
      </div>
    </>
  );
}

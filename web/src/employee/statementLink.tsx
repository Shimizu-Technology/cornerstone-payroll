import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Download } from 'lucide-react';
import { API_BASE_URL } from './config';
import { savePdf } from './download';
import { useDocumentTitle } from './hooks';
import { currentStatementLinkToken, forgetStatementLinkToken, parseLinkSummary, TERMINAL_STATES, type LinkSummary } from './statementLinkToken';
import { EmpButton, FormMessage } from './ui';

// The page behind an emailed pay stub link (#880):
//   POST /public/statement_links/lookup   { token } -> { state, message, employer, first_name, pay_date, expires_at, uses_left }
//   POST /public/statement_links/download { token } -> the PDF, while the link has uses left
// No sign-in: the token is the credential and goes in the body, never the URL.

type View =
  | { status: 'loading' }
  | { status: 'missing' }
  | { status: 'error' }
  | { status: 'ready'; link: LinkSummary };

const GUAM_DATE = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', month: 'long', day: 'numeric', year: 'numeric' });
const GUAM_TIME = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', month: 'long', day: 'numeric', hour: 'numeric', minute: '2-digit' });

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function linkRequest(action: 'lookup' | 'download', token: string): Promise<Response> {
  return fetch(`${API_BASE_URL.replace(/\/+$/, '')}/public/statement_links/${action}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Accept: action === 'lookup' ? 'application/json' : 'application/pdf' },
    body: JSON.stringify({ token }),
    credentials: 'omit',
    cache: 'no-store',
    redirect: 'error',
    referrerPolicy: 'no-referrer',
  });
}

function payDateLabel(iso: string): string {
  const date = new Date(`${iso}T00:00:00Z`);
  return Number.isNaN(date.getTime()) ? iso : GUAM_DATE.format(date);
}

function expiryLabel(iso: string): string {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? '' : GUAM_TIME.format(date);
}

export function StatementLinkScreen(): ReactElement {
  useDocumentTitle('Your pay stub');
  const [token] = useState(() => currentStatementLinkToken());
  const [view, setView] = useState<View>(() => (token ? { status: 'loading' } : { status: 'missing' }));
  const [downloading, setDownloading] = useState(false);
  const [problem, setProblem] = useState('');

  const lookup = useCallback(async (): Promise<void> => {
    if (!token) return;
    try {
      const response = await linkRequest('lookup', token);
      if (response.status === 404) {
        forgetStatementLinkToken();
        setView({ status: 'missing' });
        return;
      }
      const link = response.ok ? parseLinkSummary(await response.json()) : null;
      if (link && TERMINAL_STATES.has(link.state)) forgetStatementLinkToken();
      setView(link ? { status: 'ready', link } : { status: 'error' });
    } catch {
      setView({ status: 'error' });
    }
  }, [token]);

  useEffect(() => { void lookup(); }, [lookup]);

  const retry = (): void => {
    setProblem('');
    setView({ status: 'loading' });
    void lookup();
  };

  const download = async (link: LinkSummary): Promise<void> => {
    if (!token) return;
    setDownloading(true);
    setProblem('');
    try {
      const response = await linkRequest('download', token);
      if (!response.ok) {
        const body = record(await response.json().catch(() => null));
        setProblem(typeof body?.error === 'string' ? body.error : "Couldn't download your pay stub. Try again.");
      } else {
        savePdf(await response.blob(), `pay-stub-${link.payDate}.pdf`);
      }
    } catch {
      setProblem("We couldn't reach the server. Check your Wi-Fi or signal.");
    } finally {
      setDownloading(false);
      void lookup();
    }
  };

  return (
    <main className="emp-auth emp-auth-top">
      <div className="emp-auth-grow space-y-3">
        <h1 className="emp-h1">Your pay stub</h1>
        {view.status === 'loading' && <p role="status" className="emp-lead">Checking your link…</p>}
        {view.status === 'missing' && (
          <FormMessage tone="bad">This link isn&apos;t valid. Check that you opened the whole link from your email.</FormMessage>
        )}
        {view.status === 'error' && (
          <FormMessage tone="bad">We couldn&apos;t check your link right now. Try again in a few minutes.</FormMessage>
        )}
        {view.status === 'ready' && (
          <>
            {view.link.state === 'active' ? (
              <>
                <p className="emp-lead">
                  {view.link.firstName ? `Hi ${view.link.firstName}. ` : ''}Here&apos;s your pay stub from {view.link.employer} for {payDateLabel(view.link.payDate ?? '')}.
                </p>
                <p className="text-[0.95rem] text-neutral-700">
                  {view.link.usesLeft === 1 ? '1 download left' : `${view.link.usesLeft} downloads left`}, until {expiryLabel(view.link.expiresAt ?? '')} (Guam time).
                  Don&apos;t forward this link: anyone with it can open your pay stub.
                </p>
                <EmpButton block onClick={() => { void download(view.link); }} disabled={downloading} aria-busy={downloading}>
                  <Download aria-hidden="true" className="size-6" />
                  {downloading ? 'Downloading…' : 'Download pay stub (PDF)'}
                </EmpButton>
              </>
            ) : view.link.state === 'pending' ? (
              <>
                <FormMessage tone="info">Your link is still finishing. Try again in a moment.</FormMessage>
                <EmpButton block variant="secondary" onClick={retry}>Try again</EmpButton>
              </>
            ) : (
              <FormMessage tone="info">{view.link.message ?? "This link isn't active. Ask your employer to send a new one."}</FormMessage>
            )}
            {/* Reserved, so the button doesn't move when a problem shows (UI-07). */}
            <p role="alert" className="emp-field-error" style={{ minHeight: '1.5em' }}>{problem}</p>
          </>
        )}
      </div>
    </main>
  );
}

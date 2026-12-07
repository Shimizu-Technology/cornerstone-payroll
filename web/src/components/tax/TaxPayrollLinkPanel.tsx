import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { CircleAlert, CircleCheck, Link2, Link2Off } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { errorCode, validationMessage } from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { taxPracticeApi, type TaxConsent, type TaxPayrollLink } from '@/services/tax-practice';
import { ConfirmDialog } from './TaxFormParts';

const PAYROLL_LINK_PURPOSE = 'payroll_entity_link';

type LinkState =
  | { kind: 'linked'; link: TaxPayrollLink }
  | { kind: 'blocked' }
  | { kind: 'unlinked' };

const CONSENT_STATUS: Record<TaxConsent['status'], { label: string; variant: 'success' | 'warning' | 'default' }> = {
  active: { label: 'Active', variant: 'success' },
  expired: { label: 'Expired', variant: 'warning' },
  revoked: { label: 'Revoked', variant: 'default' },
};

interface TaxPayrollLinkPanelProps {
  clientId: number;
  clientName: string;
  organizationId: number;
}

/**
 * A business client's link to its Payroll company. Payroll can read the
 * client's tax information only while the taxpayer's signed IRS §7216 Use
 * consent for that link is active; the server checks it on every request,
 * so a revoked or expired consent blocks the link immediately.
 */
export function TaxPayrollLinkPanel({ clientId, clientName, organizationId }: TaxPayrollLinkPanelProps): ReactElement {
  const { user } = useAuth();
  const { companies } = useCompany();
  const [state, setState] = useState<LinkState>();
  const [consents, setConsents] = useState<TaxConsent[]>([]);
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [companyChoice, setCompanyChoice] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<string>();
  const [unlinking, setUnlinking] = useState(false);
  const running = useRef(false);

  const load = useCallback((signal: AbortSignal) => {
    setLoadError(undefined);
    const linkRequest = taxPracticeApi.getPayrollLink(clientId, signal)
      .then((link): LinkState => ({ kind: 'linked', link }))
      .catch((error: unknown): LinkState => {
        const code = errorCode(error);
        if (code === 'payroll_link_missing') return { kind: 'unlinked' };
        if (code === 'tax_consent_required') return { kind: 'blocked' };
        throw error;
      });
    Promise.all([linkRequest, taxPracticeApi.listConsents(clientId, signal)])
      .then(([nextState, nextConsents]) => {
        setState(nextState);
        setConsents(nextConsents.filter((consent) => consent.purpose_key === PAYROLL_LINK_PURPOSE));
      })
      .catch(() => {
        if (!signal.aborted) setLoadError('The Payroll link couldn’t be loaded. Try again.');
      });
  }, [clientId]);

  useEffect(() => {
    const controller = new AbortController();
    load(controller.signal);
    return () => controller.abort();
  }, [load, attempt]);

  const activeConsent = consents.find((consent) => consent.active);
  const payrollCompanies = user?.role === 'tax_only' ? [] : companies.filter((company) => company.organization_id === organizationId);

  async function mutate(task: () => Promise<void>): Promise<void> {
    if (running.current) return;
    running.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      await task();
      setAttempt((value) => value + 1);
    } catch (error) {
      const code = errorCode(error);
      if (code === 'tax_consent_required') {
        setFailure('The taxpayer’s Use consent for this link is no longer active, so nothing was linked. Record a new signed consent first.');
        setAttempt((value) => value + 1);
      } else if (code === 'payroll_company_invalid') {
        setFailure('That Payroll client isn’t in your organization. Check the number and try again.');
      } else {
        setFailure(`${validationMessage(error, 'The link couldn’t be changed.')} Nothing was changed.`);
      }
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  if (loadError) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>{loadError}</span>
        <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
      </Alert>
    );
  }
  if (!state) return <WorkspaceLoader label="Checking the Payroll link" minHeightClassName="min-h-40" />;

  return (
    <section aria-labelledby="tax-payroll-link-title" className="space-y-4">
      <div>
        <h2 id="tax-payroll-link-title" className="text-base font-bold text-neutral-950">Payroll company link</h2>
        <p className="mt-1 max-w-3xl text-sm leading-6 text-neutral-600">
          Linking lets your team see this business’s tax returns next to its payroll. Federal tax privacy rules allow it only
          while the taxpayer’s signed consent for this link is active.
        </p>
      </div>

      {state.kind === 'linked' && (
        <Alert tone="success" className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <span className="flex gap-2">
            <CircleCheck aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
            <span>
              <strong className="font-semibold">Linked to {state.link.company?.name ?? 'a Payroll company'}.</strong>{' '}
              Payroll can read this client’s tax information until the consent expires on{' '}
              {formatGuamDate(state.link.consent?.expires_at)} or is revoked.
              {state.link.returns && ` ${state.link.returns.length} ${state.link.returns.length === 1 ? 'return is' : 'returns are'} shared.`}
            </span>
          </span>
          <Button type="button" variant="outline" className="shrink-0" onClick={() => { setFailure(undefined); setUnlinking(true); }}>
            <Link2Off aria-hidden="true" className="mr-2 h-4 w-4" />Unlink
          </Button>
        </Alert>
      )}

      {state.kind === 'blocked' && (
        <Alert tone="warning" className="space-y-3">
          <p className="flex gap-2">
            <CircleAlert aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
            <span>
              <strong className="font-semibold">Linked, but blocked.</strong> The taxpayer’s consent was revoked or has expired,
              so Payroll stopped reading this client’s tax information right away.
            </span>
          </p>
          <p>Next step: record a new signed consent for linking to Payroll, or unlink the company.</p>
          <Button type="button" variant="outline" onClick={() => { setFailure(undefined); setUnlinking(true); }}>
            <Link2Off aria-hidden="true" className="mr-2 h-4 w-4" />Unlink
          </Button>
        </Alert>
      )}

      {state.kind === 'unlinked' && !activeConsent && (
        <Alert tone="info">
          <strong className="font-semibold">Not linked.</strong> Before linking, the taxpayer must sign a consent to let your
          practice use their tax information with Payroll. Record the signed consent, with the signed form saved in the client’s
          tax documents, then come back here to link.
        </Alert>
      )}

      {state.kind === 'unlinked' && activeConsent && (
        <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-4">
          <p className="text-sm text-neutral-700">
            <strong className="font-semibold text-neutral-950">Ready to link.</strong> The taxpayer’s consent is active until{' '}
            {formatGuamDate(activeConsent.expires_at)}.
          </p>
          <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
            <div className="sm:w-80">
              {payrollCompanies.length > 0 ? (
                <Select label="Payroll company" value={companyChoice} onChange={(event) => setCompanyChoice(event.target.value)}>
                  <option value="">Choose the Payroll company</option>
                  {payrollCompanies.map((company) => <option key={company.id} value={company.id}>{company.name}</option>)}
                </Select>
              ) : (
                <Input
                  label="Payroll client number"
                  helperText="Ask a Payroll admin for the client number shown in Payroll."
                  inputMode="numeric"
                  value={companyChoice}
                  onChange={(event) => setCompanyChoice(event.target.value.replace(/\D/g, ''))}
                />
              )}
            </div>
            <Button
              type="button"
              disabled={!companyChoice}
              loading={busy}
              onClick={() => { void mutate(async () => { await taxPracticeApi.linkPayrollCompany(clientId, Number(companyChoice)); setCompanyChoice(''); }); }}
            >
              <Link2 aria-hidden="true" className="mr-2 h-4 w-4" />Link company
            </Button>
          </div>
        </div>
      )}

      {failure && !unlinking && <Alert tone="error">{failure}</Alert>}

      <div>
        <h3 className="text-sm font-bold text-neutral-950">Consents for this link</h3>
        {consents.length === 0 ? (
          <p className="mt-1 text-sm text-neutral-600">No consent for linking to Payroll is on file.</p>
        ) : (
          <ul className="mt-2 divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
            {consents.map((consent) => (
              <li key={consent.id} className="flex flex-col gap-1 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
                <span className="text-sm text-neutral-800">
                  Signed by <span className="font-semibold">{consent.signer_name}</span> on {formatGuamDate(consent.granted_at)}
                  {consent.status === 'revoked' && consent.revoked_at
                    ? ` · revoked ${formatGuamDate(consent.revoked_at)}`
                    : ` · ${consent.status === 'expired' ? 'expired' : 'expires'} ${formatGuamDate(consent.expires_at)}`}
                </span>
                <Badge variant={CONSENT_STATUS[consent.status].variant}>{CONSENT_STATUS[consent.status].label}</Badge>
              </li>
            ))}
          </ul>
        )}
      </div>

      <ConfirmDialog
        open={unlinking}
        title="Unlink the Payroll company?"
        description={`Payroll stops seeing ${clientName}’s tax returns. The client, its returns and the consent record stay as they are, and you can link again while the consent is active.`}
        confirmLabel="Unlink company"
        busy={busy}
        error={unlinking ? failure : undefined}
        onCancel={() => setUnlinking(false)}
        onConfirm={() => { void mutate(async () => { await taxPracticeApi.unlinkPayrollCompany(clientId); setUnlinking(false); }); }}
      />
    </section>
  );
}


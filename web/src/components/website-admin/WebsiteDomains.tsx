import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Copy, RefreshCw, Trash2, TriangleAlert } from 'lucide-react';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatGuamDateTime } from '@/lib/utils';
import { DNS_STATUS_LABELS, SSL_STATUS_LABELS, websiteErrorCode, websiteErrorMessage } from '@/lib/website-admin';
import { websiteAdminApi, type WebsiteDnsRecord, type WebsiteDomain, type WebsiteScope } from '@/services/website-admin';

/** Only these can be checked; the API refuses a check on any other (domain_not_checkable). */
const CHECKABLE = new Set(['pending', 'failed']);

const HOSTNAME = /^(?:(?!xn--)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?!xn--)[a-z]{2,63}$/;

function hostnameProblem(value: string): string | null {
  if (!value) return 'Enter a domain, like www.example.com.';
  if (/^https?:\/\//.test(value) || value.includes('/')) return 'Enter just the domain, without https:// or a page path.';
  if (!HOSTNAME.test(value)) return 'Use a domain like www.example.com: letters, numbers, hyphens and dots.';
  return null;
}

interface WebsiteDomainsProps {
  scope: WebsiteScope;
  readOnly: boolean;
  publishingOn: boolean;
  siteExists: boolean;
  addressHref: string;
  onChanged: () => void;
}

/**
 * The firm's or company's own domains. Each one is proven with a TXT record,
 * then pointed here with a CNAME (or ALIAS) record; it shows the site only
 * once its secure connection is issued.
 */
export function WebsiteDomains({ scope, readOnly, publishingOn, siteExists, addressHref, onChanged }: WebsiteDomainsProps): ReactElement {
  const ids = useId();
  const [data, setData] = useState<{ limit: number; used: number; domains: WebsiteDomain[] }>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [hostname, setHostname] = useState('');
  const [touched, setTouched] = useState(false);
  const [addFailure, setAddFailure] = useState<string>();
  const [notice, setNotice] = useState<{ tone: 'success' | 'info' | 'warning' | 'error'; text: string; domainId?: number }>();
  const [removeTarget, setRemoveTarget] = useState<WebsiteDomain | null>(null);
  const [adding, runAdd] = useSingleFlight();
  const [removing, runRemove] = useSingleFlight();
  const [checkingId, setCheckingId] = useState<number | null>(null);
  const checking = useRef(false);

  useEffect(() => {
    if (!siteExists) return undefined;
    const controller = new AbortController();
    websiteAdminApi.domains(scope, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        setLoadError(undefined);
        setData({ limit: next.custom_domain_limit, used: next.active_claims_count, domains: next.domains });
      })
      .catch(() => { if (!controller.signal.aborted) setLoadError('Your domains couldn’t be loaded. Check your connection and try again.'); });
    return () => controller.abort();
  }, [scope, siteExists, attempt]);

  const reload = useCallback(() => setAttempt((value) => value + 1), []);

  if (!siteExists) return <Alert tone="info">Create the website in <Link to={addressHref} className="font-semibold underline underline-offset-4">Address & publishing</Link> before connecting your own domain.</Alert>;
  if (loadError) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>{loadError}</span>
        <Button type="button" variant="outline" onClick={reload}>Try again</Button>
      </Alert>
    );
  }
  if (!data) return <p role="status" className="text-sm text-neutral-600">Loading your domains…</p>;

  const normalized = hostname.trim().toLowerCase().replace(/\.$/, '');
  const problem = hostnameProblem(normalized);
  const atLimit = data.used >= data.limit;

  const add = (event: FormEvent) => {
    event.preventDefault();
    setTouched(true);
    if (problem || atLimit) return;
    void runAdd(async () => {
      setAddFailure(undefined);
      try {
        const { domain } = await websiteAdminApi.addDomain(scope, normalized);
        setHostname('');
        setTouched(false);
        setNotice({ tone: 'success', text: `${domain.hostname} added. Add the two DNS records below, then check DNS.`, domainId: domain.id });
        reload();
        onChanged();
      } catch (error) {
        const code = websiteErrorCode(error);
        if (code === 'custom_domain_limit_exceeded') setAddFailure(`Your plan includes ${data.limit} of your own ${data.limit === 1 ? 'domain' : 'domains'}, and ${data.limit === 1 ? 'it is' : 'they are'} in use. Remove one first, or ask about adding more. Nothing was added.`);
        else if (code === 'domain_conflict') setAddFailure('That domain is already connected to another website. Nothing was added.');
        else setAddFailure(websiteErrorMessage(error, 'The domain couldn’t be added.'));
      }
    });
  };

  const verify = async (domain: WebsiteDomain) => {
    if (checking.current) return;
    checking.current = true;
    setCheckingId(domain.id);
    setNotice(undefined);
    try {
      const result = await websiteAdminApi.verifyDomain(scope, domain.id);
      setNotice({ tone: result.check.ownership_proven ? 'success' : 'warning', text: result.message, domainId: domain.id });
      reload();
    } catch (error) {
      setNotice({ tone: 'error', text: websiteErrorMessage(error, 'The DNS check didn’t finish.'), domainId: domain.id });
    } finally {
      checking.current = false;
      setCheckingId(null);
    }
  };

  const remove = () => runRemove(async () => {
    const target = removeTarget;
    if (!target) return;
    try {
      const result = await websiteAdminApi.removeDomain(scope, target.id);
      setRemoveTarget(null);
      setNotice({ tone: 'warning', text: result.dangling_dns_warning ?? `${target.hostname} was removed.` });
      reload();
      onChanged();
    } catch (error) {
      setRemoveTarget(null);
      setNotice({ tone: 'error', text: websiteErrorMessage(error, 'The domain couldn’t be removed.') });
    }
  });

  const warnings = data.domains.filter((domain) => domain.dangling_dns_warning);
  const active = data.domains.filter((domain) => domain.dns_status !== 'removed' && domain.dns_status !== 'expired');
  const closed = data.domains.filter((domain) => domain.dns_status === 'removed' || domain.dns_status === 'expired');

  return (
    <div className="space-y-6">
      {warnings.map((domain) => (
        <Alert key={`warning-${domain.id}`} tone="warning" className="flex gap-2">
          <TriangleAlert aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
          <span className="min-w-0 break-words"><span className="font-semibold">Delete old DNS records for {domain.hostname}.</span> {domain.dangling_dns_warning}</span>
        </Alert>
      ))}

      <section aria-labelledby={`${ids}-add`} className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h3 id={`${ids}-add`} className="text-base font-bold text-neutral-950">Your own domain</h3>
          <Badge variant={atLimit ? 'warning' : 'info'}>{data.used} of {data.limit} used</Badge>
        </div>
        <p className="text-sm text-neutral-600">
          Use a domain you own, like www.example.com. You pay your domain company for it; we show your website there once you add two records at that company.
        </p>
        {!publishingOn && (
          <Alert tone="info">Domains can be added now, but checking them needs publishing on. Turn it on in <Link to={addressHref} className="font-semibold underline underline-offset-4">Address & publishing</Link>.</Alert>
        )}
        {!readOnly && (
          <form noValidate onSubmit={add} className="flex flex-col gap-2 sm:flex-row sm:items-start">
            <div className="min-w-0 flex-1">
              <Input
                label="Domain"
                value={hostname}
                maxLength={253}
                inputMode="url"
                autoCapitalize="none"
                autoCorrect="off"
                spellCheck={false}
                disabled={atLimit}
                error={touched && problem ? problem : undefined}
                helperText={atLimit ? 'All of your plan’s domains are in use. Remove one to add another.' : undefined}
                onChange={(event) => { setHostname(event.target.value); setAddFailure(undefined); }}
                onBlur={() => setTouched(true)}
              />
            </div>
            <Button type="submit" loading={adding} disabled={atLimit} className="sm:mt-7">Add domain</Button>
          </form>
        )}
        {addFailure && <Alert tone="error">{addFailure}</Alert>}
      </section>

      {notice && !notice.domainId && <Alert tone={notice.tone} role={notice.tone === 'error' ? 'alert' : 'status'}>{notice.text}</Alert>}

      {active.length > 0 && (
        <ul className="space-y-4" aria-label="Connected domains">
          {active.map((domain) => {
            const dns = DNS_STATUS_LABELS[domain.dns_status];
            const ssl = SSL_STATUS_LABELS[domain.ssl_status];
            return (
              <li key={domain.id} data-testid={`website-domain-${domain.id}`} className="min-w-0 space-y-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
                <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
                  <div className="min-w-0">
                    <p className="break-all text-base font-semibold text-neutral-950">{domain.hostname}</p>
                    <div className="mt-1 flex flex-wrap gap-2">
                      <Badge variant={dns.variant}>{dns.label}</Badge>
                      <Badge variant={ssl.variant}>{ssl.label}</Badge>
                      {domain.serving && <Badge variant="success">Showing your site</Badge>}
                    </div>
                    {domain.dns_status === 'pending' && domain.claim_expires_at && (
                      <p className="mt-1 text-sm text-neutral-600">Check DNS before {formatGuamDateTime(domain.claim_expires_at, { second: undefined })} (Guam time), or the domain is released.</p>
                    )}
                  </div>
                  {!readOnly && (
                    <div className="flex flex-col gap-2 sm:flex-row">
                      {CHECKABLE.has(domain.dns_status) && (
                        <Button type="button" variant="outline" loading={checkingId === domain.id} disabled={!publishingOn || checkingId !== null} onClick={() => { void verify(domain); }}>
                          <RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Check DNS
                        </Button>
                      )}
                      <Button type="button" variant="ghost" disabled={removing} onClick={() => setRemoveTarget(domain)}>
                        <Trash2 aria-hidden="true" className="mr-2 h-4 w-4" />Remove
                      </Button>
                    </div>
                  )}
                </div>
                {notice?.domainId === domain.id && <Alert tone={notice.tone} role={notice.tone === 'error' ? 'alert' : 'status'}>{notice.text}</Alert>}
                {domain.verification && !domain.serving && (
                  <div className="space-y-3">
                    <p className="text-sm font-semibold text-neutral-900">Add these two records at the company that manages your domain’s DNS:</p>
                    <DnsRecordCard title="1. Proves you own the domain" record={domain.verification.txt_record} />
                    <DnsRecordCard title="2. Points the domain at your website" record={domain.verification.routing_record}
                      note={domain.verification.routing_record.apex_note} />
                    <p className="text-sm text-neutral-600">DNS changes can take up to a day to appear. Check DNS once they’re added; the secure connection then takes up to an hour.</p>
                  </div>
                )}
              </li>
            );
          })}
        </ul>
      )}

      {closed.length > 0 && (
        <details className="text-sm">
          <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">Removed and expired domains ({closed.length})</summary>
          <ul className="space-y-1.5 pb-1">
            {closed.map((domain) => (
              <li key={domain.id} className="break-all text-neutral-700">{domain.hostname} · {DNS_STATUS_LABELS[domain.dns_status].label}</li>
            ))}
          </ul>
        </details>
      )}

      <p className="text-sm text-neutral-700">
        Publishing and your site’s own address are in <Link to={addressHref} className="font-semibold text-primary-700 underline underline-offset-4">Address & publishing</Link>.
      </p>

      <TaxDialog
        open={Boolean(removeTarget)}
        onOpenChange={(open) => { if (!open) setRemoveTarget(null); }}
        busy={removing}
        title={removeTarget ? `Remove ${removeTarget.hostname}?` : 'Remove domain'}
        description="The domain stops showing your website right away."
        footer={(
          <>
            <Button type="button" variant="ghost" disabled={removing} onClick={() => setRemoveTarget(null)}>Keep the domain</Button>
            <Button type="button" variant="danger" loading={removing} onClick={() => { void remove(); }}>Remove domain</Button>
          </>
        )}
      >
        <div className="flex gap-2 rounded-xl border border-warning-200 bg-warning-50 p-3 text-sm text-warning-950" data-testid="website-remove-domain-warning">
          <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
          <p className="min-w-0 break-words">
            Afterwards, delete this domain’s CNAME (or ALIAS) record and its TXT record at your DNS provider. Until you do, the domain still points at our hosting, and someone else could try to use it.
          </p>
        </div>
      </TaxDialog>
    </div>
  );
}

function DnsRecordCard({ title, record, note }: { title: string; record: WebsiteDnsRecord; note?: string }): ReactElement {
  return (
    <div className="min-w-0 rounded-xl border border-neutral-200 bg-neutral-50/70 p-3">
      <p className="text-sm font-semibold text-neutral-900">{title}</p>
      <dl className="mt-2 grid gap-2 text-sm sm:grid-cols-[8rem_minmax(0,1fr)]">
        <dt className="text-neutral-600">Record type</dt>
        <dd className="font-semibold text-neutral-950">{record.type}</dd>
        <dt className="text-neutral-600">Name (host)</dt>
        <dd className="min-w-0"><CopyValue value={record.name} label={`${record.type} record name`} /></dd>
        <dt className="text-neutral-600">Value (points to)</dt>
        <dd className="min-w-0">
          {record.value
            ? <CopyValue value={record.value} label={`${record.type} record value`} />
            : <span className="text-neutral-700">Not ready yet: the platform’s website address isn’t set up. A platform administrator sets it up; check back afterwards.</span>}
        </dd>
      </dl>
      {note && <p className="mt-2 text-sm text-neutral-600">{note}</p>}
    </div>
  );
}

function CopyValue({ value, label }: { value: string; label: string }): ReactElement {
  const [copied, setCopied] = useState<'yes' | 'no'>();
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(value);
      setCopied('yes');
    } catch {
      setCopied('no');
    }
  };
  return (
    <div className="flex min-w-0 flex-col gap-1 sm:flex-row sm:items-center">
      <code className="min-w-0 break-all rounded bg-white px-2 py-1 text-xs text-neutral-900">{value}</code>
      <Button type="button" variant="ghost" onClick={() => { void copy(); }} aria-label={`Copy ${label}`}>
        <Copy aria-hidden="true" className="mr-1.5 h-4 w-4" />{copied === 'yes' ? 'Copied' : 'Copy'}
      </Button>
      {copied === 'no' && <span className="text-xs text-neutral-600">Select the text and copy it yourself.</span>}
    </div>
  );
}

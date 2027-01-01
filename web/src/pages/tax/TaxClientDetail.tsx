import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link, Navigate, useParams, useSearchParams } from 'react-router';
import { Archive, ArchiveRestore, ArrowLeft, Building2, FilePlus2, FileQuestion, FileSignature, FileText, KeyRound, Link2, Mail, Pencil, Tags, UserRound, Users } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import type { WorkspaceTab } from '@/components/records/WorkspaceTabs';
import { HandOverDocumentsLink } from '@/components/tax/HandOverDocumentsLink';
import { TaxClientFormDialog } from '@/components/tax/TaxClientFormDialog';
import { TaxClientContacts, TaxClientDependents } from '@/components/tax/TaxClientPeople';
import { TaxClientServices } from '@/components/tax/TaxClientServices';
import { TaxConsentManager } from '@/components/tax/TaxConsentManager';
import { ConfirmDialog, DetailItem } from '@/components/tax/TaxFormParts';
import { TaxPayrollLinkPanel } from '@/components/tax/TaxPayrollLinkPanel';
import { TaxPortalAccessPanel } from '@/components/tax/TaxPortalAccessPanel';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { TaxSensitivePanel } from '@/components/tax/TaxSensitivePanel';
import { TaxTabStrip } from '@/components/tax/TaxTabStrip';
import {
  CLIENT_TYPE_LABELS, FILING_STATUS_LABELS, clientListReturnPath, clientReturnsPipelinePath, guamDueLabel, isReturnLate, JURISDICTION_LABELS,
  RETURN_TYPE_LABELS, TAX_LETTERS_PATH, askForDocumentPath, errorCode, taxClientPath, taxReturnPath, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxClientDetail as TaxClientRecord, type TaxReturnSummary } from '@/services/tax-practice';

const TABS = ['overview', 'people', 'services', 'payroll', 'returns', 'consents', 'portal'] as const;
type Tab = typeof TABS[number];

function yesNo(value: boolean): string {
  return value ? 'Yes' : 'No';
}

function ClientReturns({ clientId }: { clientId: number }): ReactElement {
  const [returns, setReturns] = useState<TaxReturnSummary[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listClientReturns(clientId, controller.signal)
      .then((response) => { if (!controller.signal.aborted) setReturns(response.returns); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [clientId, attempt]);

  if (failed) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>This client’s returns couldn’t be loaded.</span>
        <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
      </Alert>
    );
  }
  if (!returns) return <WorkspaceLoader label="Loading returns" minHeightClassName="min-h-40" />;

  return (
    <section aria-labelledby="tax-returns-title" className="space-y-3">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 id="tax-returns-title" className="text-base font-bold text-neutral-950">Returns</h2>
          <p className="text-sm text-neutral-600">Every return and notice response your practice has for this client, newest first. All dates and times are Guam time.</p>
        </div>
        <div className="flex flex-col gap-2 sm:flex-row">
          <Link to={`${TAX_LETTERS_PATH}?client=${clientId}&new=1`} className={secondaryLink}>
            <Mail aria-hidden="true" className="mr-2 h-4 w-4" />Log a letter
          </Link>
          <Link to={clientReturnsPipelinePath(clientId, 'return')} className={secondaryLink}>
            <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
          </Link>
        </div>
      </div>
      {returns.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">No returns for this client yet.</p>
      ) : (
        <>
          <ul className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
            {returns.map((item) => (
              <li key={item.id} className="flex flex-col sm:flex-row sm:items-center">
                <Link to={taxReturnPath(item.id)} className="flex min-w-0 flex-1 flex-col gap-1 px-4 py-3 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:flex-row sm:items-center sm:justify-between">
                  <span className="min-w-0">
                    <span className="block font-semibold text-primary-800">
                      {item.tax_year} {RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}{item.form_type && item.form_type !== 'general' ? ` · Form ${item.form_type}` : ''}
                    </span>
                    <span className="block text-sm text-neutral-600">
                      {JURISDICTION_LABELS[item.jurisdiction] ?? 'Agency'}{item.due_on ? ` · due ${guamDueLabel(item.due_on)}` : ''}
                      {item.filed_at ? ` · filed ${formatGuamDate(item.filed_at)}` : ''}
                    </span>
                  </span>
                  <span className="flex flex-wrap items-center gap-1.5">
                    {isReturnLate(item) && <Badge variant="danger">Late</Badge>}
                    <Badge variant={item.stage?.is_terminal ? 'success' : 'info'}>{item.stage?.name ?? 'No stage yet'}</Badge>
                  </span>
                </Link>
                {!item.stage?.is_terminal && (
                  <Link
                    to={askForDocumentPath(item.id)}
                    aria-label={`Ask for a document: ${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}`}
                    className="inline-flex min-h-11 items-center px-4 pb-2 text-sm font-semibold text-primary-800 underline-offset-4 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:pb-0"
                  >
                    <FileQuestion aria-hidden="true" className="mr-1.5 h-4 w-4" />Ask for a document
                  </Link>
                )}
              </li>
            ))}
          </ul>
          <Link to={clientReturnsPipelinePath(clientId)} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">
            Open these in the returns list
          </Link>
        </>
      )}
    </section>
  );
}

function LatestReturnCard({ clientId }: { clientId: number }): ReactElement | null {
  const [latest, setLatest] = useState<TaxReturnSummary | null | undefined>(undefined);

  useEffect(() => {
    if (typeof taxPracticeApi.listClientReturns !== 'function') return;
    const controller = new AbortController();
    setLatest(undefined);
    Promise.resolve(taxPracticeApi.listClientReturns(clientId, controller.signal))
      .then((response) => {
        if (controller.signal.aborted || !response?.returns) return;
        const sorted = [...response.returns].sort((a, b) => b.tax_year - a.tax_year || b.id - a.id);
        setLatest(sorted[0] ?? null);
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [clientId]);

  if (latest === undefined) return null;

  return (
    <section aria-labelledby="tax-client-latest-return-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="min-w-0">
          <h2 id="tax-client-latest-return-title" className="text-base font-bold text-neutral-950">Latest return</h2>
          {latest ? (
            <div className="mt-1.5 space-y-1">
              <div className="flex flex-wrap items-center gap-2">
                <span className="font-semibold text-neutral-950">
                  {latest.tax_year} {RETURN_TYPE_LABELS[latest.return_type] ?? 'Return'}{latest.form_type && latest.form_type !== 'general' ? ` · Form ${latest.form_type}` : ''}
                </span>
                <Badge variant={latest.stage?.is_terminal ? 'success' : 'info'}>{latest.stage?.name ?? 'No stage yet'}</Badge>
                {isReturnLate(latest) && <Badge variant="danger">Late</Badge>}
              </div>
              <p className="text-sm text-neutral-600">
                {latest.due_on ? `Due ${guamDueLabel(latest.due_on)}` : 'No due date'}
                {latest.assigned_to?.name ? ` · Preparer: ${latest.assigned_to.name}` : ''}
                {latest.reviewed_by?.name ? ` · Reviewer: ${latest.reviewed_by.name}` : ''}
              </p>
            </div>
          ) : (
            <p className="mt-1 text-sm text-neutral-600">No return started for this client yet.</p>
          )}
        </div>
        <div className="flex shrink-0 flex-col gap-2 sm:flex-row">
          {latest ? (
            <>
              <Link to={askForDocumentPath(latest.id)} className={secondaryLink}>
                <FileQuestion aria-hidden="true" className="mr-2 h-4 w-4" />Ask for a document
              </Link>
              <Link to={taxReturnPath(latest.id)} className={secondaryLink}>Open return</Link>
            </>
          ) : (
            <Link to={clientReturnsPipelinePath(clientId, 'return')} className={secondaryLink}>
              <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
            </Link>
          )}
        </div>
      </div>
    </section>
  );
}

const secondaryLink = 'inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10';

export function TaxClientDetail(): ReactElement {
  const { clientId: rawId, tab: rawTab } = useParams();
  const context = useTaxPractice();
  const isAdmin = context.tax_role === 'admin';
  const clientId = Number(rawId);
  const [params, setParams] = useSearchParams();
  const editing = params.get('edit') === '1';
  const [loadedClient, setClient] = useState<TaxClientRecord>();
  // Only the record the URL names, so nothing from the last client shows while the next one loads.
  const client = loadedClient?.id === clientId ? loadedClient : undefined;
  const [loadError, setLoadError] = useState<{ message: string; missing: boolean }>();
  const [attempt, setAttempt] = useState(0);
  const [archiving, setArchiving] = useState(false);
  const [archiveBusy, setArchiveBusy] = useState(false);
  const [archiveError, setArchiveError] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const archiveRunning = useRef(false);

  useEffect(() => {
    if (!Number.isSafeInteger(clientId) || clientId <= 0) return;
    const controller = new AbortController();
    setLoadError(undefined);
    setClient((current) => (current?.id === clientId ? current : undefined));
    setNotice(undefined);
    setArchiving(false);
    setArchiveError(undefined);
    taxPracticeApi.getClient(clientId, controller.signal)
      .then(setClient)
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        const missing = error instanceof ApiError && error.status === 404;
        setLoadError({
          missing,
          message: missing ? 'This client isn’t in your practice, or the link is out of date.' : 'This client couldn’t be loaded. Check your connection and try again.',
        });
      });
    return () => controller.abort();
  }, [clientId, attempt]);

  const patchClient = useCallback((changes: Partial<TaxClientRecord>) => {
    setClient((current) => (current ? { ...current, ...changes } : current));
  }, []);

  if (!Number.isSafeInteger(clientId) || clientId <= 0) return <Navigate to="/tax/clients" replace />;
  const tab: Tab = (TABS as readonly string[]).includes(rawTab ?? '') ? rawTab as Tab : 'overview';
  const backLink = (
    <Link to={clientListReturnPath(context)} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />All clients
    </Link>
  );

  if (loadError) {
    return (
      <div className="mx-auto max-w-5xl space-y-4">
        {backLink}
        <Alert tone={loadError.missing ? 'warning' : 'error'} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError.message}</span>
          {!loadError.missing && <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>}
        </Alert>
      </div>
    );
  }
  if (!client) return <WorkspaceLoader label="Loading client" />;

  const business = client.client_type === 'business';
  if (tab === 'payroll' && !business) return <Navigate to={taxClientPath(client.id)} replace />;
  // Staff Portal Access is for Tax admins, and stays dark until the portal is on (#990).
  const portalActive = context.client_portal_active === true;
  if (tab === 'portal' && !isAdmin) return <Navigate to={taxClientPath(client.id)} replace />;
  const tabs: WorkspaceTab[] = [
    { id: 'overview', label: 'Overview', href: taxClientPath(client.id), icon: FileText, end: true },
    { id: 'people', label: business ? 'Contacts' : 'Contacts & dependents', href: taxClientPath(client.id, 'people'), icon: Users },
    { id: 'services', label: 'Services', href: taxClientPath(client.id, 'services'), icon: Tags },
    ...(business ? [{ id: 'payroll', label: 'Payroll link', href: taxClientPath(client.id, 'payroll'), icon: Link2 }] : []),
    { id: 'returns', label: 'Returns', href: taxClientPath(client.id, 'returns'), icon: FileText },
    { id: 'consents', label: 'Client consents', href: taxClientPath(client.id, 'consents'), icon: FileSignature },
    ...(isAdmin && (portalActive || tab === 'portal') ? [{ id: 'portal', label: 'Portal access', href: taxClientPath(client.id, 'portal'), icon: KeyRound }] : []),
  ];

  async function toggleArchive(): Promise<void> {
    if (!client || archiveRunning.current) return;
    archiveRunning.current = true;
    setArchiveBusy(true);
    setArchiveError(undefined);
    try {
      const summary = client.archived ? await taxPracticeApi.unarchiveClient(client.id) : await taxPracticeApi.archiveClient(client.id);
      patchClient(summary);
      setNotice(summary.archived ? `${client.display_name} is archived.` : `${client.display_name} is active again.`);
      setArchiving(false);
    } catch (error) {
      setArchiveError(errorCode(error) === 'internal_client_protected'
        ? 'Your firm’s own work record can’t be archived.'
        : `${validationMessage(error, 'The client couldn’t be changed.')} Nothing was changed.`);
    } finally {
      archiveRunning.current = false;
      setArchiveBusy(false);
    }
  }

  const Icon = business ? Building2 : UserRound;

  return (
    <div className="mx-auto max-w-5xl space-y-5">
      {backLink}
      <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <h1 className="flex items-center gap-2 font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">
            <Icon aria-hidden="true" className="h-6 w-6 shrink-0 text-neutral-500" />
            <span className="min-w-0 break-words">{client.display_name}</span>
          </h1>
          <div className="mt-2 flex flex-wrap items-center gap-2">
            <Badge variant="outline">{CLIENT_TYPE_LABELS[client.client_type]}</Badge>
            {client.archived ? <Badge>Archived {formatGuamDate(client.archived_at)}</Badge> : <Badge variant="success">Active</Badge>}
            {client.internal && <Badge variant="info">Firm’s own work</Badge>}
          </div>
        </div>
        <div className="flex flex-col gap-2 sm:flex-row">
          {!client.archived && (
            <HandOverDocumentsLink clientId={client.id} />
          )}
          {!client.internal && (
            <Button type="button" variant="outline" onClick={() => setParams({ edit: '1' })}>
              <Pencil aria-hidden="true" className="mr-2 h-4 w-4" />Edit details
            </Button>
          )}
          {!client.internal && (
            <Button type="button" variant="ghost" onClick={() => { setArchiveError(undefined); setArchiving(true); }}>
              {client.archived
                ? <><ArchiveRestore aria-hidden="true" className="mr-2 h-4 w-4" />Make active</>
                : <><Archive aria-hidden="true" className="mr-2 h-4 w-4" />Archive</>}
            </Button>
          )}
        </div>
      </div>

      {notice && <Alert tone="success" role="status">{notice}</Alert>}

      <TaxTabStrip label="Client sections" tabs={tabs} />

      <TaxPanelErrorBoundary resetKey={`${client.id}:${tab}`}>
      {tab === 'overview' && (
        <div className="space-y-5">
          <LatestReturnCard key={`latest-return-${client.id}`} clientId={client.id} />
          <section aria-labelledby="tax-profile-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
            <h2 id="tax-profile-title" className="text-base font-bold text-neutral-950">Details</h2>
            <dl className="mt-4 grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
              {!business && <DetailItem label="Filing status" value={client.filing_status ? FILING_STATUS_LABELS[client.filing_status] : 'Not decided yet'} />}
              {!business && <DetailItem label="Spouse" value={client.spouse_name || 'None on file'} />}
              <DetailItem label="Email" value={client.email || 'None on file'} />
              <DetailItem label="Phone" value={client.phone || 'None on file'} />
              <DetailItem label="Status emails" value={client.notification_preference === 'email' ? 'Emailed when a return moves or you ask for something' : 'Don’t email this client'} />
              <DetailItem label="Mailing address" value={<span className="whitespace-pre-line">{client.mailing_address || 'None on file'}</span>} />
              <DetailItem label="New client this year" value={yesNo(client.is_new_client)} />
              <DetailItem label="Last year’s return on file" value={yesNo(client.has_prior_year_return)} />
              <DetailItem label="Crypto transactions" value={yesNo(client.has_crypto_transactions)} />
              <DetailItem label="Denied EIC or child tax credit" value={client.denied_eic_actc ? `Yes${client.denied_eic_actc_year ? ` (${client.denied_eic_actc_year})` : ''}` : 'No'} />
            </dl>
            {client.comments && (
              <div className="mt-4 rounded-xl bg-neutral-50 p-3">
                <p className="text-xs font-semibold text-neutral-600">Notes for your team</p>
                <p className="mt-1 whitespace-pre-line text-sm text-neutral-900">{client.comments}</p>
              </div>
            )}
          </section>
          <TaxSensitivePanel key={`sensitive-${client.id}`} client={client} onUpdated={setClient} />
        </div>
      )}

      {tab === 'people' && (
        <div className="space-y-8">
          <TaxClientContacts clientId={client.id} contacts={client.contacts} onChange={(contacts) => patchClient({ contacts })} />
          {!business && <TaxClientDependents clientId={client.id} dependents={client.dependents} onChange={(dependents) => patchClient({ dependents })} />}
        </div>
      )}

      {tab === 'services' && (
        <TaxClientServices clientId={client.id} isAdmin={isAdmin} assigned={client.service_types} onChange={(service_types) => patchClient({ service_types })} />
      )}

      {tab === 'payroll' && (
        <TaxPayrollLinkPanel key={client.id} clientId={client.id} clientName={client.display_name} organizationId={context.organization_id} />
      )}

      {tab === 'returns' && <ClientReturns key={client.id} clientId={client.id} />}

      {tab === 'consents' && <TaxConsentManager key={client.id} clientId={client.id} />}

      {tab === 'portal' && <TaxPortalAccessPanel key={client.id} client={client} portalActive={portalActive} />}
      </TaxPanelErrorBoundary>

      <TaxClientFormDialog
        open={editing}
        client={client}
        onClose={() => setParams({}, { replace: true })}
        onSaved={(saved) => { setClient(saved); setNotice('Changes saved.'); setParams({}, { replace: true }); }}
      />

      <ConfirmDialog
        open={archiving}
        title={client.archived ? `Make ${client.display_name} active?` : `Archive ${client.display_name}?`}
        description={client.archived
          ? 'The client shows in the active list again.'
          : 'The client leaves the active list. Their record, contacts and returns are kept, and you can make them active again any time.'}
        confirmLabel={client.archived ? 'Make active' : 'Archive client'}
        busy={archiveBusy}
        error={archiveError}
        onCancel={() => setArchiving(false)}
        onConfirm={() => { void toggleArchive(); }}
      />
    </div>
  );
}

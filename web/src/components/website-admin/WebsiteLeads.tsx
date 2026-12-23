import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { useSearchParams } from 'react-router';
import { Eraser, Eye, ShieldAlert } from 'lucide-react';
import { FilterChip, FilterChipDivider, FilterChipRow } from '@/components/tax/FilterChipRow';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { formatGuamDateTime } from '@/lib/utils';
import {
  choiceLabel, FORM_KIND_LABELS, SUBMISSION_STATUS_LABELS, submissionFieldLabel, websiteErrorMessage,
} from '@/lib/website-admin';
import {
  websiteAdminApi, type WebsiteScope, type WebsiteSubmission, type WebsiteSubmissionStatus,
} from '@/services/website-admin';
import { safeEmailHref, safePhoneHref } from '@/website/site-data';
import type { WebsiteFormKind, WebsiteTemplateKey } from '@/website/types';

const STATUSES = Object.keys(SUBMISSION_STATUS_LABELS) as WebsiteSubmissionStatus[];
const HEAD = 'px-3! py-3! whitespace-normal!';
const CELL = 'px-3! py-3! whitespace-normal! text-sm';
const KINDS = Object.keys(FORM_KIND_LABELS) as WebsiteFormKind[];

function statusFrom(value: string | null): WebsiteSubmissionStatus | undefined {
  return STATUSES.includes(value as WebsiteSubmissionStatus) ? value as WebsiteSubmissionStatus : undefined;
}
function kindFrom(value: string | null): WebsiteFormKind | undefined {
  return KINDS.includes(value as WebsiteFormKind) ? value as WebsiteFormKind : undefined;
}

const STATUS_VARIANT: Record<WebsiteSubmissionStatus, 'info' | 'warning' | 'success' | 'default'> = {
  new: 'info', in_progress: 'warning', resolved: 'success', spam: 'default',
};

const who = (submission: WebsiteSubmission) => submission.purged_at
  ? 'Erased'
  : submission.submitter_name || submission.payload.business_name || submission.submitter_email || 'No name given';

/** The fields whose sensitive numbers were removed, named for staff (never the removed text). */
function RedactionBadge({ submission }: { submission: WebsiteSubmission }): ReactElement | null {
  if (!submission.redacted_sensitive_patterns) return null;
  const fields = (submission.payload.redacted_fields ?? []).map(submissionFieldLabel);
  return (
    <Badge variant="warning" wrap>
      <ShieldAlert aria-hidden="true" className="mr-1 h-3.5 w-3.5 shrink-0" />
      Sensitive numbers removed{fields.length > 0 ? `: ${fields.join(', ')}` : ''}
    </Badge>
  );
}

interface WebsiteLeadsProps {
  scope: WebsiteScope;
  readOnly: boolean;
  siteExists: boolean;
  template: WebsiteTemplateKey | null;
}

/**
 * Messages sent from the website's Contact, Interest and Business Tax
 * Inquiry forms. Filters live in the address, so Back and reload keep them.
 * Purging erases a message's personal details for good.
 */
export function WebsiteLeads({ scope, readOnly, siteExists, template }: WebsiteLeadsProps): ReactElement {
  const [params, setParams] = useSearchParams();
  const status = statusFrom(params.get('status'));
  const kind = kindFrom(params.get('kind'));
  const [rows, setRows] = useState<WebsiteSubmission[]>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [selected, setSelected] = useState<WebsiteSubmission | null>(null);
  const [purgeTarget, setPurgeTarget] = useState<WebsiteSubmission | null>(null);
  const [notice, setNotice] = useState<{ tone: 'success' | 'error'; text: string }>();
  const [savingId, setSavingId] = useState<number | null>(null);
  const saving = useRef(false);
  const [purging, runPurge] = useSingleFlight();

  useEffect(() => {
    if (!siteExists) return undefined;
    const controller = new AbortController();
    setRows(undefined);
    websiteAdminApi.submissions(scope, { status, form_kind: kind }, controller.signal)
      .then((next) => { if (!controller.signal.aborted) { setLoadError(undefined); setRows(next.submissions); } })
      .catch(() => { if (!controller.signal.aborted) setLoadError('Leads couldn’t be loaded. Check your connection and try again.'); });
    return () => controller.abort();
  }, [scope, status, kind, siteExists, attempt]);

  const reload = useCallback(() => setAttempt((value) => value + 1), []);
  const setFilter = (key: 'status' | 'kind', value: string | undefined) => setParams((current) => {
    const next = new URLSearchParams(current);
    if (value) next.set(key, value);
    else next.delete(key);
    return next;
  });

  const replaceRow = (next: WebsiteSubmission) => {
    setRows((current) => current?.flatMap((row) => {
      if (row.id !== next.id) return [row];
      return status && next.status !== status ? [] : [next];
    }));
    setSelected((current) => (current?.id === next.id ? next : current));
  };

  const changeStatus = async (submission: WebsiteSubmission, nextStatus: WebsiteSubmissionStatus) => {
    if (saving.current || nextStatus === submission.status) return;
    saving.current = true;
    setSavingId(submission.id);
    setNotice(undefined);
    try {
      const result = await websiteAdminApi.updateSubmission(scope, submission.id, nextStatus);
      replaceRow(result.submission);
      setNotice({ tone: 'success', text: `Marked ${SUBMISSION_STATUS_LABELS[nextStatus].toLowerCase()}.` });
    } catch (error) {
      setNotice({ tone: 'error', text: websiteErrorMessage(error, 'The status couldn’t be changed.') });
    } finally {
      saving.current = false;
      setSavingId(null);
    }
  };

  const purge = () => runPurge(async () => {
    const target = purgeTarget;
    if (!target) return;
    try {
      const result = await websiteAdminApi.purgeSubmission(scope, target.id);
      setPurgeTarget(null);
      replaceRow(result.submission);
      setNotice({ tone: 'success', text: 'The message’s personal details were erased. Its reference number stays for your records.' });
    } catch (error) {
      setPurgeTarget(null);
      setNotice({ tone: 'error', text: websiteErrorMessage(error, 'The message couldn’t be erased.') });
    }
  });

  if (!siteExists) return <Alert tone="info">Leads appear here once the website is set up and visitors use its forms.</Alert>;

  const kinds = KINDS.filter((item) => item !== 'business_tax_inquiry' || template === 'accounting_tax_firm' || kind === item);

  return (
    <div className="space-y-4">
      <p className="text-sm text-neutral-600">
        Messages from your website’s forms. Visitors are asked not to send Social Security or bank numbers; any that look like them are removed when the message arrives. Times are Guam time.
      </p>
      <FilterChipRow ariaLabel="Filter leads">
        <FilterChip label="All" active={!status} onClick={() => setFilter('status', undefined)} />
        {STATUSES.map((item) => <FilterChip key={item} label={SUBMISSION_STATUS_LABELS[item]} active={status === item} onClick={() => setFilter('status', status === item ? undefined : item)} />)}
        <FilterChipDivider />
        <FilterChip label="Every form" active={!kind} onClick={() => setFilter('kind', undefined)} />
        {kinds.map((item) => <FilterChip key={item} label={FORM_KIND_LABELS[item]} active={kind === item} onClick={() => setFilter('kind', kind === item ? undefined : item)} />)}
      </FilterChipRow>

      {notice && <Alert tone={notice.tone} role={notice.tone === 'error' ? 'alert' : 'status'}>{notice.text}</Alert>}

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={reload}>Try again</Button>
        </Alert>
      ) : !rows ? <p role="status" className="text-sm text-neutral-600">Loading leads…</p> : rows.length === 0 ? (
        <Alert tone="info">{status || kind ? 'No leads match these filters.' : 'No leads yet. Messages from your website’s forms appear here.'}</Alert>
      ) : (
        <div className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
          {/* Fixed layout: each column keeps its share and long names, emails and subjects wrap inside it,
              so Open and Erase stay in view on a laptop. Phones scroll sideways past the sticky first column.
              cn() doesn't merge classes, so the ! versions beat the table cells' own padding and nowrap. */}
          <Table stickyHeader containerClassName="max-h-[70vh]" className="min-w-[56rem] table-fixed" aria-label="Leads and inquiries" data-testid="website-leads-table">
            <colgroup>
              <col className="w-[21%]" />
              <col className="w-[11%]" />
              <col className="w-[12%]" />
              <col className="w-[16%]" />
              <col className="w-[25%]" />
              <col className="w-[15%]" />
            </colgroup>
            <TableHeader>
              <TableRow>
                <TableHead stickyLeft className={HEAD}>From</TableHead>
                <TableHead className={HEAD}>Form</TableHead>
                <TableHead className={HEAD}>Received</TableHead>
                <TableHead className={HEAD}>Status</TableHead>
                <TableHead className={HEAD}>Message</TableHead>
                <TableHead className={HEAD}><span className="sr-only">Actions</span></TableHead>
              </TableRow>
            </TableHeader>
            <TableBody className="bg-white">
              {rows.map((row) => (
                <TableRow key={row.id} className="bg-white align-top">
                  <TableCell stickyLeft className={CELL}>
                    <span className="block font-semibold text-neutral-950 [overflow-wrap:anywhere]">{who(row)}</span>
                    {!row.purged_at && row.submitter_email && <span className="mt-0.5 block text-xs text-neutral-600 [overflow-wrap:anywhere]">{row.submitter_email}</span>}
                  </TableCell>
                  <TableCell className={CELL}>{FORM_KIND_LABELS[row.form_kind]}</TableCell>
                  <TableCell className={CELL}>{formatGuamDateTime(row.submitted_at, { second: undefined })}</TableCell>
                  <TableCell className={CELL}>
                    {readOnly || row.purged_at ? <Badge variant={STATUS_VARIANT[row.status]}>{SUBMISSION_STATUS_LABELS[row.status]}</Badge> : (
                      <Select
                        aria-label={`Status for ${who(row)}`}
                        value={row.status}
                        disabled={savingId !== null}
                        className="px-2.5!"
                        onChange={(event) => { void changeStatus(row, event.target.value as WebsiteSubmissionStatus); }}
                        options={STATUSES.map((item) => ({ value: item, label: SUBMISSION_STATUS_LABELS[item] }))}
                      />
                    )}
                  </TableCell>
                  <TableCell className={CELL}>
                    <span className="line-clamp-2 text-neutral-800 [overflow-wrap:anywhere]">{row.purged_at ? 'Personal details erased.' : row.payload.topic || row.payload.subject || row.payload.message || '—'}</span>
                    <span className="mt-1 block"><RedactionBadge submission={row} /></span>
                  </TableCell>
                  <TableCell className={CELL}>
                    <div className="flex flex-col gap-2">
                      <Button type="button" variant="outline" className="w-full px-3!" onClick={() => setSelected(row)} aria-label={row.purged_at ? `Open erased message received ${formatGuamDateTime(row.submitted_at, { second: undefined })}` : `Open message from ${who(row)}`}>
                        <Eye aria-hidden="true" className="mr-1.5 h-4 w-4 shrink-0" />Open
                      </Button>
                      {!readOnly && !row.purged_at && (
                        <Button type="button" variant="ghost" className="w-full px-3!" disabled={purging} onClick={() => setPurgeTarget(row)} aria-label={`Erase message from ${who(row)}`}>
                          <Eraser aria-hidden="true" className="mr-1.5 h-4 w-4 shrink-0" />Erase
                        </Button>
                      )}
                    </div>
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </div>
      )}

      <TaxDialog
        open={Boolean(selected)}
        onOpenChange={(open) => { if (!open) setSelected(null); }}
        title={selected ? `${FORM_KIND_LABELS[selected.form_kind]} from ${who(selected)}` : 'Message'}
        description={selected ? `Received ${formatGuamDateTime(selected.submitted_at, { second: undefined })} (Guam time) · Reference ${selected.reference_uuid.slice(0, 8)}` : undefined}
        footer={<Button type="button" variant="outline" onClick={() => setSelected(null)}>Close</Button>}
      >
        {selected && <SubmissionDetail submission={selected} />}
      </TaxDialog>

      <TaxDialog
        open={Boolean(purgeTarget)}
        onOpenChange={(open) => { if (!open) setPurgeTarget(null); }}
        busy={purging}
        title="Erase this message for good?"
        description="The sender’s name, email, phone and message are deleted and can’t be brought back. Only the reference number and date stay."
        footer={(
          <>
            <Button type="button" variant="ghost" disabled={purging} onClick={() => setPurgeTarget(null)}>Keep it</Button>
            <Button type="button" variant="danger" loading={purging} onClick={() => { void purge(); }}>Erase message</Button>
          </>
        )}
      >
        <p className="text-sm text-neutral-700">Reply or save anything you need first.</p>
      </TaxDialog>
    </div>
  );
}

function SubmissionDetail({ submission }: { submission: WebsiteSubmission }): ReactElement {
  if (submission.purged_at) {
    return <p className="text-sm text-neutral-700">This message’s personal details were erased {formatGuamDateTime(submission.purged_at, { second: undefined })}.</p>;
  }
  const email = safeEmailHref(submission.submitter_email ?? undefined);
  const phone = safePhoneHref(submission.submitter_phone ?? undefined);
  const { payload } = submission;
  const rows: Array<[string, string | undefined]> = [
    ['Business name', payload.business_name],
    ['Business type', payload.entity_type && choiceLabel(payload.entity_type)],
    ['Tax year', payload.tax_year],
    ['Preferred contact', payload.preferred_contact && choiceLabel(payload.preferred_contact)],
    ['Services', payload.services?.map(choiceLabel).join(', ')],
    ['Topic', payload.topic],
    ['Subject', payload.subject],
    ['Sent from', [submission.source_hostname, payload.source_path].filter(Boolean).join('')],
  ];
  return (
    <div className="space-y-4 text-sm">
      <RedactionBadge submission={submission} />
      <dl className="grid gap-x-4 gap-y-2 sm:grid-cols-[9rem_minmax(0,1fr)]">
        <dt className="text-neutral-600">Name</dt>
        <dd className="break-words text-neutral-950">{submission.submitter_name || '—'}</dd>
        <dt className="text-neutral-600">Email</dt>
        <dd className="break-all">{email ? <a href={email} className="inline-flex min-h-11 items-center break-all font-semibold text-primary-700 underline-offset-4 hover:underline">{submission.submitter_email}</a> : submission.submitter_email || '—'}</dd>
        <dt className="text-neutral-600">Phone</dt>
        <dd className="break-words">{phone ? <a href={phone} className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline-offset-4 hover:underline">{submission.submitter_phone}</a> : submission.submitter_phone || '—'}</dd>
        {rows.filter(([, value]) => value).map(([label, value]) => (
          <div key={label} className="contents">
            <dt className="text-neutral-600">{label}</dt>
            <dd className="break-words text-neutral-950">{value}</dd>
          </div>
        ))}
      </dl>
      {payload.message && (
        <div>
          <p className="font-semibold text-neutral-900">Message</p>
          <p className="mt-1 whitespace-pre-line break-words text-neutral-800">{payload.message}</p>
        </div>
      )}
    </div>
  );
}

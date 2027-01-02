import { useEffect, useState, type ReactElement, type ReactNode } from 'react';
import { Link, useLocation, useParams } from 'react-router';
import { ArrowLeft, CheckCircle2, FileText, Link2, UserPlus, Users, XCircle } from 'lucide-react';
import { IntakeQueueOff } from '@/components/tax/intake/IntakeQueueOff';
import { IntakeStatusBadge } from '@/components/tax/intake/IntakeStatusBadge';
import { INTAKE_OUTCOME_DONE, INTAKE_SOURCE_LABELS, intakeLoadProblem, intakeName, intakeReviewProblem, TAX_INTAKE_PATH } from '@/components/tax/intake/intakeCopy';
import { CheckboxRow, ConfirmDialog } from '@/components/tax/TaxFormParts';
import { ClientPicker } from '@/components/tax/TaxPickers';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Skeleton } from '@/components/ui/skeleton';
import {
  DOCUMENT_CATEGORY_LABELS, errorCode, FILING_STATUS_LABELS, formatFileSize, guamDateTime, SCAN_STATUS_LABELS, taxClientPath, taxReturnPath,
} from '@/lib/tax-practice';
import { taxPracticeApi, type TaxClientDetail, type TaxClientSummary, type TaxDocumentCategory, type TaxFilingStatus, type TaxScanStatus } from '@/services/tax-practice';
import { taxIntakeReviewApi, type IntakeAnswers, type IntakeReviewOutcome, type IntakeSubmissionDetail } from '@/services/tax-intake-review';

interface ReviewDone {
  outcome: IntakeReviewOutcome;
  storagePurged?: boolean;
}

/** One submission in Intake review (#991): the answers beside the client on file, and the decision. */
export function TaxIntakeSubmissionDetail(): ReactElement {
  const context = useTaxPractice();
  const { submissionId = '' } = useParams();
  if (context.public_intake_active !== true) return <IntakeQueueOff />;
  // Keyed by the submission, so moving to another one starts with a clean merge target and outcome.
  return <SubmissionDetail key={submissionId} submissionId={submissionId} />;
}

/** Only active individual clients can take a merge; the server checks this too. */
const isMergeTarget = (client: TaxClientSummary): boolean => client.client_type === 'individual' && !client.internal && !client.archived;

function SubmissionDetail({ submissionId }: { submissionId: string }): ReactElement {
  const location = useLocation();
  const returnTo = typeof (location.state as { returnTo?: unknown } | null)?.returnTo === 'string' ? (location.state as { returnTo: string }).returnTo : '';
  const backPath = `${TAX_INTAKE_PATH}${returnTo.startsWith('?') ? returnTo : ''}`;
  const [submission, setSubmission] = useState<IntakeSubmissionDetail>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [target, setTarget] = useState<{ id: number; name: string } | null>(null);
  const [client, setClient] = useState<TaxClientDetail>();
  const [clientError, setClientError] = useState(false);
  // Bumped after a review, so fields the review just filled on the client show without a reload.
  const [clientRefresh, setClientRefresh] = useState(0);
  const [confirming, setConfirming] = useState<IntakeReviewOutcome | null>(null);
  const [replaceBank, setReplaceBank] = useState(false);
  const [actionError, setActionError] = useState<string>();
  const [done, setDone] = useState<ReviewDone | null>(null);
  const [busy, runOnce] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(undefined);
    taxIntakeReviewApi.get(submissionId, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        setSubmission(next);
        setTarget((current) => current ?? (next.matched_tax_client ? { id: next.matched_tax_client.id, name: next.matched_tax_client.display_name } : null));
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setLoadError(intakeLoadProblem(error, 'This submission couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [submissionId, attempt]);

  // The client the answers are compared with: the merge target (the matched client unless staff chose another).
  const comparedId = submission?.status === 'pending_review' ? target?.id : submission?.tax_client_id ?? undefined;
  useEffect(() => {
    if (!comparedId) {
      setClient(undefined);
      return;
    }
    const controller = new AbortController();
    setClientError(false);
    taxPracticeApi.getClient(comparedId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setClient(next); })
      .catch(() => { if (!controller.signal.aborted) { setClient(undefined); setClientError(true); } });
    return () => controller.abort();
  }, [comparedId, clientRefresh]);
  // Never another client's values under this one's name while it loads.
  const comparedClient = comparedId && client?.id === comparedId ? client : undefined;
  const clientLoading = Boolean(comparedId) && !comparedClient && !clientError;

  // With nobody chosen, the only thing wrong is that box, so it says so itself.
  const needsTarget = confirming === 'merge' && !target;

  const open = (outcome: IntakeReviewOutcome): void => {
    setActionError(undefined);
    setReplaceBank(false);
    // Merge starts from the matched client each time, as its button says.
    const matchedClient = submission?.matched_tax_client;
    if (outcome === 'merge' && matchedClient) setTarget({ id: matchedClient.id, name: matchedClient.display_name });
    setConfirming(outcome);
  };

  const review = (): Promise<void> => runOnce(async () => {
    if (!submission || !confirming) return;
    if (confirming === 'merge' && !target) {
      setActionError('Choose the client to merge into.');
      return;
    }
    try {
      const result = confirming === 'approve_new' ? await taxIntakeReviewApi.approveNew(submission.id)
        : confirming === 'keep_separate' ? await taxIntakeReviewApi.keepSeparate(submission.id)
          : confirming === 'reject' ? await taxIntakeReviewApi.reject(submission.id)
            : await taxIntakeReviewApi.merge(submission.id, { tax_client_id: target?.id, replace_bank_details: replaceBank });
      setSubmission(result.submission);
      setClientRefresh((value) => value + 1);
      setDone({ outcome: confirming, storagePurged: result.storage_purged });
      setConfirming(null);
      globalThis.scrollTo?.({ top: 0, behavior: 'smooth' });
    } catch (error) {
      setActionError(intakeReviewProblem(error));
      if (errorCode(error) === 'tax_intake_already_reviewed') setAttempt((value) => value + 1);
    }
  });

  if (loadError) {
    return (
      <div className="mx-auto max-w-5xl space-y-4">
        <BackLink to={backPath} />
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      </div>
    );
  }
  if (!submission) {
    return (
      <div className="mx-auto max-w-5xl space-y-3" role="status" aria-label="Loading the submission">
        <Skeleton className="h-10 w-64 rounded-xl" />
        <Skeleton className="h-40 w-full rounded-2xl" />
        <Skeleton className="h-64 w-full rounded-2xl" />
      </div>
    );
  }

  const name = intakeName(submission);
  const answers = submission.answers;
  const pending = submission.status === 'pending_review';
  const matched = submission.matched_tax_client;
  const year = answers.tax_year ?? submission.tax_year;
  const liveDocuments = submission.documents;
  const attachable = liveDocuments.filter((document) => document.scan_status !== 'infected').length;
  const hasBank = Boolean(answers.bank_account_number || answers.bank_routing_number);
  const targetName = target?.name || 'the chosen client';

  return (
    <div className="mx-auto max-w-5xl space-y-5">
      <BackLink to={backPath} />
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <h1 className="break-words font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">{name}</h1>
          <p className="mt-1.5 text-sm text-neutral-600">
            {year ? `${year} tax year · ` : ''}From the {INTAKE_SOURCE_LABELS[submission.source].toLowerCase()} · Received {guamDateTime(submission.submitted_at)}
          </p>
        </div>
        <IntakeStatusBadge status={submission.status} />
      </div>

      {done && (
        <Alert tone="success" role="status">
          <p className="font-semibold">{INTAKE_OUTCOME_DONE[done.outcome]}</p>
          <p className="mt-1">The visitor’s upload link is turned off, so no more files can be added to this form.</p>
          {done.outcome === 'reject' && done.storagePurged === false && <p className="mt-1">Its uploaded files will be removed by the nightly cleanup.</p>}
        </Alert>
      )}

      {pending && matched && (
        <Alert tone="warning" className="flex items-start gap-2">
          <Link2 aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
          <span>
            The email matches an existing client, <Link to={taxClientPath(matched.id)} className="font-semibold underline underline-offset-4">{matched.display_name}</Link>.
            Check the answers below before you merge or keep them separate. The person who sent the form isn’t told about the match.
          </span>
        </Alert>
      )}

      {!pending && <ReviewedPanel submission={submission} />}

      {pending && (
        <section aria-labelledby="intake-decide" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
          <h2 id="intake-decide" className="text-base font-bold text-neutral-950">Decide what to do</h2>
          <p className="mt-1 text-sm leading-6 text-neutral-600">
            {submission.upload_open
              ? 'Until you decide, the person can still add documents with their 24-hour upload link. Any decision turns that link off right away.'
              : 'The person’s 24-hour upload link has expired, so no more files can be added.'}
          </p>
          <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:flex-wrap">
            {matched ? (
              <>
                <Button type="button" onClick={() => open('merge')}><Users aria-hidden="true" className="mr-2 h-4 w-4" />Merge into {matched.display_name}</Button>
                <Button type="button" variant="outline" onClick={() => open('keep_separate')}><UserPlus aria-hidden="true" className="mr-2 h-4 w-4" />Keep separate</Button>
              </>
            ) : (
              <>
                <Button type="button" onClick={() => open('approve_new')}><UserPlus aria-hidden="true" className="mr-2 h-4 w-4" />Add as new client</Button>
                <Button type="button" variant="outline" onClick={() => open('merge')}><Users aria-hidden="true" className="mr-2 h-4 w-4" />Merge into a client</Button>
              </>
            )}
            <Button type="button" variant="outline" className="sm:ml-auto" onClick={() => open('reject')}><XCircle aria-hidden="true" className="mr-2 h-4 w-4" />Reject</Button>
          </div>
        </section>
      )}

      <TaxPanelErrorBoundary resetKey={`${submission.id}:${comparedId ?? 'none'}`} title="The comparison couldn’t be shown." description="The answers are safe. Reload the page to try again.">
        <Comparison answers={answers} client={comparedClient} loading={clientLoading} clientName={pending ? target?.name : undefined} clientError={clientError} />
      </TaxPanelErrorBoundary>

      <TaxPanelErrorBoundary resetKey={submission.id} title="The documents couldn’t be shown." description="Nothing was lost. Reload the page to try again.">
        <section aria-labelledby="intake-documents" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
          <h2 id="intake-documents" className="text-base font-bold text-neutral-950">Uploaded documents</h2>
          {liveDocuments.length === 0 ? (
            <p className="mt-2 text-sm text-neutral-600">No documents were uploaded with this form.</p>
          ) : (
            <ul className="mt-3 divide-y divide-neutral-200">
              {liveDocuments.map((document) => {
                const scan = SCAN_STATUS_LABELS[document.scan_status as TaxScanStatus] ?? SCAN_STATUS_LABELS.pending;
                return (
                  <li key={document.id} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                    <span className="flex min-w-0 items-start gap-3">
                      <FileText aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-neutral-500" />
                      <span className="min-w-0">
                        <span className="block break-all text-sm font-semibold text-neutral-950">{document.filename}</span>
                        <span className="block text-xs text-neutral-600">
                          {DOCUMENT_CATEGORY_LABELS[document.category as TaxDocumentCategory] ?? 'Other'} · {formatFileSize(document.byte_size)}
                        </span>
                      </span>
                    </span>
                    <span title={scan.detail}><Badge variant={scan.variant}>{scan.label}</Badge></span>
                  </li>
                );
              })}
            </ul>
          )}
        </section>
      </TaxPanelErrorBoundary>

      <ConfirmDialog
        open={confirming !== null}
        title={confirming === 'approve_new' ? `Add ${name} as a new client?`
          : confirming === 'keep_separate' ? `Keep ${name} separate?`
            : confirming === 'merge' ? (target ? `Merge into ${targetName}?` : 'Merge into which client?')
              : 'Reject this form?'}
        description={confirmText(confirming, { name, matchedName: matched?.display_name, targetName, year, attachable, total: liveDocuments.length, replaceBank: hasBank && replaceBank })}
        confirmLabel={confirming === 'approve_new' ? 'Add as new client' : confirming === 'keep_separate' ? 'Keep separate' : confirming === 'merge' ? 'Merge' : 'Reject form'}
        danger={confirming === 'reject'}
        busy={busy}
        error={needsTarget ? undefined : actionError}
        onCancel={() => { if (!busy) setConfirming(null); }}
        onConfirm={() => { void review(); }}
      >
        {confirming === 'merge' && (
          <div className="space-y-3">
            {(!matched || target?.id !== matched.id) && (
              <ClientPicker
                label="Client to merge into"
                value={target?.id ?? null}
                name={target?.name ?? ''}
                onPick={(picked) => { setTarget(picked ? { id: picked.id, name: picked.display_name } : null); setActionError(undefined); }}
                error={needsTarget ? actionError : undefined}
                emptyHint="No active individual client matches. Add this person as a new client instead."
                clientType="individual"
                eligible={isMergeTarget}
              />
            )}
            {matched && target?.id === matched.id && (
              <button type="button" className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-4" onClick={() => setTarget(null)}>
                Merge into a different client
              </button>
            )}
            {hasBank && (
              <CheckboxRow
                label="Replace the bank details on file with the ones from this form"
                hint={`Leave this unchecked to keep ${targetName}’s current bank details. If the client has none on file, the form’s details are added either way.`}
                checked={replaceBank}
                onChange={setReplaceBank}
                disabled={busy}
              />
            )}
          </div>
        )}
      </ConfirmDialog>
    </div>
  );
}

function confirmText(outcome: IntakeReviewOutcome | null, facts: {
  name: string; matchedName?: string; targetName: string; year?: number | null; attachable: number; total: number; replaceBank: boolean;
}): ReactNode {
  const files = facts.attachable === 1 ? 'the 1 uploaded file' : `the ${facts.attachable} uploaded files`;
  const attach = facts.attachable > 0 ? ` and ${files} that passed or are waiting for the virus check are attached` : '';
  const returnText = facts.year ? `a ${facts.year} return` : 'a return for that tax year';
  const revoke = 'The person’s upload link turns off right away.';
  switch (outcome) {
    case 'approve_new':
      return `A new client and ${returnText} are created from these answers${attach}. ${revoke}`;
    case 'keep_separate':
      return `A new client is created even though the email matches ${facts.matchedName ?? 'an existing client'}, with ${returnText}${attach}. ${facts.matchedName ?? 'The existing client'} isn’t changed. ${revoke}`;
    case 'merge':
      return `Blank contact details on ${facts.targetName} are filled from the form; contact details already on file aren’t overwritten. ${facts.replaceBank
        ? `${facts.targetName}’s existing bank details will be replaced with the ones from this form.`
        : `${facts.targetName}’s bank details on file are kept; the form’s are added only if there are none.`} ${facts.targetName}’s ${facts.year ? `${facts.year} ` : ''}return is used, or created if there isn’t one${attach}. ${revoke}`;
    case 'reject':
      return `No client is created${facts.total > 0 ? `, and the ${facts.total === 1 ? 'uploaded file is' : `${facts.total} uploaded files are`} deleted` : ''}. ${revoke} This can’t be undone.`;
    default:
      return '';
  }
}

function BackLink({ to }: { to: string }): ReactElement {
  return (
    <Link to={to} className="inline-flex min-h-11 items-center gap-2 rounded-full px-2 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />Back to intake review
    </Link>
  );
}

/** A reviewed form: what was decided, when, and where its client and return are now (UX-04). */
function ReviewedPanel({ submission }: { submission: IntakeSubmissionDetail }): ReactElement {
  return (
    <section aria-labelledby="intake-outcome" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <h2 id="intake-outcome" className="flex items-center gap-2 text-base font-bold text-neutral-950">
        <CheckCircle2 aria-hidden="true" className="h-5 w-5 text-success-700" />Reviewed{submission.reviewed_at ? ` ${guamDateTime(submission.reviewed_at)}` : ''}
      </h2>
      <p className="mt-1 text-sm text-neutral-600">The person’s upload link is off, and bank numbers from the form are no longer stored with it.</p>
      {(submission.tax_client_id || submission.tax_return_id) && (
        <div className="mt-4 flex flex-col gap-2 sm:flex-row">
          {submission.tax_client_id && (
            <Link to={taxClientPath(submission.tax_client_id)} className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
              Open the client
            </Link>
          )}
          {submission.tax_return_id && (
            <Link to={taxReturnPath(submission.tax_return_id)} className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
              Open the {submission.tax_year ? `${submission.tax_year} ` : ''}return
            </Link>
          )}
        </div>
      )}
    </section>
  );
}

const yesNo = (value: boolean | undefined): string | undefined => (value === undefined ? undefined : value ? 'Yes' : 'No');
const filing = (value: string | null | undefined): string | undefined => (value ? FILING_STATUS_LABELS[value as TaxFilingStatus] ?? value : undefined);

/**
 * The answers beside the client on file, field by field. Birth dates and bank
 * numbers are the API's masked values on both sides; nothing here reveals them.
 */
function Comparison({ answers, client, loading, clientName, clientError }: {
  answers: IntakeAnswers; client?: TaxClientDetail; loading: boolean; clientName?: string; clientError: boolean;
}): ReactElement {
  const onFile = Boolean(client);
  const rows: Array<[string, string | undefined, string | undefined]> = [
    ['First name', answers.first_name, client?.first_name ?? undefined],
    ['Last name', answers.last_name, client?.last_name ?? undefined],
    ['Email', answers.email, client?.email ?? undefined],
    ['Phone', answers.phone, client?.phone ?? undefined],
    ['Date of birth', answers.date_of_birth, client?.date_of_birth ?? undefined],
    ['Mailing address', answers.mailing_address, client?.mailing_address ?? undefined],
    ['Filing status', filing(answers.filing_status), filing(client?.filing_status)],
    ['Spouse', answers.spouse_name, client?.spouse_name ?? undefined],
    ['Spouse’s date of birth', answers.spouse_dob, client?.spouse_dob ?? undefined],
    ['Direct deposit', yesNo(answers.wants_direct_deposit), client ? yesNo(client.wants_direct_deposit) : undefined],
    ['Account type', answers.bank_account_type === 'checking' ? 'Checking' : answers.bank_account_type === 'savings' ? 'Savings' : undefined,
      client?.bank_account_type === 'checking' ? 'Checking' : client?.bank_account_type === 'savings' ? 'Savings' : undefined],
    ['Routing number', answers.bank_routing_number, client?.bank_routing_number ?? undefined],
    ['Account number', answers.bank_account_number, client?.bank_account_number ?? undefined],
    ['Filed last year', yesNo(answers.has_prior_year_return), client ? yesNo(client.has_prior_year_return) : undefined],
    ['Cryptocurrency', yesNo(answers.has_crypto_transactions), client ? yesNo(client.has_crypto_transactions) : undefined],
    ['Other income', answers.other_income, client?.other_income ?? undefined],
    ['Changes since last year', answers.changes_from_prior_year, client?.changes_from_prior_year ?? undefined],
    ['Email updates', answers.notification_preference === 'none' ? 'No' : answers.notification_preference ? 'Yes' : undefined,
      client ? (client.notification_preference === 'none' ? 'No' : 'Yes') : undefined],
  ];
  const differs = (left?: string, right?: string): boolean =>
    Boolean(onFile && left && right && left.trim().toLowerCase() !== right.trim().toLowerCase());
  const dependents = answers.dependents ?? [];

  return (
    <section aria-labelledby="intake-compare" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <h2 id="intake-compare" className="text-base font-bold text-neutral-950">{onFile ? 'Answers beside the client on file' : 'Answers from the form'}</h2>
      {loading && <p role="status" className="mt-1 text-sm text-neutral-600">Loading the client on file{clientName ? ` (${clientName})` : ''}…</p>}
      {clientError && <p className="mt-1 text-sm text-danger-700">The client on file couldn’t be loaded, so only the form’s answers show.</p>}
      {answers.bank_details_scrubbed && <p className="mt-1 text-sm text-neutral-600">Bank numbers from the form were moved to the client or removed when it was reviewed.</p>}
      <div className={`mt-3 hidden gap-4 border-b border-neutral-200 pb-2 text-xs font-semibold uppercase tracking-wide text-neutral-600 sm:grid ${onFile ? 'sm:grid-cols-[12rem_minmax(0,1fr)_minmax(0,1fr)]' : 'sm:grid-cols-[12rem_minmax(0,1fr)]'}`}>
        <span>Question</span>
        <span>From the form</span>
        {onFile && <span>On file{clientName ? ` for ${clientName}` : ''}</span>}
      </div>
      <dl className="divide-y divide-neutral-100">
        {rows.filter(([, left, right]) => left || right).map(([label, left, right]) => (
          <div key={label} className={`grid gap-1 py-2.5 sm:gap-4 ${onFile ? 'sm:grid-cols-[12rem_minmax(0,1fr)_minmax(0,1fr)]' : 'sm:grid-cols-[12rem_minmax(0,1fr)]'}`}>
            <dt className="text-sm font-semibold text-neutral-700">{label}</dt>
            <dd className="min-w-0 break-words text-sm text-neutral-950">
              <span className="text-xs font-semibold text-neutral-600 sm:hidden">From the form: </span>{left ?? '—'}
              {differs(left, right) && <Badge variant="warning" className="ml-2">Different</Badge>}
            </dd>
            {onFile && (
              <dd className="min-w-0 break-words text-sm text-neutral-700">
                <span className="text-xs font-semibold text-neutral-600 sm:hidden">On file: </span>{right ?? '—'}
              </dd>
            )}
          </div>
        ))}
      </dl>
      {dependents.length > 0 && (
        <div className="mt-4">
          <h3 className="text-sm font-bold text-neutral-950">Dependents on the form</h3>
          <ul className="mt-2 space-y-1 text-sm text-neutral-800">
            {dependents.map((dependent, index) => (
              <li key={index} className="break-words">
                {dependent.name ?? 'No name'}{dependent.relationship ? ` · ${dependent.relationship}` : ''}{dependent.date_of_birth ? ' · birth date given' : ''}
              </li>
            ))}
          </ul>
        </div>
      )}
      {answers.comments && (
        <div className="mt-4">
          <h3 className="text-sm font-bold text-neutral-950">Comments</h3>
          <p className="mt-1 whitespace-pre-line break-words text-sm text-neutral-800">{answers.comments}</p>
        </div>
      )}
    </section>
  );
}

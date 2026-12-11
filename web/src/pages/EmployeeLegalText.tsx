import { useCallback, useEffect, useId, useState, type FormEvent } from 'react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { LegalText } from '@/lib/legalText';
import { guamToday } from '@/lib/tax-practice';
import { cn, formatGuamDate } from '@/lib/utils';
import {
  employeeLegalTextApi,
  type LegalTextDocument,
  type LegalTextIndex,
  type LegalTextKind,
  type LegalTextVersion,
  type ReviewStatus,
} from '@/services/employee-legal-text-api';

const KIND_ORDER: LegalTextKind[] = ['terms', 'privacy', 'pay_statements', 'w2gu'];
const KIND_LABELS: Record<LegalTextKind, string> = {
  terms: 'Employee App Terms',
  privacy: 'Privacy Notice',
  pay_statements: 'Pay statement consent',
  w2gu: 'W-2GU consent',
};
const PREVIEW_CLASSES = {
  root: 'space-y-4 text-sm leading-6 text-neutral-700',
  section: 'space-y-2',
  heading: 'text-base font-semibold text-neutral-900',
  subheading: 'font-semibold text-neutral-900',
  list: 'list-disc space-y-1 pl-6',
};

function errorText(error: unknown, fallback: string): string {
  return error instanceof Error && error.message ? error.message : fallback;
}

function asksAgainCopy(kind: LegalTextKind): string {
  return kind === 'terms' || kind === 'privacy'
    ? 'Signed-in employees are asked to agree at their next sign-in, and new sign-ups agree to it.'
    : 'Employees who consented to earlier wording are asked to consent again; until then their paper delivery continues.';
}

function ReviewBadge({ status }: { status: ReviewStatus }) {
  return status === 'approved'
    ? <Badge variant="success">Review complete</Badge>
    : <Badge variant="warning">Review pending</Badge>;
}

function Preview({ text, title }: { text: string; title: string }) {
  return (
    <div className="space-y-4 rounded-lg border border-neutral-200 bg-white p-4" data-testid="legal-text-preview">
      <h2 className="text-lg font-semibold text-neutral-900">{title}</h2>
      <LegalText text={text} classes={PREVIEW_CLASSES} />
    </div>
  );
}

export function EmployeeLegalText() {
  const [index, setIndex] = useState<LegalTextIndex | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const [kind, setKind] = useState<LegalTextKind>('terms');
  const [status, setStatus] = useState<{ tone: 'success' | 'error'; text: string } | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    let active = true;
    setLoadError(null);
    employeeLegalTextApi.index()
      .then((data) => { if (active) setIndex(data); })
      .catch((error) => { if (active) setLoadError(errorText(error, 'Could not load the legal text.')); });
    return () => { active = false; };
  }, [attempt]);

  const reload = useCallback(async (message?: string) => {
    const data = await employeeLegalTextApi.index();
    setIndex(data);
    if (message) setStatus({ tone: 'success', text: message });
  }, []);

  // Resolves to null when it worked, else the reason it didn't.
  const run = useCallback(async (action: () => Promise<unknown>, done: string): Promise<string | null> => {
    setBusy(true);
    setStatus(null);
    try {
      await action();
      await reload(done);
      return null;
    } catch (error) {
      const reason = errorText(error, 'Could not save. Try again.');
      setStatus({ tone: 'error', text: reason });
      return reason;
    } finally {
      setBusy(false);
    }
  }, [reload]);

  const document = index?.documents.find((doc) => doc.kind === kind) ?? null;

  return (
    <>
      <Header title="Employee app legal text" description="The terms, privacy notice and e-delivery consents employees agree to, with version history and review notes." organizationWide />
      <div className="mx-auto max-w-4xl space-y-6 px-4 py-6 sm:p-6">
        {loadError && (
          <div role="alert" className="space-y-3 rounded-lg bg-danger-50 p-4 text-sm text-danger-700">
            <p>{loadError}</p>
            <Button type="button" variant="outline" className="min-h-11" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
          </div>
        )}
        {!loadError && !index && <p role="status" className="text-sm text-neutral-600">Loading legal text…</p>}

        {index && (
          <>
            <div data-scroll-row role="tablist" aria-label="Document" className="-mx-1 flex items-center gap-2 overflow-x-auto whitespace-nowrap px-1">
              {KIND_ORDER.map((value) => (
                <button key={value} type="button" role="tab" aria-selected={kind === value}
                  className={cn('min-h-11 shrink-0 rounded-full border px-4 text-sm font-medium',
                    kind === value ? 'border-primary-600 bg-primary-600 text-white' : 'border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50')}
                  onClick={() => { setKind(value); setStatus(null); }}>
                  {KIND_LABELS[value]}
                </button>
              ))}
            </div>

            {!index.can_manage && (
              <Alert tone="info">This wording is shared by every client. Only a platform administrator can change it.</Alert>
            )}
            {status && (
              <div role={status.tone === 'error' ? 'alert' : 'status'}
                className={cn('rounded-lg p-4 text-sm', status.tone === 'error' ? 'bg-danger-50 text-danger-700' : 'bg-success-50 text-success-800')}>
                {status.text}
              </div>
            )}

            {document && <DocumentPanel key={document.kind} document={document} canManage={index.can_manage} busy={busy} run={run} />}
          </>
        )}
      </div>
    </>
  );
}

function DocumentPanel({ document, canManage, busy, run }: {
  document: LegalTextDocument;
  canManage: boolean;
  busy: boolean;
  run: (action: () => Promise<unknown>, done: string) => Promise<string | null>;
}) {
  const draft = document.versions.find((version) => version.status === 'draft') ?? null;
  const published = document.versions.filter((version) => version.status === 'published');
  const current = published.find((version) => version.id === document.current_text_id) ?? null;
  const scheduled = published.filter((version) => version.effective_at && new Date(version.effective_at) > new Date());

  return (
    <div className="space-y-6">
      <section aria-labelledby="legal-current" className="space-y-3 rounded-lg border border-neutral-200 bg-white p-4">
        <h2 id="legal-current" className="text-base font-semibold text-neutral-900">In effect now</h2>
        {current ? (
          <VersionSummary version={current} />
        ) : document.fallback?.source === 'static_page' ? (
          <p className="text-sm text-neutral-700">
            Nothing published here yet. Employees see the current page at <code className="break-all">{document.fallback.url}</code>
            {document.fallback.version ? ` (version ${document.fallback.version})` : ''}.
          </p>
        ) : document.fallback?.source === 'disclosure' ? (
          <p className="text-sm text-neutral-700">Nothing published here yet. Employees see the built-in wording, version {document.fallback.version}. A new draft starts from it.</p>
        ) : (
          <p className="text-sm text-neutral-700">Nothing published yet.</p>
        )}
        {scheduled.map((version) => (
          <p key={version.id} className="text-sm text-neutral-700">
            <Badge variant="info">Scheduled</Badge> {version.label} takes effect {formatGuamDate(version.effective_at)}.
          </p>
        ))}
      </section>

      {draft ? (
        <DraftEditor key={draft.id} draft={draft} canManage={canManage} busy={busy} run={run} />
      ) : canManage && (
        <Button type="button" className="min-h-11" disabled={busy}
          onClick={() => void run(() => employeeLegalTextApi.createDraft(document.kind), 'Draft started from the wording in effect.')}>
          Start a new draft
        </Button>
      )}

      <section aria-labelledby="legal-history" className="space-y-3">
        <h2 id="legal-history" className="text-base font-semibold text-neutral-900">Version history</h2>
        {published.length === 0 ? (
          <p className="text-sm text-neutral-600">No published versions yet.</p>
        ) : (
          <ul className="space-y-3">
            {published.map((version) => (
              <li key={version.id} className="space-y-2 rounded-lg border border-neutral-200 bg-white p-4">
                <VersionSummary version={version} />
                <details>
                  <summary className="inline-flex min-h-11 cursor-pointer items-center text-sm font-medium text-primary-700">Show wording</summary>
                  <Preview text={version.body} title={version.title} />
                </details>
              </li>
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}

function VersionSummary({ version }: { version: LegalTextVersion }) {
  return (
    <div className="space-y-2 text-sm text-neutral-700">
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-semibold text-neutral-900">{version.title} {version.label}</span>
        <ReviewBadge status={version.review_status} />
      </div>
      <p>
        Effective {formatGuamDate(version.effective_at)} · Published {formatGuamDate(version.published_at)}
        {version.published_by ? ` by ${version.published_by}` : ''}
      </p>
      {version.public_path && <p className="break-all">In the employee app at <code>{version.public_path}</code></p>}
      {version.review_notes && <p className="whitespace-pre-line break-words">Review notes: {version.review_notes}</p>}
    </div>
  );
}

function DraftEditor({ draft, canManage, busy, run }: {
  draft: LegalTextVersion;
  canManage: boolean;
  busy: boolean;
  run: (action: () => Promise<unknown>, done: string) => Promise<string | null>;
}) {
  const bodyId = useId();
  const notesId = useId();
  const [title, setTitle] = useState(draft.title);
  const [body, setBody] = useState(draft.body);
  const [notes, setNotes] = useState(draft.review_notes ?? '');
  const [previewing, setPreviewing] = useState(false);
  const [publishing, setPublishing] = useState(false);
  // After a save, take the server's tidied wording (trimmed lines, single
  // spaces in the title), so the draft reads as saved and can be published.
  useEffect(() => {
    setTitle(draft.title);
    setBody(draft.body);
    setNotes(draft.review_notes ?? '');
  }, [draft.title, draft.body, draft.review_notes, draft.updated_at]);
  const changed = title !== draft.title || body !== draft.body || notes !== (draft.review_notes ?? '');

  const save = (event?: FormEvent) => {
    event?.preventDefault();
    void run(() => employeeLegalTextApi.updateDraft(draft.id, { title, body, review_notes: notes }), 'Draft saved.');
  };

  const remove = () => {
    if (!window.confirm('Delete this draft? Published versions stay as they are.')) return;
    void run(() => employeeLegalTextApi.deleteDraft(draft.id), 'Draft deleted.');
  };

  return (
    <section aria-labelledby="legal-draft" className="space-y-4 rounded-lg border border-warning-200 bg-warning-50/40 p-4">
      <div className="flex flex-wrap items-center gap-2">
        <h2 id="legal-draft" className="text-base font-semibold text-neutral-900">Draft</h2>
        <Badge variant="warning">Not published</Badge>
        <span className="text-sm text-neutral-600">Last saved {formatGuamDate(draft.updated_at)}{draft.updated_by ? ` by ${draft.updated_by}` : ''}</span>
      </div>

      {previewing ? (
        <Preview text={body} title={title} />
      ) : (
        <form className="space-y-4" onSubmit={save}>
          <Input label="Title" value={title} maxLength={200} disabled={!canManage || busy} onChange={(event) => setTitle(event.target.value)} />
          <div className="space-y-2">
            <label htmlFor={bodyId} className={FIELD_LABEL}>Wording</label>
            <p className="text-sm text-neutral-600">Start a heading with ##, a bullet point with -, and leave a blank line between paragraphs. **Bold** works too. HTML isn’t allowed.</p>
            <Textarea id={bodyId} value={body} rows={16} disabled={!canManage || busy} className="font-mono"
              onChange={(event) => setBody(event.target.value)} />
          </div>
          <div className="space-y-2">
            <label htmlFor={notesId} className={FIELD_LABEL}>Reviewed by / review notes (optional)</label>
            <Textarea id={notesId} value={notes} rows={3} maxLength={4000} disabled={!canManage || busy}
              placeholder="Reviewed by [counsel] on [date]: approved with edits to section 3."
              onChange={(event) => setNotes(event.target.value)} />
          </div>
        </form>
      )}

      <div className="flex flex-wrap gap-2">
        <Button type="button" variant="outline" className="min-h-11" onClick={() => setPreviewing((value) => !value)}>
          {previewing ? 'Back to editing' : 'Preview'}
        </Button>
        {canManage && (
          <>
            <Button type="button" variant="outline" className="min-h-11" disabled={busy || !changed} onClick={() => save()}>Save draft</Button>
            <Button type="button" className="min-h-11" disabled={busy || changed} title={changed ? 'Save the draft first' : undefined}
              onClick={() => setPublishing(true)}>
              Publish…
            </Button>
            <Button type="button" variant="ghost" className="min-h-11 text-danger-700" disabled={busy} onClick={remove}>Delete draft</Button>
          </>
        )}
      </div>
      {canManage && changed && <p className="text-sm text-neutral-600">Save the draft before publishing it.</p>}

      {publishing && (
        <PublishDialog draft={draft} busy={busy} onClose={() => setPublishing(false)}
          onPublish={async (input) => {
            const failure = await run(() => employeeLegalTextApi.publish(draft.id, input), `${draft.title} published.`);
            if (!failure) setPublishing(false);
            return failure;
          }} />
      )}
    </section>
  );
}

function PublishDialog({ draft, busy, onClose, onPublish }: {
  draft: LegalTextVersion;
  busy: boolean;
  onClose: () => void;
  onPublish: (input: { effective_on: string; review_status: ReviewStatus; review_notes: string }) => Promise<string | null>;
}) {
  const today = guamToday();
  const [effectiveOn, setEffectiveOn] = useState(today);
  const [reviewStatus, setReviewStatus] = useState<ReviewStatus>(draft.review_status);
  const [notes, setNotes] = useState(draft.review_notes ?? '');
  const notesId = useId();
  const [error, setError] = useState<string | null>(null);

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    setError(null);
    setError(await onPublish({ effective_on: effectiveOn, review_status: reviewStatus, review_notes: notes }));
  };

  return (
    <Dialog open onOpenChange={(next) => { if (!next) onClose(); }}>
      <DialogContent className="w-full max-w-lg overflow-x-hidden">
        <DialogHeader>
          <DialogTitle>Publish {draft.title}</DialogTitle>
          <DialogDescription>A published version can’t be edited or deleted. To change it later, start a new draft.</DialogDescription>
        </DialogHeader>
        <form className="mt-4 space-y-4" onSubmit={(event) => void submit(event)}>
          {error && <Alert tone="error">{error}</Alert>}
          <Input label="Effective date (Guam)" type="date" min={today} value={effectiveOn} required
            onChange={(event) => setEffectiveOn(event.target.value)}
            helperText={effectiveOn === today ? 'Takes effect as soon as you publish.' : 'Takes effect at the start of this day.'} />
          <fieldset className="space-y-2">
            <legend className={FIELD_LABEL}>Specialist review</legend>
            {([
              ['pending', 'Still in review: publish now, review later'],
              ['approved', 'Review is complete'],
            ] as const).map(([value, label]) => (
              <label key={value} className="flex min-h-11 items-center gap-2 text-sm text-neutral-800">
                <input type="radio" name="review_status" value={value} checked={reviewStatus === value} onChange={() => setReviewStatus(value)} />
                {label}
              </label>
            ))}
          </fieldset>
          <div className="space-y-2">
            <label htmlFor={notesId} className={FIELD_LABEL}>Reviewed by / review notes (optional)</label>
            <Textarea id={notesId} value={notes} rows={3} maxLength={4000} onChange={(event) => setNotes(event.target.value)} />
          </div>
          <p className="text-sm text-neutral-700">{asksAgainCopy(draft.kind)}</p>
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" className="min-h-11" onClick={onClose}>Cancel</Button>
            <Button type="submit" className="min-h-11" disabled={busy || !effectiveOn}>Publish</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

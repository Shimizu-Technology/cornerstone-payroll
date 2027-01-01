import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ArrowDown, ArrowLeft, ArrowUp, Pencil, Plus, Power, PowerOff, Sparkles } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { CheckboxRow, FieldGroup, TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { useIsTaxAdmin } from '@/components/tax/TaxPracticeContext';
import { errorCode, PORTAL_ACTION_LABELS, stageSlugFromName, TAX_RETURNS_PATH, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxPortalActionKind, type TaxWorkflowStage, type TaxWorkflowStageInput } from '@/services/tax-practice';

const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

/** A refused stage change, in plain English. */
function stageProblem(error: unknown): string {
  switch (errorCode(error)) {
    case 'stage_has_unapproved_returns':
      return 'Returns in this stage still need approval. Move them back for review before turning on this rule.';
    case 'stage_has_unsigned_returns':
      return 'Some returns already in this stage don’t have a signed or waived signature yet, so it can’t start requiring one. Get those signatures, or move those returns back, then try again. Nothing was changed.';
    case 'workflow_stage_limit':
      return 'Your practice has the most stages allowed. Turn off or reuse a stage instead of adding one.';
    case 'workflow_stage_order_invalid':
      return 'The stages changed while you were reordering. The latest order is shown; try again.';
    case 'workflow_stage_seed_conflict':
      return 'A standard stage clashes with one of your existing stages. Rename that stage, then try again.';
    case 'tax_admin_required':
      return 'Only Tax admins can change stages.';
    default: {
      const message = validationMessage(error, 'The stage couldn’t be saved.');
      if (/\bslug\b/i.test(message) && /already|taken|used/i.test(message)) {
        return 'A stage with that name already exists. Choose another name. Nothing was changed.';
      }
      return `${message} Nothing was changed.`;
    }
  }
}

function StageFlags({ stage }: { stage: TaxWorkflowStage }): ReactElement {
  return (
    <span className="flex flex-wrap gap-1.5">
      {!stage.is_active && <Badge>Turned off</Badge>}
      {stage.requires_review_before_entry && <Badge variant="warning">Approval needed first</Badge>}
      {stage.requires_signature_before_entry && <Badge variant="warning">Signature needed first</Badge>}
      {stage.requests_signature_on_entry && <Badge variant="info">Asks for a signature</Badge>}
      {stage.is_terminal && <Badge variant="success">Final stage</Badge>}
      {stage.portal_action_kind !== 'none' && <Badge variant="outline">{PORTAL_ACTION_LABELS[stage.portal_action_kind]}</Badge>}
      {stage.notify_client && <Badge variant="outline">Emails the client</Badge>}
    </span>
  );
}

interface StageForm {
  name: string;
  slug: string;
  description: string;
  color: string;
  notify_client: boolean;
  requires_review_before_entry: boolean;
  requires_signature_before_entry: boolean;
  requests_signature_on_entry: boolean;
  is_terminal: boolean;
  portal_action_kind: TaxPortalActionKind;
}

const EMPTY_FORM: StageForm = {
  name: '', slug: '', description: '', color: '#3b82f6', notify_client: false, requires_signature_before_entry: false,
  requires_review_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none',
};

function formFrom(stage: TaxWorkflowStage): StageForm {
  return {
    name: stage.name, slug: stage.slug, description: stage.description ?? '', color: stage.color ?? '#3b82f6',
    requires_review_before_entry: stage.requires_review_before_entry ?? false,
    notify_client: stage.notify_client, requires_signature_before_entry: stage.requires_signature_before_entry,
    requests_signature_on_entry: stage.requests_signature_on_entry, is_terminal: stage.is_terminal, portal_action_kind: stage.portal_action_kind,
  };
}

interface StageDialogProps {
  stage: TaxWorkflowStage | 'new' | null;
  nextPosition: number;
  onClose: () => void;
  onSaved: (stage: TaxWorkflowStage) => void;
}

function StageDialog({ stage, nextPosition, onClose, onSaved }: StageDialogProps): ReactElement {
  const [form, setForm] = useState<StageForm>(EMPTY_FORM);
  const [failure, setFailure] = useState<string>();
  const [nameError, setNameError] = useState<string>();
  const [busy, run] = useSingleFlight();
  const editing = stage && stage !== 'new' ? stage : null;

  useEffect(() => {
    if (!stage) return;
    setForm(stage === 'new' ? EMPTY_FORM : formFrom(stage));
    setFailure(undefined);
    setNameError(undefined);
  }, [stage]);

  const update = (changes: Partial<StageForm>) => setForm((current) => ({ ...current, ...changes }));

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!form.name.trim()) {
      setNameError('Name the stage.');
      return;
    }
    const trimmedName = form.name.trim();
    const input: TaxWorkflowStageInput = {
      name: trimmedName,
      ...(editing ? {} : { slug: stageSlugFromName(trimmedName) }),
      description: form.description.trim() || null,
      color: form.color || null,
      notify_client: form.notify_client,
      requires_review_before_entry: form.requires_review_before_entry,
      requires_signature_before_entry: form.requires_signature_before_entry,
      requests_signature_on_entry: form.requests_signature_on_entry,
      is_terminal: form.is_terminal,
      portal_action_kind: form.portal_action_kind,
    };
    void run(async () => {
      setFailure(undefined);
      try {
        onSaved(editing
          ? await taxPracticeApi.updateWorkflowStage(editing.id, input)
          : await taxPracticeApi.createWorkflowStage({ ...input, position: nextPosition }));
      } catch (error) {
        setFailure(stageProblem(error));
      }
    });
  }

  const droppingSignature = Boolean(editing?.requires_signature_before_entry && !form.requires_signature_before_entry);

  return (
    <TaxDialog
      open={stage !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title={editing ? `Edit ${editing.name}` : 'Add a stage'}
      description="Renaming a stage never changes what it enforces. Only the rules below do."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="tax-stage-form" loading={busy}>{editing ? 'Save stage' : 'Add stage'}</Button>
      </>}
    >
      <form id="tax-stage-form" noValidate onSubmit={submit} className="space-y-6">
        {failure && <Alert tone="error">{failure}</Alert>}
        <FieldGroup title="Name">
          <Input label="Stage name" autoComplete="off" value={form.name} error={nameError} onChange={(event) => { update({ name: event.target.value }); setNameError(undefined); }} />
          <div className="space-y-1.5">
            <label htmlFor="tax-stage-description" className={FIELD_LABEL}>What happens in this stage (optional)</label>
            <Textarea id="tax-stage-description" rows={2} value={form.description} onChange={(event) => update({ description: event.target.value })} />
          </div>
          <div className="flex items-center gap-3">
            <label htmlFor="tax-stage-color" className={FIELD_LABEL}>Color</label>
            <input id="tax-stage-color" type="color" className="h-11 w-16 cursor-pointer rounded-xl border border-neutral-300 bg-white p-1" value={form.color} onChange={(event) => update({ color: event.target.value })} />
          </div>
        </FieldGroup>
        <FieldGroup title="Rules this stage enforces">
          <CheckboxRow
            label="Needs a reviewer’s approval before a return can enter"
            hint="Letters can still enter this stage without approval."
            checked={form.requires_review_before_entry}
            onChange={(value) => update({ requires_review_before_entry: value })}
          />
          <CheckboxRow
            label="Needs the taxpayer’s signature before a return can enter"
            hint="Returns can’t move into this stage until their signature is marked Signed or Waived. Use it for filing and later stages."
            checked={form.requires_signature_before_entry}
            onChange={(value) => update({ requires_signature_before_entry: value })}
          />
          {droppingSignature && (
            <Alert tone="warning">Without this rule, returns could reach this stage before the taxpayer signs. Keep it on for any stage where a return is filed.</Alert>
          )}
          <CheckboxRow
            label="Asks for the taxpayer’s signature when a return enters"
            hint="Marks the signature as Requested so the client is asked to sign."
            checked={form.requests_signature_on_entry}
            onChange={(value) => update({ requests_signature_on_entry: value })}
          />
          <CheckboxRow
            label="Final stage"
            hint="A return that enters is marked finished."
            checked={form.is_terminal}
            onChange={(value) => update({ is_terminal: value })}
          />
          <CheckboxRow
            label="Email the client when their return enters"
            hint="Best for steps the client acts on or wants to hear about. Staff can skip one email when they move a return."
            checked={form.notify_client}
            onChange={(value) => update({ notify_client: value })}
          />
          <div className="sm:w-80">
            <Select label="What the client sees in their portal" value={form.portal_action_kind} onChange={(event) => update({ portal_action_kind: event.target.value as TaxPortalActionKind })}>
              {(Object.keys(PORTAL_ACTION_LABELS) as TaxPortalActionKind[]).map((value) => <option key={value} value={value}>{PORTAL_ACTION_LABELS[value]}</option>)}
            </Select>
          </div>
        </FieldGroup>
      </form>
    </TaxDialog>
  );
}

/**
 * The practice's workflow stages. Every Tax staff member can see how each
 * stage works; only Tax admins add, edit, reorder or turn stages off, and
 * staff never send a change the server would refuse.
 */
export function TaxWorkflowStages(): ReactElement {
  const isAdmin = useIsTaxAdmin();
  const [stages, setStages] = useState<TaxWorkflowStage[]>();
  const [loadFailed, setLoadFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<TaxWorkflowStage | 'new' | null>(null);
  const [problem, setProblem] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    setLoadFailed(false);
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => { if (!controller.signal.aborted) setLoadFailed(true); });
    return () => controller.abort();
  }, [attempt]);

  function act(task: () => Promise<string>): void {
    void run(async () => {
      setProblem(undefined);
      setNotice(undefined);
      try {
        setNotice(await task());
      } catch (error) {
        setProblem(stageProblem(error));
        if (errorCode(error) === 'workflow_stage_order_invalid') setAttempt((value) => value + 1);
      }
    });
  }

  function move(index: number, offset: -1 | 1): void {
    if (!stages) return;
    const next = [...stages];
    const [item] = next.splice(index, 1);
    next.splice(index + offset, 0, item);
    act(async () => {
      setStages(await taxPracticeApi.reorderWorkflowStages(next.map((stage) => stage.id)));
      return `${item.name} moved ${offset < 0 ? 'up' : 'down'}.`;
    });
  }

  function toggle(stage: TaxWorkflowStage): void {
    act(async () => {
      const saved = stage.is_active ? await taxPracticeApi.deactivateWorkflowStage(stage.id) : await taxPracticeApi.activateWorkflowStage(stage.id);
      setStages((current) => current?.map((item) => (item.id === saved.id ? saved : item)));
      return saved.is_active ? `${saved.name} is on again.` : `${saved.name} is turned off. Returns already in it stay there; no new return can enter.`;
    });
  }

  function seed(): void {
    act(async () => {
      const response = await taxPracticeApi.seedDefaultWorkflowStages();
      setStages(response.workflow_stages);
      return response.seeded_count > 0 ? `Added ${response.seeded_count} standard ${response.seeded_count === 1 ? 'stage' : 'stages'}.` : 'You already have every standard stage.';
    });
  }

  const nextPosition = Math.min(10_000, (stages?.reduce((max, stage) => Math.max(max, stage.position), -10) ?? -10) + 10);

  return (
    <div className="mx-auto max-w-5xl space-y-5">
      <Link to={TAX_RETURNS_PATH} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        <ArrowLeft aria-hidden="true" className="h-4 w-4" />Returns
      </Link>
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Workflow stages</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
            The steps every return moves through, in order. Rules like “signature needed first” are enforced whatever a stage is called.
          </p>
        </div>
        {isAdmin && stages && stages.length > 0 && (
          <div className="flex flex-col-reverse gap-2 sm:flex-row">
            <Button type="button" variant="outline" disabled={busy} onClick={seed}><Sparkles aria-hidden="true" className="mr-2 h-4 w-4" />Add missing standard stages</Button>
            <Button type="button" onClick={() => setEditing('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a stage</Button>
          </div>
        )}
      </div>

      {!isAdmin && (
        <Alert tone="info">Only Tax admins can add, change, reorder or turn off stages. Ask a Tax admin if a stage needs to change.</Alert>
      )}
      <div aria-live="polite" className="space-y-2">
        {problem && <Alert tone="error">{problem}</Alert>}
        {notice && <Alert tone="success">{notice}</Alert>}
      </div>

      {loadFailed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>The stages couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !stages ? (
        <WorkspaceLoader label="Loading stages" />
      ) : stages.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 className="text-base font-bold text-neutral-950">No stages yet</h2>
          <p className="mt-1 text-sm text-neutral-600">
            {isAdmin ? 'Start with the standard stages, from intake to complete. You can rename and reorder them after.' : 'A Tax admin needs to set up your practice’s stages.'}
          </p>
          {isAdmin && (
            <div className="mt-4 flex flex-col justify-center gap-2 sm:flex-row">
              <Button type="button" loading={busy} onClick={seed}><Sparkles aria-hidden="true" className="mr-2 h-4 w-4" />Add the standard stages</Button>
              <Button type="button" variant="outline" onClick={() => setEditing('new')}>Add my own stage</Button>
            </div>
          )}
        </div>
      ) : (
        <ol aria-label="Stages in order" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {stages.map((stage, index) => (
            <li key={stage.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-start sm:justify-between">
              <div className="flex min-w-0 gap-3">
                <span className="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-neutral-100 text-xs font-bold tabular-nums text-neutral-700">{index + 1}</span>
                <div className="min-w-0 space-y-1">
                  <p className="flex items-center gap-2 font-semibold text-neutral-950">
                    <span aria-hidden="true" className="h-3 w-3 shrink-0 rounded-full border border-neutral-300" style={{ backgroundColor: stage.color ?? '#e5e5e5' }} />
                    <span className="break-words">{stage.name}</span>
                  </p>
                  {stage.description && <p className="text-sm text-neutral-600">{stage.description}</p>}
                  <StageFlags stage={stage} />
                </div>
              </div>
              {isAdmin && (
                <div className="flex shrink-0 items-center gap-1 self-end sm:self-start">
                  <button type="button" className={iconButton} disabled={busy || index === 0} aria-label={`Move ${stage.name} up`} onClick={() => move(index, -1)}><ArrowUp aria-hidden="true" className="h-4 w-4" /></button>
                  <button type="button" className={iconButton} disabled={busy || index === stages.length - 1} aria-label={`Move ${stage.name} down`} onClick={() => move(index, 1)}><ArrowDown aria-hidden="true" className="h-4 w-4" /></button>
                  <button type="button" className={iconButton} disabled={busy} aria-label={`Edit ${stage.name}`} onClick={() => setEditing(stage)}><Pencil aria-hidden="true" className="h-4 w-4" /></button>
                  <button type="button" className={iconButton} disabled={busy} aria-label={stage.is_active ? `Turn off ${stage.name}` : `Turn on ${stage.name}`} onClick={() => toggle(stage)}>
                    {stage.is_active ? <PowerOff aria-hidden="true" className="h-4 w-4" /> : <Power aria-hidden="true" className="h-4 w-4" />}
                  </button>
                </div>
              )}
            </li>
          ))}
        </ol>
      )}

      {isAdmin && (
        <StageDialog
          stage={editing}
          nextPosition={nextPosition}
          onClose={() => setEditing(null)}
          onSaved={(saved) => {
            setStages((current) => {
              const others = current?.filter((item) => item.id !== saved.id) ?? [];
              return [...others, saved].sort((a, b) => a.position - b.position || a.id - b.id);
            });
            setNotice(editing === 'new' ? `${saved.name} was added.` : `${saved.name} was saved.`);
            setEditing(null);
          }}
        />
      )}
    </div>
  );
}

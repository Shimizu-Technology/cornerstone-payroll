import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { ClipboardCheck } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { cn } from '@/lib/utils';
import { CORE_STEP_LABELS, dueFromPaydayLabel } from '@/services/closeout-checklists';
import {
  fulfillmentStepsApi,
  type FulfillmentStepDefault,
  type FulfillmentStepDefaultUpdate,
  type FulfillmentStepDefaultsResponse,
  type FulfillmentStepKey,
} from '@/services/fulfillmentSteps';
import { CLIENT_STEPS_SWITCH, PaydayChecklistOff } from './PaydayChecklistOff';

const SOURCE_LABELS: Record<string, string> = {
  company: 'Set for this client',
  organization: 'Same as your firm',
  platform: 'Standard setting',
};

type Draft = Pick<FulfillmentStepDefault, 'enabled' | 'due_offset_days_from_payday' | 'proof_required' | 'default_assignee_id'>;

function draftOf(step: FulfillmentStepDefault): Draft {
  return {
    enabled: step.enabled,
    due_offset_days_from_payday: step.due_offset_days_from_payday,
    proof_required: step.proof_required,
    default_assignee_id: step.default_assignee_id,
  };
}

function sameDraft(a: Draft, b: Draft): boolean {
  return a.enabled === b.enabled && a.due_offset_days_from_payday === b.due_offset_days_from_payday
    && a.proof_required === b.proof_required && a.default_assignee_id === b.default_assignee_id;
}

function httpStatus(error: unknown): number | null {
  if (!error || typeof error !== 'object' || !('status' in error)) return null;
  const status = (error as { status?: unknown }).status;
  return typeof status === 'number' ? status : null;
}

function isStepDefaultsResponse(value: unknown): value is FulfillmentStepDefaultsResponse {
  if (!value || typeof value !== 'object') return false;
  const data = value as Partial<FulfillmentStepDefaultsResponse>;
  return Array.isArray(data.steps) && Array.isArray(data.eligible_assignees) && Array.isArray(data.catalog?.due_offset_range);
}

/**
 * Company defaults for the four standard steps after payroll is finished: default owner,
 * due offset from payday, whether the step applies, and whether it needs
 * proof. Changes apply to pay runs committed afterwards.
 */
export function FulfillmentStepDefaultsCard({ companyId, companyName, canEdit, firmOff = false }: {
  companyId: number;
  companyName: string;
  canEdit: boolean;
  /** The page already says the firm's checklist is off, so this card doesn't ask for a second switch. */
  firmOff?: boolean;
}): ReactElement | null {
  const [data, setData] = useState<FulfillmentStepDefaultsResponse | null>(null);
  const [drafts, setDrafts] = useState<Record<string, Draft>>({});
  const [inherit, setInherit] = useState<Set<FulfillmentStepKey>>(new Set());
  const [saving, setSaving] = useState(false);
  const [feedback, setFeedback] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);

  const apply = useCallback((response: unknown) => {
    if (!isStepDefaultsResponse(response)) {
      setData(null);
      return;
    }
    setData(response);
    setDrafts(Object.fromEntries(response.steps.map(step => [step.step_key, draftOf(step)])));
    setInherit(new Set());
  }, []);

  useEffect(() => {
    let active = true;
    fulfillmentStepsApi.defaults(companyId).then(response => { if (active) apply(response); })
      .catch(error => {
        if (!active) return;
        const status = httpStatus(error);
        if (status === 403 || status === 404) {
          setData(null);
          return;
        }
        setFeedback({ tone: 'error', message: error instanceof Error ? error.message : 'Could not load the standard steps.' });
      });
    return () => { active = false; };
  }, [apply, companyId]);

  if (!data) {
    return feedback ? <p role="alert" className="text-sm text-danger-800">{feedback.message}</p> : null;
  }

  const [minOffset, maxOffset] = data.catalog.due_offset_range;
  const offsets = Array.from({ length: maxOffset - minOffset + 1 }, (_, index) => minOffset + index);
  const editable = canEdit;
  const changes = data.steps.flatMap((step): FulfillmentStepDefaultUpdate[] => {
    if (inherit.has(step.step_key)) return [{ step_key: step.step_key, inherit: true }];
    const draft = drafts[step.step_key];
    return draft && !sameDraft(draft, draftOf(step)) ? [{ step_key: step.step_key, ...draft }] : [];
  });

  const setDraft = (key: FulfillmentStepKey, patch: Partial<Draft>): void => {
    setDrafts(current => ({ ...current, [key]: { ...current[key], ...patch } }));
    setInherit(current => { const next = new Set(current); next.delete(key); return next; });
    setFeedback(null);
  };

  const save = async (): Promise<void> => {
    setSaving(true);
    setFeedback(null);
    try {
      apply(await fulfillmentStepsApi.updateDefaults(changes, companyId));
      setFeedback({ tone: 'success', message: 'Standard steps saved. They apply to payrolls you finish from now on.' });
    } catch (error) {
      setFeedback({ tone: 'error', message: error instanceof Error ? error.message : 'Could not save the standard steps.' });
    } finally {
      setSaving(false);
    }
  };

  // Off: what the steps are, one way to turn them on, and nothing greyed out to scroll past.
  if (!data.firm_ops_enabled) {
    return (
      <Card className="min-w-0" data-testid="fulfillment-step-defaults">
        <CardHeader>
          <div className="flex items-center gap-3"><ClipboardCheck className="h-5 w-5 text-primary-700" aria-hidden="true" /><CardTitle>Standard steps</CardTitle></div>
        </CardHeader>
        <CardContent className="space-y-4">
          {firmOff
            ? <p className="text-sm leading-6 text-neutral-700">These steps are off for {companyName} too. An admin turns them on in its plan & features, called “{CLIENT_STEPS_SWITCH}”.</p>
            : <PaydayChecklistOff scope="client" companyId={companyId} companyName={companyName} />}
          <ul aria-label="Standard steps" className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
            {data.steps.filter(step => step.enabled).map(step => (
              <li key={step.step_key} className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-0.5 px-4 py-2.5 text-sm">
                <span className="font-medium text-neutral-950">{CORE_STEP_LABELS[step.step_key] ?? step.label}</span>
                <span className="text-neutral-600">{dueFromPaydayLabel(step.due_offset_days_from_payday)}</span>
              </li>
            ))}
          </ul>
        </CardContent>
      </Card>
    );
  }

  return (
    <Card className="min-w-0" data-testid="fulfillment-step-defaults">
      <CardHeader>
        <div className="flex items-center gap-3"><ClipboardCheck className="h-5 w-5 text-primary-700" aria-hidden="true" /><CardTitle>Standard steps</CardTitle></div>
        <CardDescription>
          Every payroll you finish for this client gets these. If a due date lands on a weekend or Guam holiday, it moves to a business day. These are your own target dates, not tax due dates. Changes apply to payrolls you finish after saving.
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        <fieldset className="min-w-0 space-y-3 border-0 p-0" disabled={!editable || saving} aria-label="Standard steps">
          {data.steps.map(step => {
            const draft = drafts[step.step_key] ?? draftOf(step);
            const inherited = inherit.has(step.step_key);
            const assigneeKnown = draft.default_assignee_id === null || data.eligible_assignees.some(person => person.id === draft.default_assignee_id);
            return (
              <div key={step.step_key} className="rounded-xl border border-neutral-200 p-3" data-testid={`defaults-${step.step_key}`}>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <p className="min-w-0 font-semibold text-neutral-950 [overflow-wrap:anywhere]">{CORE_STEP_LABELS[step.step_key] ?? step.label}</p>
                  <span className="text-xs text-neutral-600">{inherited ? 'Will match your firm' : SOURCE_LABELS[step.source ?? ''] ?? ''}</span>
                </div>
                {inherited ? (
                  <div className="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-lg bg-neutral-50 px-3 py-2 text-sm text-neutral-700">
                    <span>This step will match your firm again when you save.</span>
                    <Button variant="ghost" className="min-h-11 sm:min-h-11" onClick={() => setInherit(current => { const next = new Set(current); next.delete(step.step_key); return next; })}>
                      Keep this client’s own
                    </Button>
                  </div>
                ) : (
                  <>
                    <div className="mt-3 grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
                      <label className="flex min-h-11 items-center gap-2 text-sm text-neutral-800">
                        <input type="checkbox" className="h-5 w-5 accent-primary-700" checked={draft.enabled} onChange={event => setDraft(step.step_key, { enabled: event.target.checked })} />
                        Use this step
                      </label>
                      <label className="flex min-h-11 items-center gap-2 text-sm text-neutral-800">
                        <input type="checkbox" className="h-5 w-5 accent-primary-700" checked={draft.proof_required} onChange={event => setDraft(step.step_key, { proof_required: event.target.checked })} />
                        Proof required
                      </label>
                      <label className="text-sm font-medium text-neutral-800">
                        Due
                        <Select className="min-h-11" value={String(draft.due_offset_days_from_payday)}
                          onChange={event => setDraft(step.step_key, { due_offset_days_from_payday: Number(event.target.value) })}>
                          {offsets.map(days => <option key={days} value={days}>{dueFromPaydayLabel(days)}</option>)}
                        </Select>
                      </label>
                      <label className="text-sm font-medium text-neutral-800">
                        Who does it
                        <Select className="min-h-11" value={draft.default_assignee_id === null ? '' : String(draft.default_assignee_id)}
                          onChange={event => setDraft(step.step_key, { default_assignee_id: event.target.value ? Number(event.target.value) : null })}>
                          <option value="">Unassigned</option>
                          {!assigneeKnown && step.default_assignee && (
                            <option value={step.default_assignee.id}>{step.default_assignee.name ?? 'Former staff member'} (no longer eligible)</option>
                          )}
                          {data.eligible_assignees.map(person => <option key={person.id} value={person.id}>{person.name}</option>)}
                        </Select>
                      </label>
                    </div>
                    {step.source === 'company' && (
                      <Button variant="ghost" className="mt-1 min-h-11 sm:min-h-11" onClick={() => setInherit(current => new Set(current).add(step.step_key))}>
                        Match your firm again
                      </Button>
                    )}
                  </>
                )}
              </div>
            );
          })}
        </fieldset>
        <div className="flex flex-wrap items-center gap-3">
          <Button className="min-h-11 sm:min-h-11" disabled={!editable || saving || changes.length === 0} onClick={() => void save()}>Save standard steps</Button>
          {/* Reserved status height so feedback never moves the button (UI-07). */}
          <p role="status" aria-live="polite" className={cn('min-h-6 flex-1 text-sm', feedback?.tone === 'error' ? 'text-danger-800' : 'text-success-800')}>
            {feedback?.message ?? ''}
          </p>
        </div>
      </CardContent>
    </Card>
  );
}

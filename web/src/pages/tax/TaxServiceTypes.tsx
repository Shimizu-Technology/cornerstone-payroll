import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Pencil, Plus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { CheckboxRow, TaxDialog } from '@/components/tax/TaxFormParts';
import { validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxServiceType } from '@/services/tax-practice';

const COLORS = ['#2563eb', '#0f766e', '#7c3aed', '#c2410c', '#be123c', '#475569'];

interface Form { name: string; description: string; color: string; is_active: boolean }

/** The practice's service catalog. Services are retired, never deleted, so client history stays readable. */
export function TaxServiceTypes(): ReactElement {
  const [types, setTypes] = useState<TaxServiceType[]>();
  const [loadFailed, setLoadFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<TaxServiceType | 'new' | null>(null);
  const [form, setForm] = useState<Form>({ name: '', description: '', color: COLORS[0], is_active: true });
  const [failure, setFailure] = useState<string>();
  const [busy, setBusy] = useState(false);
  const running = useRef(false);

  useEffect(() => {
    const controller = new AbortController();
    setLoadFailed(false);
    taxPracticeApi.listServiceTypes(controller.signal)
      .then(setTypes)
      .catch(() => { if (!controller.signal.aborted) setLoadFailed(true); });
    return () => controller.abort();
  }, [attempt]);

  function open(type: TaxServiceType | 'new'): void {
    setFailure(undefined);
    setForm(type === 'new'
      ? { name: '', description: '', color: COLORS[(types?.length ?? 0) % COLORS.length], is_active: true }
      : { name: type.name, description: type.description ?? '', color: type.color ?? COLORS[0], is_active: type.is_active });
    setEditing(type);
  }

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    if (running.current) return;
    if (!form.name.trim()) {
      setFailure('Enter a name for the service.');
      return;
    }
    running.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      const input = { name: form.name.trim(), description: form.description.trim() || null, color: form.color, is_active: form.is_active };
      const saved = editing === 'new' || !editing
        ? await taxPracticeApi.createServiceType(input)
        : await taxPracticeApi.updateServiceType(editing.id, input);
      setTypes((current) => [...(current ?? []).filter((type) => type.id !== saved.id), saved]);
      setEditing(null);
    } catch (error) {
      setFailure(`${validationMessage(error, 'The service couldn’t be saved.')} Nothing was saved.`);
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  return (
    <div className="mx-auto max-w-4xl space-y-5">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Service types</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">The services your practice offers, such as bookkeeping or tax preparation. Assign them on each client’s Services tab.</p>
        </div>
        <Button type="button" onClick={() => open('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add service</Button>
      </div>

      {loadFailed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Service types couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !types ? <WorkspaceLoader label="Loading service types" minHeightClassName="min-h-40" /> : types.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 className="text-base font-bold text-neutral-950">No services yet</h2>
          <p className="mt-1 text-sm text-neutral-600">Add the services your practice offers, then assign them to clients.</p>
        </div>
      ) : (
        <ul className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {types.map((type) => (
            <li key={type.id} className="flex items-start justify-between gap-3 px-4 py-3">
              <div className="min-w-0">
                <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                  <span aria-hidden="true" className="h-3 w-3 shrink-0 rounded-full" style={{ backgroundColor: type.color ?? '#64748b' }} />
                  <span className="break-words">{type.name}</span>
                  {!type.is_active && <Badge>Retired</Badge>}
                </p>
                {type.description && <p className="mt-0.5 break-words text-sm text-neutral-600">{type.description}</p>}
              </div>
              <Button type="button" variant="ghost" aria-label={`Edit ${type.name}`} onClick={() => open(type)}>
                <Pencil aria-hidden="true" className="h-4 w-4" />
              </Button>
            </li>
          ))}
        </ul>
      )}

      <TaxDialog
        open={editing !== null}
        onOpenChange={(next) => { if (!next) setEditing(null); }}
        busy={busy}
        title={editing === 'new' ? 'Add a service' : 'Edit service'}
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setEditing(null)} disabled={busy}>Cancel</Button>
          <Button type="submit" form="tax-service-form" loading={busy}>Save service</Button>
        </>}
      >
        <form id="tax-service-form" noValidate className="space-y-4" onSubmit={(event) => { void submit(event); }}>
          {failure && <Alert tone="error">{failure}</Alert>}
          <Input label="Name" value={form.name} onChange={(event) => setForm({ ...form, name: event.target.value })} />
          <div className="space-y-1.5">
            <label htmlFor="tax-service-description" className={FIELD_LABEL}>Description (optional)</label>
            <Textarea id="tax-service-description" rows={2} value={form.description} onChange={(event) => setForm({ ...form, description: event.target.value })} />
          </div>
          <fieldset>
            <legend className={FIELD_LABEL}>Color</legend>
            <div className="mt-1.5 flex flex-wrap gap-2">
              {COLORS.map((color, index) => (
                <button
                  key={color}
                  type="button"
                  aria-label={`Color ${index + 1}`}
                  aria-pressed={form.color === color}
                  onClick={() => setForm({ ...form, color })}
                  className={`h-11 w-11 rounded-full border-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${form.color === color ? 'border-neutral-950' : 'border-white'}`}
                  style={{ backgroundColor: color }}
                />
              ))}
            </div>
          </fieldset>
          {editing !== 'new' && (
            <CheckboxRow label="Offered" hint="Turn this off to retire the service. Clients who have it keep it." checked={form.is_active} onChange={(value) => setForm({ ...form, is_active: value })} />
          )}
        </form>
      </TaxDialog>
    </div>
  );
}

import { useEffect, useState, type FormEvent } from 'react';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import api, { ApiError } from '@/services/api';

interface Options {
  can_manage_offboarding: boolean;
  property_items: string[];
  support_order_owner: 'client' | 'cornerstone';
}

function optionsForm(options?: Options) {
  if (!options?.can_manage_offboarding) return undefined;

  return { items: options.property_items.join('\n'), owner: options.support_order_owner };
}

export default function HrOffboardingOptions({ companyId }: { companyId: number }) {
  const [form, setForm] = useState<ReturnType<typeof optionsForm>>();
  const [loadError, setLoadError] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [saving, setSaving] = useState(false);
  const [message, setMessage] = useState<{ text: string; error: boolean }>();

  const path = `/admin/companies/${companyId}/hr_offboarding_options`;

  useEffect(() => {
    const controller = new AbortController();
    void api.get<Options | undefined>(path, undefined, { companyId, signal: controller.signal })
      .then(data => { if (!controller.signal.aborted) setForm(optionsForm(data)); })
      .catch((error: unknown) => {
        if (controller.signal.aborted || (error instanceof ApiError && [403, 404].includes(error.status))) return;

        setLoadError(true);
      });
    return () => controller.abort();
  }, [path, companyId, attempt]);

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!form) return;
    setMessage(undefined);
    setSaving(true);
    try {
      const options = await api.patch<Options>(path, {
        property_items: form.items.split('\n'),
        support_order_owner: form.owner,
      }, { companyId });
      setForm(optionsForm(options));
      setMessage({ text: 'Offboarding settings saved.', error: false });
    } catch (error) {
      setMessage({ text: error instanceof Error ? error.message : 'Settings could not be saved.', error: true });
    } finally {
      setSaving(false);
    }
  }

  if (loadError) return <Alert tone="error">
    <span role="alert">Offboarding settings could not be loaded.</span>
    <Button type="button" variant="outline" className="ml-2" onClick={() => { setLoadError(false); setAttempt(value => value + 1); }}>Retry</Button>
  </Alert>;
  if (!form) return null;

  return <Card>
    <CardHeader>
      <CardTitle>Offboarding settings</CardTitle>
      <p className="text-sm text-neutral-600">Changes apply to newly created checklists.</p>
    </CardHeader>
    <CardContent>
      <form onSubmit={event => void save(event)} aria-label="Offboarding settings">
        <fieldset disabled={saving} className="space-y-4">
          <label className="block text-sm font-medium">Company property to collect
            <span className="block font-normal text-neutral-600">Enter one item per line, up to 20 items.</span>
            <textarea name="items" rows={4} value={form.items} onChange={event => setForm({ ...form, items: event.target.value })} maxLength={2420}
              className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base" />
          </label>
          <label className="block text-sm font-medium">Support order or garnishment notice owner
            <select name="owner" value={form.owner} onChange={event => setForm({ ...form, owner: event.target.value as Options['support_order_owner'] })}
              className="mt-1 block min-h-11 max-w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
              <option value="client">Client</option>
              <option value="cornerstone">Cornerstone</option>
            </select>
          </label>
          {message && <ActionFeedback tone={message.error ? 'error' : 'success'} message={message.text} />}
          <Button type="submit">{saving ? 'Saving…' : 'Save offboarding settings'}</Button>
        </fieldset>
      </form>
    </CardContent>
  </Card>;
}

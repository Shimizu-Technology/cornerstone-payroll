import { useEffect, useState, type FormEvent } from 'react';
import { useFeedback, ActionFeedback } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  policiesApi,
  type EmployeePoliciesResponse,
  type EmployeePolicyItem,
} from '@/services/hr-policies-credentials';

const inGuam = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', dateStyle: 'medium' });

interface Props {
  companyId: number;
  employeeId: number;
  audience: 'staff' | 'client';
  onChanged?: () => void;
}

export function EmployeePoliciesCard({ companyId, employeeId, audience, onChanged }: Props) {
  const [data, setData] = useState<EmployeePoliciesResponse>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    void policiesApi.employeeList(audience, companyId, employeeId, controller.signal)
      .then(result => {
        if (!controller.signal.aborted) setData(Array.isArray(result?.policies) ? result : undefined);
      })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (problem instanceof ApiError && (problem.status === 403 || problem.status === 404)) {
          setData(undefined);
        } else {
          setError('Policies could not be loaded.');
        }
      });
    return () => controller.abort();
  }, [audience, companyId, employeeId, attempt]);

  function reload() {
    setError('');
    setAttempt(value => value + 1);
    onChanged?.();
  }

  if (error) {
    return (
      <Alert tone="error">
        <span role="alert">{error}</span>
        <Button type="button" variant="outline" className="ml-2" onClick={reload}>Retry</Button>
      </Alert>
    );
  }

  if (!data || (!data.active && !data.policies.length)) return null;
  if (!data.policies.length) return null;

  return (
    <Card>
      <CardHeader>
        <CardTitle>Policies &amp; paper acknowledgments</CardTitle>
        <p className="text-sm text-neutral-600">
          Employer keeps signed paper copies. No electronic signatures or file uploads in this workflow.
        </p>
      </CardHeader>
      <CardContent className="space-y-3">
        {data.turned_off_at && (
          <Alert tone="info">Policies turned off on {inGuam.format(new Date(data.turned_off_at))}.</Alert>
        )}
        <ul className="divide-y divide-neutral-200">
          {data.policies.map(policy => (
            <PolicyRow
              key={policy.id}
              policy={policy}
              audience={audience}
              companyId={companyId}
              employeeId={employeeId}
              guamToday={data.guam_today}
              onSaved={reload}
            />
          ))}
        </ul>
      </CardContent>
    </Card>
  );
}

function PolicyRow({ policy, audience, companyId, employeeId, guamToday, onSaved }: {
  policy: EmployeePolicyItem;
  audience: 'staff' | 'client';
  companyId: number;
  employeeId: number;
  guamToday: string;
  onSaved: () => void;
}) {
  const [recording, setRecording] = useState(false);
  const { notify } = useFeedback();
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const ownerLabel = policy.owner_party === 'cornerstone'
    ? 'Cornerstone'
    : audience === 'staff' ? 'Client' : 'You';

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!policy.latest_version) return;
    const form = new FormData(event.currentTarget);
    setSaving(true);
    setError('');
    try {
      await policiesApi.recordAcknowledgment(audience, companyId, employeeId, {
        company_policy_version_id: policy.latest_version.id,
        acknowledged_on: String(form.get('acknowledged_on') ?? '').trim(),
        paper_location: String(form.get('paper_location') ?? '').trim(),
        note: String(form.get('note') ?? '').trim() || undefined,
      });
      setRecording(false);
      notify({ tone: 'success', message: 'Policy acknowledgment recorded.' });
      onSaved();
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'The acknowledgment could not be saved.');
    } finally {
      setSaving(false);
    }
  }

  const ack = policy.current_acknowledgment;

  return (
    <li className="min-w-0 space-y-2 py-3">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0 space-y-1 break-words">
          <div className="flex flex-wrap items-center gap-2">
            <h3 className="font-medium text-neutral-950">{policy.title}</h3>
            {policy.latest_version && (
              <Badge variant="outline">{policy.latest_version.version_label}</Badge>
            )}
            <Badge variant={ack ? 'success' : 'warning'}>
              {ack ? 'Acknowledged' : 'Pending paper sign-off'}
            </Badge>
            {policy.status === 'archived' && <Badge variant="outline">Archived</Badge>}
          </div>
          <p className="text-sm text-neutral-700">
            {ownerLabel}
            {policy.latest_version && ` · Effective ${formatDate(policy.latest_version.effective_on)}`}
          </p>
          {ack ? (
            <p className="text-sm text-neutral-700">
              Signed on paper {formatDate(ack.acknowledged_on)}
              {!policy.status_only && ack.paper_location && ` · Kept at: ${ack.paper_location}`}
              {!policy.status_only && ack.recorded_by_name && ` · Recorded by ${ack.recorded_by_name}`}
            </p>
          ) : (
            !policy.status_only && policy.latest_version?.master_copy_location && (
              <p className="text-sm text-neutral-600">
                Master copy: {policy.latest_version.master_copy_location}
              </p>
            )
          )}
          {!policy.status_only && ack?.note && (
            <p className="whitespace-pre-line text-sm text-neutral-600">{ack.note}</p>
          )}
          {policy.acknowledgments.length > 1 && (
            <details className="text-sm text-neutral-600">
              <summary className="min-h-9 cursor-pointer py-1 font-medium">
                Prior acknowledgments ({policy.acknowledgments.length})
              </summary>
              <ul className="space-y-1 pl-4">
                {policy.acknowledgments.map(item => (
                  <li key={item.id}>
                    {item.version_label} · Signed {formatDate(item.acknowledged_on)}
                    {!policy.status_only && item.paper_location && ` · ${item.paper_location}`}
                  </li>
                ))}
              </ul>
            </details>
          )}
        </div>
        {policy.writable && !recording && (
          <Button
            type="button"
            variant="outline"
            className="min-h-11"
            aria-label={`Record paper sign-off for ${policy.title}`}
            onClick={() => setRecording(true)}
          >
            Record paper sign-off
          </Button>
        )}
      </div>

      {policy.writable && recording && policy.latest_version && (
        <form
          onSubmit={event => void submit(event)}
          className="space-y-3 rounded-lg border border-neutral-200 p-3"
          aria-label={`Paper sign-off for ${policy.title}`}
        >
          <fieldset disabled={saving} className="space-y-3">
            <Input
              type="date"
              name="acknowledged_on"
              label="Date signed on paper"
              defaultValue={guamToday}
              max={guamToday}
              required
            />
            <Input
              name="paper_location"
              label="Where the signed paper is kept"
              placeholder="e.g., Manager office HR binder, tab B"
              required
              maxLength={500}
            />
            <label className="block text-sm font-medium">
              Note (optional)
              <textarea
                name="note"
                rows={2}
                maxLength={1000}
                className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
              />
            </label>
            {error && <ActionFeedback tone="error" message={error} />}
            <div className="flex flex-wrap gap-2">
              <Button type="submit" className="min-h-11">
                {saving ? 'Saving…' : 'Save paper acknowledgment'}
              </Button>
              <Button
                type="button"
                variant="outline"
                className="min-h-11"
                onClick={() => { setRecording(false); setError(''); }}
              >
                Cancel
              </Button>
            </div>
          </fieldset>
        </form>
      )}
    </li>
  );
}

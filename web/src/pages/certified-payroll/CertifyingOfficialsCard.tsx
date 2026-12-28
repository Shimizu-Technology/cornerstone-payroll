import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import {
  certifiedPayrollApi,
  type CertifyingOfficialRecord,
  type CertifyingOfficialsResponse,
} from '@/services/certified-payroll';

function problemText(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

/**
 * The people who may sign the company's weekly certified payrolls (CP-1.7).
 * Each needs two-step sign-in turned on; the name, title, phone and email
 * print on the Statement of Compliance.
 */
export function CertifyingOfficialsCard({ companyId, canManage: mayManage }: { companyId: number; canManage: boolean }): ReactElement {
  // Sign in as or View As: no one is named or removed as a signer (the server refuses it).
  const supportSession = useSupportSession();
  const canManage = mayManage && !supportSession;
  const { notify } = useFeedback();
  const [data, setData] = useState<CertifyingOfficialsResponse | undefined>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [adding, setAdding] = useState(false);
  const [busyId, setBusyId] = useState<number | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    certifiedPayrollApi.listCertifyingOfficials(companyId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => { if (!controller.signal.aborted) setError(problemText(problem, 'Certifying officials could not be loaded.')); });
    return () => controller.abort();
  }, [companyId, attempt]);

  async function revoke(official: CertifyingOfficialRecord): Promise<void> {
    if (busyId !== null) return;
    setBusyId(official.id);
    setError('');
    try {
      await certifiedPayrollApi.revokeCertifyingOfficial(companyId, official.id);
      notify({ tone: 'success', message: `${official.name} can no longer sign certified payrolls.` });
      setAttempt((value) => value + 1);
    } catch (problem) {
      setError(problemText(problem, 'That change could not be saved.'));
    } finally {
      setBusyId(null);
    }
  }

  const active = data?.officials.filter((official) => official.active) ?? [];
  const past = data?.officials.filter((official) => !official.active) ?? [];
  return (
    <Card>
      <CardHeader>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <CardTitle>Certifying officials</CardTitle>
          {canManage && data && !adding && data.candidates.length > 0 && (
            <Button type="button" variant="secondary" className="min-h-11" onClick={() => setAdding(true)}>Name an official</Button>
          )}
        </div>
      </CardHeader>
      <CardContent className="space-y-4">
        <p className="text-sm text-neutral-600">
          The people who sign each weekly report's Statement of Compliance. Each must have two-step sign-in turned on.
          Their name, title, phone and email print on the signed form.
        </p>
        {mayManage && supportSession && <SupportSessionNote />}
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading certifying officials…</p>}
        {adding && data && (
          <OfficialForm companyId={companyId} candidates={data.candidates}
            onCancel={() => setAdding(false)}
            onSaved={(official) => {
              setAdding(false);
              notify({ tone: 'success', message: `${official.name} can now sign certified payrolls.` });
              setAttempt((value) => value + 1);
            }} />
        )}
        {data && active.length === 0 && !adding && (
          <p className="text-sm text-neutral-700">No certifying official yet, so reports can't be signed.</p>
        )}
        {active.length > 0 && (
          <ul className="divide-y divide-neutral-200">
            {active.map((official) => (
              <li key={official.id} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0 text-sm [overflow-wrap:anywhere]">
                  <p className="font-medium text-neutral-950">
                    {official.name}, {official.title} {official.is_you && <Badge variant="outline">You</Badge>}
                  </p>
                  <p className="text-neutral-600">{official.phone} · {official.email}</p>
                </div>
                {canManage && (
                  <Button type="button" variant="secondary" className="min-h-11" loading={busyId === official.id}
                    onClick={() => { void revoke(official); }}>
                    Remove
                  </Button>
                )}
              </li>
            ))}
          </ul>
        )}
        {past.length > 0 && (
          <details className="text-sm">
            <summary className="min-h-11 cursor-pointer py-2 text-neutral-700">Past officials ({past.length})</summary>
            <ul className="space-y-1 text-neutral-600">
              {past.map((official) => (
                <li key={official.id} className="[overflow-wrap:anywhere]">
                  {official.name}, {official.title}
                  {official.revoked_at ? ` · removed ${new Date(official.revoked_at).toLocaleDateString('en-US')}` : ''}
                </li>
              ))}
            </ul>
          </details>
        )}
      </CardContent>
    </Card>
  );
}

function OfficialForm({ companyId, candidates, onCancel, onSaved }: {
  companyId: number;
  candidates: { id: number; name: string }[];
  onCancel: () => void;
  onSaved: (official: CertifyingOfficialRecord) => void;
}): ReactElement {
  const [userId, setUserId] = useState('');
  const [title, setTitle] = useState('');
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (busy) return;
    if (!userId || !title.trim() || !phone.trim() || !email.trim()) { setError('Choose a person and fill in the title, phone and email.'); return; }
    setBusy(true);
    setError('');
    try {
      const { official } = await certifiedPayrollApi.designateCertifyingOfficial(companyId, {
        user_id: Number(userId), title: title.trim(), phone: phone.trim(), email: email.trim(),
      });
      onSaved(official);
    } catch (problem) {
      setError(problemText(problem, 'The official could not be saved.'));
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4" onSubmit={(event) => { void submit(event); }} noValidate>
      <Select label="Person" value={userId} onChange={(event) => setUserId(event.target.value)}>
        <option value="">Choose someone who runs payroll</option>
        {candidates.map((candidate) => <option key={candidate.id} value={candidate.id}>{candidate.name}</option>)}
      </Select>
      <div className="grid gap-3 sm:grid-cols-3">
        <Input label="Title" value={title} maxLength={120} onChange={(event) => setTitle(event.target.value)} />
        <Input label="Phone" type="tel" value={phone} maxLength={40} autoComplete="off" onChange={(event) => setPhone(event.target.value)} />
        <Input label="Email" type="email" value={email} maxLength={255} autoComplete="off" onChange={(event) => setEmail(event.target.value)} />
      </div>
      {error && <Alert tone="error">{error}</Alert>}
      <div className="flex flex-col gap-2 sm:flex-row">
        <Button type="submit" className="min-h-11" loading={busy} loadingLabel="Saving…">Save official</Button>
        <Button type="button" variant="secondary" className="min-h-11" disabled={busy} onClick={onCancel}>Cancel</Button>
      </div>
    </form>
  );
}

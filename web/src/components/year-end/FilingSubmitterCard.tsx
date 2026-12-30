import { useEffect, useRef, useState } from 'react';
import { filingSubmitterApi } from '@/services/api';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

const fields: Record<string, string> = {
  ein: 'Submitter EIN',
  name: 'Practice name',
  address_line1: 'Street address',
  address_line2: 'Suite or unit (optional)',
  city: 'City',
  state: 'State / territory',
  zip: 'ZIP',
  contact_name: 'Contact name',
  contact_phone: 'Contact phone',
  contact_email: 'Contact email',
  tcc: 'Transmitter control code (TCC, 5 characters, optional)',
  bso_user_id: 'BSO User ID (8 characters)',
};
export function FilingSubmitterCard({ initiallyOpen = false }: { initiallyOpen?: boolean }) {
  // The firm's own name: another firm's staff see this card too.
  const firm = useFirmName();
  const firmRef = useRef(firm);
  firmRef.current = firm;
  const [attempt, setAttempt] = useState(0);
  const [exists, setExists] = useState(true);
  const [restricted, setRestricted] = useState(false);
  const [loadFailed, setLoadFailed] = useState(false);
  const [profile, setProfile] = useState<Record<string, string | null>>({});
  const [missing, setMissing] = useState<string[]>([]);
  const [loading, setLoading] = useState(true);
  const [problems, setProblems] = useState<string[]>([]);
  const [canEdit, setCanEdit] = useState(false);
  const [containedCompany, setContainedCompany] = useState(false);
  const [canManageOrganization, setCanManageOrganization] = useState(false);
  const [open, setOpen] = useState(initiallyOpen);
  const [hasTransmitterCode, setHasTransmitterCode] = useState(false);
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);
  const [saved, setSaved] = useState(false);
  useEffect(() => {
    let active = true;
    setLoading(true);
    setError('');
    setLoadFailed(false);
    setRestricted(false);
    void filingSubmitterApi
      .get()
      .then((r) => {
        if (active) {
          setLoading(false);
          setExists(r.exists !== false);
          setProblems(r.problems ?? []);
          setProfile(r.profile);
          setHasTransmitterCode(Boolean(r.profile.tcc?.trim()));
          setMissing(r.missing_fields);
          setCanEdit(r.can_edit);
          setContainedCompany(Boolean(r.contained_company));
          setCanManageOrganization(Boolean(r.can_manage_organization));
        }
      })
      .catch((failure: unknown) => {
        if (active) {
          setLoading(false);
          if (failure && typeof failure === 'object' && 'status' in failure && failure.status === 403) {
            setRestricted(true);
          } else {
            setLoadFailed(true);
            setError(`Could not load ${firmRef.current}’s e-file details.`);
          }
        }
      });
    return () => {
      active = false;
    };
  }, [attempt]);
  async function save() {
    if (savingRef.current) return;
    savingRef.current = true;
    setSaving(true);
    setError('');
    setSaved(false);
    try {
      await filingSubmitterApi.update(profile);
      const r = await filingSubmitterApi.get();
      setExists(r.exists !== false);
      setMissing(r.missing_fields);
      setProblems(r.problems ?? []);
      setHasTransmitterCode(Boolean(r.profile.tcc?.trim()));
      setSaved(true);
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Could not save.');
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }
  return (
    <section
      id="filing-submitter"
      className="scroll-mt-24 space-y-3 rounded-xl border border-neutral-200 bg-white p-4"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <p className="text-sm">
          {sentenceStart(firm)}'s e-file details
        </p>
        <Button aria-expanded={open && !loading && !restricted && !loadFailed} disabled={saving || loading || restricted || loadFailed} variant="outline" onClick={() => setOpen(!open)}>
          {open ? 'Close e-file details' : 'Your firm’s e-file details'}
        </Button>
      </div>
      <p className="text-sm text-neutral-600">Used in every client's W-2 and 1099 e-files. The BSO User ID is your SSA login ID, not a password.</p>
      {!loading && !restricted && !loadFailed && !hasTransmitterCode && <p className="text-sm text-neutral-600">Missing: transmitter control code (TCC) from Guam DRT. Add it to download final 1099 e-files. A client’s Print and file step can still offer a draft.</p>}
      {loading && <p role="status">Loading e-file details…</p>}
      {!loading && restricted && <p className="text-sm text-neutral-600">Ask an admin to complete {firm}'s e-file details.</p>}
      {!loading && !restricted && !loadFailed && !exists && <p className="text-sm text-neutral-600">Not set up yet — add {firm}'s e-file details</p>}
      {!loading && !restricted && !loadFailed && exists && hasTransmitterCode && missing.length === 0 && problems.length === 0 && <p className="text-sm text-neutral-600">E-file details complete.</p>}
      {!loading && !restricted && !loadFailed && exists && (missing.length > 0 || problems.length > 0) && <ul className="list-disc pl-5 text-sm">
        {missing.map((key) => <li key={key}>Add {fields[key] ?? key}.</li>)}
        {problems.filter((problem) => !problem.startsWith('Add ')).map((problem) => <li key={problem}>{problem}</li>)}
      </ul>}
      {open && !loading && !restricted && !loadFailed && (
        <form
          className="space-y-3"
          onChange={() => { setSaved(false); setError(''); }}
          onSubmit={(e) => {
            e.preventDefault();
            void save();
          }}
        >
          <div className="grid gap-3 sm:grid-cols-2">
            {Object.entries(fields).map(([key, label]) => (
              key === 'tcc' && !canEdit ? <p key={key} className="text-sm">{label}: {profile[key]?.trim() || 'Not set'}.</p> : <Input
                key={key}
                label={label}
                value={profile[key] ?? ''}
                disabled={saving || !canEdit}
                onChange={(e) =>
                  setProfile({ ...profile, [key]: e.target.value })
                }
              />
            ))}
          </div>
          {canEdit ? (
            <Button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save submitter profile'}</Button>
          ) : (
            <p className="text-sm text-neutral-700">
              {containedCompany && canManageOrganization
                ? `Switch to a live client company to edit ${firm}'s organization-wide e-file details.`
                : 'An organization admin can edit this profile.'}
            </p>
          )}
          {saved && <p role="status">Submitter profile saved.</p>}
        </form>
      )}
      {loadFailed && <Button variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>}
      {error && (
        <p role="alert" className="text-danger-700">
          {error}
        </p>
      )}
    </section>
  );
}

import { useEffect, useRef, useState } from 'react';
import { filingSubmitterApi } from '@/services/api';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

const fields: Record<string, string> = {
  ein: 'Your firm’s EIN',
  name: 'Your firm’s name',
  address_line1: 'Street address',
  address_line2: 'Suite or unit (optional)',
  city: 'City',
  state: 'State / territory',
  zip: 'ZIP',
  contact_name: 'Contact name',
  contact_phone: 'Contact phone',
  contact_email: 'Contact email',
  bso_user_id: 'Social Security login ID (BSO User ID)',
  tcc: 'Guam e-file code (TCC)',
};
const placeholders: Record<string, string> = { ein: 'XX-XXXXXXX', state: 'GU', zip: '96910' };
const hints: Record<string, string> = {
  bso_user_id: '8 characters. The ID your firm signs in to Social Security’s Business Services Online with, not the password.',
  tcc: '5 characters, from Guam DRT. Needed for final 1099 e-files. You can add it later.',
};
const groups: Array<{ title: string; keys: string[] }> = [
  { title: 'Your firm', keys: ['ein', 'name', 'address_line1', 'address_line2', 'city', 'state', 'zip'] },
  { title: 'Who the agencies can call', keys: ['contact_name', 'contact_phone', 'contact_email'] },
  { title: 'Codes for sending files', keys: ['bso_user_id', 'tcc'] },
];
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
        <h2 className="font-display text-base font-bold text-neutral-950">
          {sentenceStart(firm)}&rsquo;s e-file details
        </h2>
        <Button aria-expanded={open && !loading && !restricted && !loadFailed} disabled={saving || loading || restricted || loadFailed} variant="outline" onClick={() => setOpen(!open)}>
          {open ? 'Close e-file details' : canEdit && (!exists || missing.length > 0 || !hasTransmitterCode) ? 'Add e-file details' : 'See e-file details'}
        </Button>
      </div>
      <p className="text-sm text-neutral-600">Used in every client's W-2 and 1099 e-files. Add them once for the whole firm.</p>
      {!open && !loading && !restricted && !loadFailed && exists && !hasTransmitterCode && <p className="text-sm text-neutral-600">Still needed for final 1099 e-files: the Guam e-file code (TCC) from Guam DRT. A client’s Print and file step can still offer a draft.</p>}
      {loading && <p role="status">Loading e-file details…</p>}
      {!loading && restricted && <p className="text-sm text-neutral-600">Ask an admin to complete {firm}'s e-file details.</p>}
      {!open && !loading && !restricted && !loadFailed && !exists && <p className="text-sm text-neutral-600">Not set up yet. Add {firm}'s e-file details</p>}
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
          {groups.map((group) => (
            <fieldset key={group.title} className="space-y-3 border-t border-neutral-200 pt-3">
              <legend className="float-left mb-3 w-full text-sm font-semibold text-neutral-950">{group.title}</legend>
              <div className="clear-both grid gap-3 sm:grid-cols-2">
                {group.keys.map((key) => (
                  key === 'tcc' && !canEdit ? <p key={key} className="text-sm">{fields[key]}: {profile[key]?.trim() || 'Not set'}.</p> : <Input
                      key={key}
                      label={fields[key]}
                      value={profile[key] ?? ''}
                      placeholder={canEdit ? placeholders[key] : undefined}
                      disabled={saving || !canEdit}
                      helperText={hints[key]}
                      onChange={(e) =>
                        setProfile({ ...profile, [key]: e.target.value })
                      }
                    />
                ))}
              </div>
            </fieldset>
          ))}
          {canEdit ? (
            <Button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save e-file details'}</Button>
          ) : (
            <p className="text-sm text-neutral-700">
              {containedCompany && canManageOrganization
                ? `Switch to a live client company to edit ${firm}'s organization-wide e-file details.`
                : 'Someone with the Admin role at your firm can change these.'}
            </p>
          )}
          {saved && <p role="status">E-file details saved.</p>}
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

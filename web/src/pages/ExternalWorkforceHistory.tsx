import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { CheckCircle2, FileSearch, ShieldAlert, ShieldCheck } from 'lucide-react';
import {
  externalWorkforceHistoryApi,
  type LoginLinkStatus,
  type MappingDisposition,
  type MappingFilter,
  type OperatorDisposition,
  type SnapshotStatus,
  type WorkforceEmployee,
  type WorkforceHistoryIndex,
  type WorkforceMapping,
  type WorkforceMappingPage,
  type WorkforceOriginalRecord,
  type WorkforceRecordPage,
} from '@/services/external-workforce-history';

const SNAPSHOT_STATUS: Record<SnapshotStatus, string> = {
  in_progress: 'Import in progress',
  completed: 'Imported',
  failed: 'Import stopped',
  verified: 'Checksums verified',
};

const DISPOSITION_LABEL: Record<MappingDisposition, string> = {
  proposed: 'Suggested match',
  matched: 'Matched',
  ambiguous: 'More than one possible employee',
  unmatched: 'No matching employee',
  former_worker_archive_only: 'Former worker, history only',
  deferred_for_resolution: 'Set aside to resolve',
};

const LOGIN_LABEL: Record<LoginLinkStatus, string> = {
  unverified: 'Sign-in not checked',
  verified: 'Sign-in checked',
  not_applicable_former: 'No sign-in needed (former worker)',
  mismatch_flagged: 'Sign-in problem flagged',
};

const FILTERS: Array<{ value: MappingFilter; label: string }> = [
  { value: 'all', label: 'All workers' },
  { value: 'current', label: 'Current' },
  { value: 'former', label: 'Former' },
  { value: 'proposed', label: 'Suggested' },
  { value: 'ambiguous', label: 'More than one match' },
  { value: 'unmatched', label: 'No match' },
  { value: 'matched', label: 'Matched' },
  { value: 'former_worker_archive_only', label: 'History only' },
  { value: 'deferred_for_resolution', label: 'Set aside' },
  { value: 'login_unverified', label: 'Sign-in not checked' },
  { value: 'login_mismatch_flagged', label: 'Sign-in problem' },
];

const DECISIONS: Array<{ value: OperatorDisposition; label: string }> = [
  { value: 'matched', label: 'Same person as a Payroll employee' },
  { value: 'unmatched', label: 'No Payroll employee' },
  { value: 'former_worker_archive_only', label: 'Former worker, keep history only' },
  { value: 'deferred_for_resolution', label: 'Set aside to resolve later' },
];

function errorMessage(err: unknown, fallback: string) {
  return err instanceof Error && err.message ? err.message : fallback;
}

function shortSha(sha: string) {
  return `${sha.slice(0, 12)}…`;
}

function formatTime(value: string | null) {
  return value ? new Date(value).toLocaleString() : '—';
}

export default function ExternalWorkforceHistory() {
  const [index, setIndex] = useState<WorkforceHistoryIndex | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);
  // Feedback is a fixed toast so it never moves the control that was tapped (UI-07).
  const [toast, setToast] = useState<{ tone: 'ok' | 'error'; text: string } | null>(null);

  const [selectedSnapshotId, setSelectedSnapshotId] = useState<number | null>(null);
  const [recordType, setRecordType] = useState('');
  const [sourceId, setSourceId] = useState('');
  const [records, setRecords] = useState<WorkforceRecordPage | null>(null);
  const [original, setOriginal] = useState<WorkforceOriginalRecord | null>(null);
  const [verifyingId, setVerifyingId] = useState<number | null>(null);

  const [filter, setFilter] = useState<MappingFilter>('all');
  const [query, setQuery] = useState('');
  const [mappings, setMappings] = useState<WorkforceMappingPage | null>(null);

  const recordsSeqRef = useRef(0);
  const originalSeqRef = useRef(0);
  const verifySeqRef = useRef(0);
  const appliedQueryRef = useRef('');
  const loadSeqRef = useRef(0);
  const loadIndex = useCallback(async () => {
    const seq = ++loadSeqRef.current;
    setLoading(true);
    setLoadError(null);
    try {
      const data = await externalWorkforceHistoryApi.getIndex();
      if (seq !== loadSeqRef.current) return;
      setIndex(data);
    } catch (err) {
      if (seq !== loadSeqRef.current) return;
      setLoadError(errorMessage(err, 'Workforce history could not be loaded.'));
    } finally {
      if (seq === loadSeqRef.current) setLoading(false);
    }
  }, []);

  const mappingSeqRef = useRef(0);
  const loadMappings = useCallback(async (nextFilter: MappingFilter, nextQuery: string, nextPage = 1) => {
    const seq = ++mappingSeqRef.current;
    appliedQueryRef.current = nextQuery;
    try {
      const data = await externalWorkforceHistoryApi.getMappings({ filter: nextFilter, q: nextQuery.trim() || undefined, page: nextPage });
      if (seq === mappingSeqRef.current) setMappings(data);
    } catch (err) {
      if (seq === mappingSeqRef.current) setToast({ tone: 'error', text: errorMessage(err, 'Workers could not be loaded.') });
    }
  }, []);

  useEffect(() => {
    void loadIndex();
  }, [loadIndex]);

  useEffect(() => {
    void loadMappings(filter, query);
    // The search box loads on submit; the filter loads on change.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [filter, loadMappings]);

  useEffect(() => {
    if (!toast) return;
    const timer = window.setTimeout(() => setToast(null), 6000);
    return () => window.clearTimeout(timer);
  }, [toast]);

  // Each request keeps only its own answer: a slower, older response never
  // replaces the records, original or result of a newer one.
  async function loadRecords(snapshotId: number, event?: FormEvent) {
    event?.preventDefault();
    const seq = ++recordsSeqRef.current;
    originalSeqRef.current += 1;
    setSelectedSnapshotId(snapshotId);
    setOriginal(null);
    try {
      const data = await externalWorkforceHistoryApi.getRecords(snapshotId, {
        record_type: recordType || undefined,
        source_id: sourceId.trim() || undefined,
      });
      if (seq === recordsSeqRef.current) setRecords(data);
    } catch (err) {
      if (seq === recordsSeqRef.current) setToast({ tone: 'error', text: errorMessage(err, 'Records could not be loaded.') });
    }
  }

  async function openOriginal(recordId: number) {
    const seq = ++originalSeqRef.current;
    try {
      const data = await externalWorkforceHistoryApi.getRecord(recordId);
      if (seq === originalSeqRef.current) setOriginal(data);
    } catch (err) {
      if (seq === originalSeqRef.current) setToast({ tone: 'error', text: errorMessage(err, 'The original record could not be opened.') });
    }
  }

  async function verifySnapshot(snapshotId: number) {
    const seq = ++verifySeqRef.current;
    setVerifyingId(snapshotId);
    try {
      const result = await externalWorkforceHistoryApi.verifySnapshot(snapshotId);
      if (seq !== verifySeqRef.current) return;
      setToast(result.verified
        ? { tone: 'ok', text: `All ${result.record_total} records match their checksums.` }
        : { tone: 'error', text: `${result.record_failures.length} records or the bundle checksum did not match. The snapshot stays unverified.` });
      await loadIndex();
    } catch (err) {
      if (seq === verifySeqRef.current) setToast({ tone: 'error', text: errorMessage(err, 'Checksums could not be checked.') });
    } finally {
      if (seq === verifySeqRef.current) setVerifyingId(null);
    }
  }

  function replaceMapping(updated: WorkforceMapping) {
    setMappings((current) => current && {
      ...current,
      mappings: current.mappings.map((row) => (row.id === updated.id ? updated : row)),
    });
  }

  const firstShown = mappings ? (mappings.page - 1) * mappings.per_page + 1 : 0;
  const lastShown = mappings ? Math.min((mappings.page - 1) * mappings.per_page + mappings.mappings.length, mappings.total) : 0;

  if (loading && !index) {
    return (
      <div className="p-6">
        <p role="status" className="text-sm text-slate-600">Loading workforce history…</p>
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-5xl space-y-6 p-4 sm:p-6">
      <header>
        <h1 className="text-2xl font-bold text-slate-900">Workforce history</h1>
        <p className="mt-1 text-sm text-slate-600">
          Original AIRE records kept exactly as exported, with a checksum for each one, and how each AIRE worker
          maps to a Payroll employee. Matching a worker never gives anyone a sign-in.
        </p>
      </header>

      {loadError && (
        <div role="alert" className="rounded-lg border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-800">
          {loadError}
        </div>
      )}

      <section aria-labelledby="ewh-snapshots" className="rounded-xl border border-slate-200 bg-white p-5 shadow-sm">
        <h2 id="ewh-snapshots" className="text-lg font-semibold text-slate-900">Imported snapshots</h2>
        {!index || index.snapshots.length === 0 ? (
          <p className="mt-2 text-sm text-slate-600">
            No AIRE history has been imported yet. Ask a Shimizu Technology operator to import the AIRE export, and it will appear here.
          </p>
        ) : (
          <ul className="mt-4 divide-y divide-slate-100">
            {index.snapshots.map((snapshot) => (
              <li key={snapshot.id} className="flex flex-col gap-3 py-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0">
                  <p className="break-all font-medium text-slate-900">{snapshot.snapshot_key}</p>
                  <p className="text-xs text-slate-600">
                    {SNAPSHOT_STATUS[snapshot.status]} · {snapshot.stored_record_count} of {snapshot.expected_record_count} records
                    {snapshot.attempt_count > 1 ? ` · ${snapshot.attempt_count} attempts` : ''}
                  </p>
                  {snapshot.last_failure && (
                    <p className="text-xs text-amber-800">
                      {snapshot.status === 'failed' ? 'Stopped' : 'Earlier attempt stopped'}: {snapshot.last_failure.detail ?? 'The import did not finish. Run the same import again to resume.'}
                    </p>
                  )}
                  <p className="font-mono text-xs text-slate-500" title={snapshot.bundle_sha256}>
                    Bundle checksum {shortSha(snapshot.bundle_sha256)}
                  </p>
                </div>
                <div className="flex shrink-0 gap-2">
                  <button
                    type="button"
                    onClick={() => { void loadRecords(snapshot.id); }}
                    className="inline-flex min-h-10 items-center gap-1.5 rounded-lg border border-slate-300 px-3 text-sm font-medium text-slate-800"
                  >
                    <FileSearch className="h-4 w-4" aria-hidden="true" />
                    Browse records
                  </button>
                  <button
                    type="button"
                    disabled={verifyingId !== null || !['completed', 'verified'].includes(snapshot.status)}
                    onClick={() => { void verifySnapshot(snapshot.id); }}
                    className="inline-flex min-h-10 w-40 items-center justify-center gap-1.5 rounded-lg bg-slate-900 px-3 text-sm font-semibold text-white disabled:opacity-50"
                  >
                    <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                    {verifyingId === snapshot.id ? 'Checking…' : 'Check checksums'}
                  </button>
                </div>
              </li>
            ))}
          </ul>
        )}
      </section>

      {selectedSnapshotId && index && (
        <section aria-labelledby="ewh-records" className="rounded-xl border border-slate-200 bg-white p-5 shadow-sm">
          <h2 id="ewh-records" className="text-lg font-semibold text-slate-900">Original records</h2>
          <form onSubmit={(event) => { void loadRecords(selectedSnapshotId, event); }} className="mt-3 grid gap-3 sm:grid-cols-3">
            <div>
              <label htmlFor="ewh-record-type" className="block text-sm font-medium text-slate-700">Record type</label>
              <select
                id="ewh-record-type"
                value={recordType}
                onChange={(event) => setRecordType(event.target.value)}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm"
              >
                <option value="">All types</option>
                {index.record_types.map((type) => <option key={type} value={type}>{type.replaceAll('_', ' ')}</option>)}
              </select>
            </div>
            <div>
              <label htmlFor="ewh-source-id" className="block text-sm font-medium text-slate-700">AIRE record ID</label>
              <input
                id="ewh-source-id"
                value={sourceId}
                onChange={(event) => setSourceId(event.target.value)}
                inputMode="numeric"
                className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2 text-sm"
              />
            </div>
            <div className="flex items-end">
              <button type="submit" className="min-h-10 w-full rounded-lg border border-slate-300 px-3 text-sm font-medium text-slate-800">
                Find records
              </button>
            </div>
          </form>

          {records && (
            records.records.length === 0 ? (
              <p className="mt-4 text-sm text-slate-600">No records match.</p>
            ) : (
              <ul className="mt-4 divide-y divide-slate-100">
                {records.records.map((row) => (
                  <li key={row.id} className="flex items-center justify-between gap-3 py-2">
                    <div className="min-w-0 text-sm">
                      <span className="font-medium text-slate-900">{row.record_type.replaceAll('_', ' ')}</span>{' '}
                      <span className="text-slate-600">#{row.source_id}</span>
                      <span className="ml-2 font-mono text-xs text-slate-500">{shortSha(row.payload_sha256)}</span>
                    </div>
                    <button
                      type="button"
                      onClick={() => { void openOriginal(row.id); }}
                      className="min-h-10 shrink-0 rounded-lg border border-slate-300 px-3 text-sm text-slate-800"
                    >
                      View original
                    </button>
                  </li>
                ))}
              </ul>
            )
          )}
          {records && records.total > records.records.length && (
            <p className="mt-2 text-xs text-slate-500">Showing {records.records.length} of {records.total}. Narrow by type or ID to find one record.</p>
          )}

          {original && (
            <div className="mt-4 rounded-lg border border-slate-200 bg-slate-50 p-4" aria-label="Original record">
              <p className="flex items-center gap-1.5 text-sm font-semibold text-slate-900">
                {original.verified
                  ? <CheckCircle2 className="h-4 w-4 text-emerald-700" aria-hidden="true" />
                  : <ShieldAlert className="h-4 w-4 text-red-700" aria-hidden="true" />}
                {original.record_type.replaceAll('_', ' ')} #{original.source_id} ·{' '}
                {original.verified ? 'Matches its checksum' : 'Does not match its checksum'}
              </p>
              <p className="mt-1 break-all font-mono text-xs text-slate-600">SHA-256 {original.payload_sha256} · {original.payload_bytesize} bytes</p>
              <pre className="mt-3 max-h-80 overflow-auto whitespace-pre-wrap break-all rounded bg-white p-3 font-mono text-xs text-slate-800">
                {original.canonical_payload}
              </pre>
            </div>
          )}
        </section>
      )}

      <section aria-labelledby="ewh-workers" className="rounded-xl border border-slate-200 bg-white p-5 shadow-sm">
        <h2 id="ewh-workers" className="text-lg font-semibold text-slate-900">AIRE workers</h2>
        <p className="mt-1 text-sm text-slate-600">
          Suggestions come only from an earlier AIRE link or a matching email and name. Confirm each one, and check
          sign-ins separately.
        </p>
        <div data-scroll-row className="mt-3 flex gap-2 overflow-x-auto pb-1" role="group" aria-label="Filter workers">
          {FILTERS.map((option) => (
            <button
              key={option.value}
              type="button"
              aria-pressed={filter === option.value}
              onClick={() => setFilter(option.value)}
              className={`min-h-9 shrink-0 whitespace-nowrap rounded-full border px-3 text-sm ${
                filter === option.value ? 'border-slate-900 bg-slate-900 text-white' : 'border-slate-300 text-slate-700'
              }`}
            >
              {option.label}
            </button>
          ))}
        </div>
        <form
          role="search"
          onSubmit={(event) => { event.preventDefault(); void loadMappings(filter, query); }}
          className="mt-3 flex gap-2"
        >
          <label htmlFor="ewh-search" className="sr-only">Search workers</label>
          <input
            id="ewh-search"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            placeholder="Name, email or AIRE ID"
            className="min-w-0 flex-1 rounded-lg border border-slate-300 px-3 py-2 text-sm"
          />
          <button type="submit" className="min-h-10 rounded-lg border border-slate-300 px-3 text-sm font-medium text-slate-800">Search</button>
        </form>

        {!mappings ? (
          <p role="status" className="mt-4 text-sm text-slate-600">Loading workers…</p>
        ) : mappings.mappings.length === 0 ? (
          <p className="mt-4 text-sm text-slate-600">No workers in this view.</p>
        ) : (
          <>
            <ul className="mt-4 space-y-4">
              {mappings.mappings.map((mapping) => (
                <MappingCard
                  key={mapping.id}
                  mapping={mapping}
                  employees={index?.employees ?? []}
                  onSaved={(updated, text) => { replaceMapping(updated); setToast({ tone: 'ok', text }); }}
                  onError={(text) => setToast({ tone: 'error', text })}
                />
              ))}
            </ul>
            <nav aria-label="Worker pages" className="mt-4 flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <p className="text-sm text-slate-600">
                Showing {firstShown}–{lastShown} of {mappings.total}
              </p>
              {mappings.total > mappings.per_page && (
                <div className="flex gap-2">
                  <button
                    type="button"
                    disabled={mappings.page <= 1}
                    onClick={() => { void loadMappings(filter, appliedQueryRef.current, mappings.page - 1); }}
                    className="min-h-10 flex-1 rounded-lg border border-slate-300 px-3 text-sm font-medium text-slate-800 disabled:opacity-50 sm:flex-none"
                  >
                    Previous
                  </button>
                  <button
                    type="button"
                    disabled={lastShown >= mappings.total}
                    onClick={() => { void loadMappings(filter, appliedQueryRef.current, mappings.page + 1); }}
                    className="min-h-10 flex-1 rounded-lg border border-slate-300 px-3 text-sm font-medium text-slate-800 disabled:opacity-50 sm:flex-none"
                  >
                    Next
                  </button>
                </div>
              )}
            </nav>
          </>
        )}
      </section>

      <div aria-live="polite" className="pointer-events-none fixed inset-x-4 bottom-4 z-50 flex justify-center sm:inset-x-auto sm:right-6">
        {toast && (
          <div
            role={toast.tone === 'error' ? 'alert' : 'status'}
            className={`pointer-events-auto max-w-md rounded-lg border px-4 py-3 text-sm shadow-lg ${
              toast.tone === 'error' ? 'border-red-200 bg-red-50 text-red-800' : 'border-emerald-200 bg-emerald-50 text-emerald-800'
            }`}
          >
            {toast.text}
          </div>
        )}
      </div>
    </div>
  );
}

function MappingCard({
  mapping,
  employees,
  onSaved,
  onError,
}: {
  mapping: WorkforceMapping;
  employees: WorkforceEmployee[];
  onSaved: (mapping: WorkforceMapping, message: string) => void;
  onError: (message: string) => void;
}) {
  // Only a decided match or the system's own proposal is preselected. For an ambiguous worker the
  // system withholds a proposal on purpose, so the person must pick the employee themselves.
  const suggested = mapping.employee?.id ?? mapping.proposed_employee?.id;
  const [decision, setDecision] = useState<OperatorDisposition>(
    mapping.disposition === 'proposed' || mapping.disposition === 'ambiguous' ? 'matched'
      : mapping.disposition === 'matched' ? 'matched'
        : mapping.worker_status === 'former' ? 'former_worker_archive_only' : 'deferred_for_resolution',
  );
  const [employeeId, setEmployeeId] = useState<string>(suggested ? String(suggested) : '');
  const [reason, setReason] = useState('');
  const [loginNote, setLoginNote] = useState('');
  const [saving, setSaving] = useState(false);
  const decisionOptions = DECISIONS.filter((option) => option.value !== 'former_worker_archive_only' || mapping.worker_status === 'former');
  // Suggested people first, then everyone else.
  const preferredIds = new Set([mapping.proposed_employee?.id, ...mapping.candidates.map((candidate) => candidate.id)].filter(Boolean));
  const employeeOptions = [
    ...employees.filter((employee) => preferredIds.has(employee.id)),
    ...employees.filter((employee) => !preferredIds.has(employee.id)),
  ];
  const id = `ewh-mapping-${mapping.id}`;

  async function saveDecision(event: FormEvent) {
    event.preventDefault();
    setSaving(true);
    try {
      const { mapping: updated } = await externalWorkforceHistoryApi.recordDisposition(mapping.id, {
        disposition: decision,
        employee_id: decision === 'matched' && employeeId ? Number(employeeId) : undefined,
        reason: reason.trim(),
        lock_version: mapping.lock_version,
      });
      setReason('');
      onSaved(updated, `Saved the decision for ${mapping.source_display_name ?? `AIRE worker ${mapping.source_worker_id}`}.`);
    } catch (err) {
      onError(errorMessage(err, 'The decision was not saved.'));
    } finally {
      setSaving(false);
    }
  }

  async function saveLogin(status: Exclude<LoginLinkStatus, 'unverified'>) {
    setSaving(true);
    try {
      const { mapping: updated } = await externalWorkforceHistoryApi.recordLoginLink(mapping.id, {
        status,
        note: loginNote.trim() || undefined,
        lock_version: mapping.lock_version,
      });
      setLoginNote('');
      onSaved(updated, `Recorded: ${LOGIN_LABEL[status]}.`);
    } catch (err) {
      onError(errorMessage(err, 'The sign-in check was not saved.'));
    } finally {
      setSaving(false);
    }
  }

  const canVerifyLogin = mapping.disposition === 'matched' && mapping.worker_status === 'current' && mapping.login_link.payroll_login_linked;

  return (
    <li className="rounded-lg border border-slate-200 p-4" aria-labelledby={`${id}-name`}>
      <div className="flex flex-col gap-1 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <p id={`${id}-name`} className="break-words font-semibold text-slate-900">
            {mapping.source_display_name ?? `AIRE worker ${mapping.source_worker_id}`}
          </p>
          <p className="break-all text-xs text-slate-600">
            AIRE ID {mapping.source_worker_id}{mapping.source_email ? ` · ${mapping.source_email}` : ''} ·{' '}
            {mapping.worker_status === 'former' ? 'Former worker' : 'Current worker'}
          </p>
        </div>
        <span className="shrink-0 text-sm font-medium text-slate-800">{DISPOSITION_LABEL[mapping.disposition]}</span>
      </div>

      <form onSubmit={(event) => { void saveDecision(event); }} className="mt-3 grid gap-3 sm:grid-cols-2">
        <div>
          <label htmlFor={`${id}-decision`} className="block text-sm font-medium text-slate-700">Decision</label>
          <select
            id={`${id}-decision`}
            value={decision}
            onChange={(event) => setDecision(event.target.value as OperatorDisposition)}
            className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm"
          >
            {decisionOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
          </select>
        </div>
        {decision === 'matched' && (
          <div>
            <label htmlFor={`${id}-employee`} className="block text-sm font-medium text-slate-700">Payroll employee</label>
            <select
              id={`${id}-employee`}
              value={employeeId}
              onChange={(event) => setEmployeeId(event.target.value)}
              className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm"
            >
              <option value="">Choose an employee</option>
              {employeeOptions.map((employee) => (
                <option key={employee.id} value={employee.id}>
                  {employee.name}{employee.status && employee.status !== 'active' ? ` (${employee.status})` : ''}
                </option>
              ))}
            </select>
          </div>
        )}
        <div className="sm:col-span-2">
          <label htmlFor={`${id}-reason`} className="block text-sm font-medium text-slate-700">Why</label>
          <input
            id={`${id}-reason`}
            value={reason}
            onChange={(event) => setReason(event.target.value)}
            placeholder="e.g. Hire date and phone match"
            className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2 text-sm"
          />
        </div>
        <div className="sm:col-span-2">
          <button
            type="submit"
            disabled={saving || reason.trim().length < 3 || (decision === 'matched' && !employeeId)}
            className="min-h-10 w-full rounded-lg bg-slate-900 px-4 text-sm font-semibold text-white disabled:opacity-50 sm:w-48"
          >
            Save decision
          </button>
        </div>
      </form>

      {/* Below the form, so saving a decision never moves the Save button (UI-07). */}
      {mapping.disposition === 'proposed' && mapping.proposed_employee && (
        <p className="mt-3 text-sm text-slate-700">
          Suggested: {mapping.proposed_employee.name}
          {mapping.proposal_basis === 'existing_time_tracking_mapping' ? ' (already linked for AIRE hours)' : ' (same email and name)'}
        </p>
      )}
      {mapping.disposition === 'ambiguous' && (
        <p className="mt-2 text-sm text-slate-700">
          Possible employees: {mapping.candidates.map((candidate) => candidate.name).join(', ') || 'none listed'}
        </p>
      )}
      {mapping.employee && <p className="mt-2 text-sm text-slate-700">Matched to {mapping.employee.name}</p>}
      {mapping.decision && (
        <p className="mt-1 text-xs text-slate-500">
          Decided by {mapping.decision.by ?? 'an operator'} on {formatTime(mapping.decision.at)}: “{mapping.decision.reason}”
        </p>
      )}

      <div className="mt-4 border-t border-slate-100 pt-3">
        <p className="text-sm font-medium text-slate-800">{LOGIN_LABEL[mapping.login_link.status]}</p>
        <p className="text-xs text-slate-600">
          {mapping.worker_status === 'former'
            ? 'Former workers do not get a Payroll sign-in.'
            : mapping.login_link.payroll_login_linked
              ? 'This employee has a Payroll employee-app sign-in. Confirm it belongs to the same person.'
              : 'No Payroll employee-app sign-in to check yet.'}
          {mapping.login_link.at ? ` Last checked by ${mapping.login_link.by ?? 'an operator'} on ${formatTime(mapping.login_link.at)}.` : ''}
        </p>
        <label htmlFor={`${id}-login-note`} className="mt-2 block text-sm font-medium text-slate-700">Sign-in note</label>
        <input
          id={`${id}-login-note`}
          value={loginNote}
          onChange={(event) => setLoginNote(event.target.value)}
          placeholder="Needed when flagging a problem"
          className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2 text-sm"
        />
        <div className="mt-2 grid gap-2 sm:grid-cols-3">
          <button
            type="button"
            disabled={saving || !canVerifyLogin}
            onClick={() => { void saveLogin('verified'); }}
            className="min-h-10 rounded-lg border border-slate-300 px-3 text-sm text-slate-800 disabled:opacity-50"
          >
            Sign-in checked
          </button>
          <button
            type="button"
            disabled={saving || mapping.worker_status !== 'former'}
            onClick={() => { void saveLogin('not_applicable_former'); }}
            className="min-h-10 rounded-lg border border-slate-300 px-3 text-sm text-slate-800 disabled:opacity-50"
          >
            No sign-in needed
          </button>
          <button
            type="button"
            disabled={saving || loginNote.trim().length < 3}
            onClick={() => { void saveLogin('mismatch_flagged'); }}
            className="min-h-10 rounded-lg border border-red-300 px-3 text-sm text-red-800 disabled:opacity-50"
          >
            Flag a problem
          </button>
        </div>
        {mapping.login_link.note && (
          <p className="mt-2 break-words text-sm text-slate-700">
            <span className="font-medium">Note:</span> {mapping.login_link.note}
          </p>
        )}
      </div>
    </li>
  );
}

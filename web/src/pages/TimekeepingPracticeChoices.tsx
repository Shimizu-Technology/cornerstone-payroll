import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { RefreshCw } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { ApiError } from '@/services/api';
import {
  timekeepingPracticeChoicesApi,
  type PracticeChoiceRow,
  type PracticeChoicesWorkspace,
} from '@/services/timekeeping-practice-choices';

// Tax archives clients but deactivates categories and tasks; the same words here.
function statusLabel(row: PracticeChoiceRow): string {
  if (row.status === 'active') return 'Available';
  if (row.status === 'merged') return 'Merged';
  return row.kind === 'client' ? 'Archived' : 'Deactivated';
}

function formatWhen(iso: string | null): string {
  if (!iso) return 'never';
  return new Date(iso).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short', timeZone: 'Pacific/Guam' });
}

function ChoiceList({ rows, empty }: { rows: PracticeChoiceRow[]; empty: string }): ReactElement {
  if (rows.length === 0) return <p className="text-sm text-muted-foreground">{empty}</p>;
  return (
    <ul className="divide-y text-sm">
      {rows.map((row) => (
        <li key={row.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
          <span>
            <span className={row.status === 'active' ? '' : 'text-muted-foreground'}>{row.name}</span>
            {row.internal && <span className="ml-2 text-xs text-muted-foreground">Internal</span>}
            {row.status === 'merged' && (
              <span className="ml-2 text-xs text-muted-foreground">
                {row.merged_into ? `Now ${row.merged_into.name}` : 'Merged'}
              </span>
            )}
            {row.clock_ins ? <span className="ml-2 text-xs text-muted-foreground">{row.clock_ins} clock-in{row.clock_ins === 1 ? '' : 's'}</span> : null}
          </span>
          <Badge variant={row.status === 'active' ? 'success' : 'default'}>{statusLabel(row)}</Badge>
        </li>
      ))}
    </ul>
  );
}

export default function TimekeepingPracticeChoices(): ReactElement {
  const [workspace, setWorkspace] = useState<PracticeChoicesWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState('');
  const [feedback, setFeedback] = useState('');
  const [switchedOff, setSwitchedOff] = useState(false);
  const [notPracticeCompany, setNotPracticeCompany] = useState(false);

  // preserveError: a reload after a failed refresh must not wipe the refresh's message.
  const load = useCallback(async ({ preserveError = false }: { preserveError?: boolean } = {}): Promise<void> => {
    setLoading(true);
    if (!preserveError) setError('');
    setSwitchedOff(false);
    setNotPracticeCompany(false);
    try {
      setWorkspace(await timekeepingPracticeChoicesApi.getWorkspace());
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
        setNotPracticeCompany((err.data as { code?: string } | undefined)?.code === 'practice_company_only');
      } else {
        const message = err instanceof Error ? err.message : 'Failed to load client and task choices.';
        setError((current) => (preserveError && current ? current : message));
      }
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void load();
  }, [load]);

  async function refresh(): Promise<void> {
    setRefreshing(true);
    setError('');
    setFeedback('');
    try {
      const next = await timekeepingPracticeChoicesApi.refresh();
      setWorkspace(next);
      setFeedback(next.changed ? 'Choices refreshed from Cornerstone Tax.' : 'Already up to date with Cornerstone Tax.');
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not refresh from Cornerstone Tax. The last choices are still in use.');
      await load({ preserveError: true });
    } finally {
      setRefreshing(false);
    }
  }

  if (loading && !workspace) return <div className="p-6 text-sm text-muted-foreground">Loading client and task choices…</div>;
  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">
          {notPracticeCompany
            ? "Client and task choices are only available to the organization's practice company."
            : "Time tracking isn't turned on for this company yet. Ask an administrator to turn on the Phone clock to see client and task choices."}
        </Alert>
      </div>
    );
  }
  if (!workspace) {
    return (
      <div className="p-6">
        <Alert tone="error">{error || 'Unable to load client and task choices.'}</Alert>
      </div>
    );
  }

  const { catalog, choices } = workspace;
  const clients = choices.filter((row) => row.kind === 'client');
  const categories = choices.filter((row) => row.kind === 'category');
  const tasks = choices.filter((row) => row.kind === 'task');
  const categoryName = (id: string | null): string => categories.find((category) => category.id === id)?.name ?? 'Unknown category';

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Client & task choices</h1>
        <p className="mt-2 text-sm text-neutral-600">
          {workspace.master.note} Staff pick from the available ones when they start time. Archived and merged choices stay out of new time, and time already recorded keeps what it was recorded under.
        </p>
      </div>

      {error && <Alert tone="error">{error}</Alert>}
      {feedback && <Alert tone="success">{feedback}</Alert>}

      <Card>
        <CardHeader><CardTitle>Refresh from {workspace.master.name}</CardTitle></CardHeader>
        <CardContent className="flex flex-wrap items-center justify-between gap-4 text-sm">
          <div className="space-y-2">
            {catalog ? (
              <>
                <p>
                  Last refreshed {formatWhen(catalog.synced_at)}
                  {catalog.stale && <Badge variant="warning" className="ml-2">Out of date</Badge>}
                </p>
                {catalog.status === 'failed' && (
                  <p className="text-red-700">
                    The last attempt on {formatWhen(catalog.last_attempted_at)} did not work: {catalog.last_error_message ?? 'unknown problem'} The earlier choices are still in use.
                  </p>
                )}
              </>
            ) : (
              <p>Nothing has been refreshed for this company yet, so staff see no client choices.</p>
            )}
          </div>
          <Button onClick={() => void refresh()} disabled={refreshing}>
            <RefreshCw aria-hidden="true" className="mr-2 size-4" />
            {refreshing ? 'Refreshing…' : 'Refresh now'}
          </Button>
        </CardContent>
      </Card>

      <div className="grid gap-4 lg:grid-cols-3">
        <Card>
          <CardHeader><CardTitle>Clients</CardTitle></CardHeader>
          <CardContent><ChoiceList rows={clients} empty="No clients yet." /></CardContent>
        </Card>
        <Card>
          <CardHeader><CardTitle>Categories</CardTitle></CardHeader>
          <CardContent><ChoiceList rows={categories} empty="No categories yet." /></CardContent>
        </Card>
        <Card>
          <CardHeader><CardTitle>Tasks</CardTitle></CardHeader>
          <CardContent>
            {tasks.length === 0 ? (
              <p className="text-sm text-muted-foreground">No tasks yet.</p>
            ) : (
              <ChoiceList rows={tasks.map((task) => ({ ...task, name: `${task.name} · ${categoryName(task.category_id)}` }))} empty="No tasks yet." />
            )}
          </CardContent>
        </Card>
      </div>
    </div>
  );
}

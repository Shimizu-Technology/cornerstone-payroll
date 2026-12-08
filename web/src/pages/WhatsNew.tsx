import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { Sparkles } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { CardSkeleton } from '@/components/ui/skeleton';
import { EarlierChangeSummaryItem, ReleaseNoteCard } from '@/components/release-notes/ReleaseNoteCard';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { supportToken } from '@/support/grant';
import {
  buildReleaseNotesIdentity,
  notifyReleaseNotesChanged,
  releaseNotesApi,
  type ReleaseNoteItem,
  type ReleaseNotesPagination,
} from '@/services/release-notes-api';

export function WhatsNew(): ReactElement {
  const { user } = useAuth();
  const { activeCompanyId } = useCompany();
  const location = useLocation();
  const isClient = user?.role === 'client';
  const companyScope = isClient ? activeCompanyId : undefined;
  const identity = buildReleaseNotesIdentity(user?.id, user?.role, activeCompanyId);

  const [notes, setNotes] = useState<ReleaseNoteItem[]>([]);
  const [earlierChanges, setEarlierChanges] = useState<ReleaseNoteItem[]>([]);
  const [pagination, setPagination] = useState<ReleaseNotesPagination | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadingMore, setLoadingMore] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const loadGenRef = useRef(0);
  const markReadGenRef = useRef(0);
  const scrolledTargetRef = useRef<number | null>(null);
  const lastAutoPageRef = useRef(1);
  const mountedRef = useRef(false);

  useEffect(() => {
    mountedRef.current = true;
    return () => { mountedRef.current = false; };
  }, []);

  const loadPage = useCallback(async (page: number, append: boolean) => {
    const generation = ++loadGenRef.current;
    const isCurrent = () => mountedRef.current && generation === loadGenRef.current;

    if (append) {
      setLoadingMore(true);
    } else {
      lastAutoPageRef.current = 1;
      scrolledTargetRef.current = null;
      setLoading(true);
    }
    setError(null);

    try {
      const response = await releaseNotesApi.list({ page, per_page: 20 }, companyScope);
      if (!isCurrent()) return;

      setNotes((prev) => {
        if (!append) return response.release_notes;
        const seen = new Set(prev.map((item) => item.id));
        return [...prev, ...response.release_notes.filter((item) => !seen.has(item.id))];
      });
      if (!append) {
        setEarlierChanges(response.earlier_changes);
      }
      setPagination(response.pagination);

      if (!append && !supportToken) {
        const snapshotIds = response.snapshot_unread_note_ids ?? [];
        if (snapshotIds.length > 0) {
          const markGen = ++markReadGenRef.current;
          const requestIdentity = identity;
          void releaseNotesApi
            .markRead({ note_ids: snapshotIds }, companyScope)
            .then((updated) => {
              if (markGen !== markReadGenRef.current) return;
              notifyReleaseNotesChanged({
                identity: requestIdentity,
                summary: {
                  unread_count: updated.unread_count,
                  has_unread: updated.has_unread,
                  major_note: updated.major_note,
                },
              });
            })
            .catch(() => {
              // Keep the page readable even if mark-read fails transiently.
            });
        }
      }
    } catch (caught) {
      if (isCurrent()) {
        setError(caught instanceof Error ? caught.message : 'Could not load updates right now.');
      }
    } finally {
      if (isCurrent()) {
        setLoading(false);
        setLoadingMore(false);
      }
    }
  }, [companyScope, identity]);

  useEffect(() => {
    scrolledTargetRef.current = null;
    lastAutoPageRef.current = 1;
    void loadPage(1, false);
    return () => { loadGenRef.current += 1; };
  }, [loadPage]);

  const hashMatch = /^#note-([1-9]\d*)$/.exec(location.hash);
  const highlightedId = hashMatch ? Number(hashMatch[1]) : null;

  useEffect(() => {
    lastAutoPageRef.current = 1;
  }, [highlightedId]);

  useEffect(() => {
    if (!highlightedId || loading || error) return;

    const isLoaded =
      notes.some((note) => note.id === highlightedId) ||
      earlierChanges.some((note) => note.id === highlightedId);

    if (isLoaded) {
      if (scrolledTargetRef.current !== highlightedId) {
        const target = document.getElementById(`note-${highlightedId}`);
        if (target) {
          scrolledTargetRef.current = highlightedId;
          if (typeof target.scrollIntoView === 'function') {
            target.scrollIntoView({ behavior: 'smooth', block: 'start' });
          }
        }
      }
      return;
    }

    const nextPage = pagination ? pagination.page + 1 : null;
    if (pagination?.has_more && nextPage && !loadingMore && lastAutoPageRef.current < nextPage) {
      lastAutoPageRef.current = nextPage;
      void loadPage(nextPage, true);
    }
  }, [highlightedId, loading, loadingMore, error, notes, earlierChanges, pagination, loadPage]);

  const hasAnyNotes = notes.length > 0 || earlierChanges.length > 0;

  return (
    <div>
      <Header
        organizationWide
        title="What's new"
        description="Recent updates to Cornerstone Payroll, why they changed, and where to find them."
        mobileSticky={false}
      />

      <div className="mx-auto max-w-4xl space-y-6 p-4 sm:p-6 lg:p-8">
        {error && (
          <Alert tone="error" className="space-y-3 p-5 text-[15px] leading-6">
            <div>
              <p className="font-semibold text-danger-950">
                We couldn&apos;t load updates right now. Please try again in a moment.
              </p>
              {error && error !== 'Could not load updates right now.' && (
                <p className="mt-1 text-danger-900">{error}</p>
              )}
            </div>
            <div>
              <Button
                variant="outline"
                onClick={() => void loadPage(1, false)}
                className="min-h-11 bg-white px-5 text-[15px] sm:min-h-11"
              >
                Try again
              </Button>
            </div>
          </Alert>
        )}

        {loading && !error && (
          <div role="status" aria-label="Loading updates" className="space-y-5">
            <span className="sr-only">Loading updates…</span>
            <CardSkeleton />
            <CardSkeleton />
          </div>
        )}

        {!loading && !error && !hasAnyNotes && (
          <Card className="p-10 text-center">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-neutral-100 text-neutral-600">
              <Sparkles className="h-6 w-6" aria-hidden="true" />
            </div>
            <h2 className="mt-4 font-display text-xl font-bold text-neutral-950">No updates yet.</h2>
            <p className="mt-2 text-base leading-7 text-neutral-700">
              When new updates are ready, you&apos;ll see them here.
            </p>
            <div className="mt-6">
              <Link
                to="/app"
                className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-5 py-2.5 text-[15px] font-semibold text-neutral-800 transition hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2"
              >
                Back to Home
              </Link>
            </div>
          </Card>
        )}

        {!loading && !error && notes.length > 0 && (
          <section aria-label="Recent updates" className="space-y-5">
            {notes.map((note) => (
              <ReleaseNoteCard
                key={note.id}
                note={note}
                activeCompanyId={activeCompanyId}
                highlighted={highlightedId === note.id}
                screenshotCompanyScope={companyScope}
              />
            ))}

            {pagination?.has_more && (
              <div className="flex justify-center pt-2">
                <Button
                  variant="outline"
                  disabled={loadingMore}
                  onClick={() => void loadPage(pagination.page + 1, true)}
                  className="min-h-11 px-5 text-[15px] sm:min-h-11"
                >
                  {loadingMore ? 'Loading more updates…' : 'Show older updates'}
                </Button>
              </div>
            )}
          </section>
        )}

        {!loading && !error && earlierChanges.length > 0 && (
          <section aria-labelledby="earlier-changes-heading" className="border-t border-neutral-200 pt-8">
            <div className="mb-5">
              <h2 id="earlier-changes-heading" className="font-display text-xl font-bold text-neutral-950 sm:text-2xl">
                Earlier changes
              </h2>
              <p className="mt-1 text-[15px] leading-6 text-neutral-700">
                Month-by-month summaries of earlier updates.
              </p>
            </div>
            <Card className="divide-y divide-neutral-200 overflow-hidden">
              {earlierChanges.map((summary) => (
                <EarlierChangeSummaryItem
                  key={summary.id}
                  note={summary}
                  activeCompanyId={activeCompanyId}
                  highlighted={highlightedId === summary.id}
                  screenshotCompanyScope={companyScope}
                />
              ))}
            </Card>
          </section>
        )}
      </div>
    </div>
  );
}

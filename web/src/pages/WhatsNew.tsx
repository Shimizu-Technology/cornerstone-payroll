import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { useLocation } from 'react-router';
import { Sparkles } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { ReleaseNoteCard } from '@/components/release-notes/ReleaseNoteCard';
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
        description="A plain-language list of recent updates, why they changed, and where to find them."
        mobileSticky={false}
      />

      <div className="mx-auto max-w-3xl space-y-6 p-4 sm:p-6 lg:p-8">
        {error && (
          <div className="space-y-3">
            <ActionFeedback tone="error" message={`Updates unavailable. ${error}`} />
            <Button
              variant="outline"
              onClick={() => void loadPage(1, false)}
              className="min-h-11 px-5 text-[15px]"
            >
              Try again
            </Button>
          </div>
        )}

        {loading && !error && (
          <div className="rounded-2xl border border-neutral-200 bg-white p-8 text-center">
            <p className="text-base text-neutral-700">Loading updates…</p>
          </div>
        )}

        {!loading && !error && !hasAnyNotes && (
          <div className="rounded-2xl border border-neutral-200 bg-white p-10 text-center">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-neutral-100 text-neutral-600">
              <Sparkles className="h-6 w-6" aria-hidden="true" />
            </div>
            <h2 className="mt-4 font-display text-xl font-bold text-neutral-950">No updates yet.</h2>
            <p className="mt-2 text-base leading-7 text-neutral-700">
              When new updates are published for your workspace, you will see them here.
            </p>
          </div>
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
                  className="min-h-11 px-5 text-[15px]"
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
            <div className="space-y-5">
              {earlierChanges.map((summary) => (
                <ReleaseNoteCard
                  key={summary.id}
                  note={summary}
                  activeCompanyId={activeCompanyId}
                  isSummary
                  screenshotCompanyScope={companyScope}
                />
              ))}
            </div>
          </section>
        )}
      </div>
    </div>
  );
}

import { type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { ArrowRight, Sparkles, X } from 'lucide-react';
import { useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';

export function MajorReleaseBanner(): ReactElement | null {
  const location = useLocation();
  const { majorNote, dismissMajorNote } = useReleaseNotesUnread();

  if (!majorNote) return null;
  if (location.pathname.replace(/\/$/, '').toLowerCase() === '/app/whats-new') return null;

  return (
    <div
      role="region"
      aria-label="Important product update"
      data-testid="major-release-banner"
      className="border-b border-primary-200 bg-primary-50/90 px-4 py-3.5 text-neutral-900 sm:px-6"
    >
      <div className="mx-auto flex max-w-screen-2xl flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="flex items-start gap-3">
          <span className="mt-0.5 flex h-8 w-8 shrink-0 items-center justify-center rounded-full bg-primary-100 text-primary-700">
            <Sparkles className="h-4 w-4" aria-hidden="true" />
          </span>
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-2">
              <span className="rounded-full bg-primary-700 px-2.5 py-0.5 text-[15px] font-semibold text-white">
                What&apos;s new
              </span>
              <p className="text-[15px] font-semibold leading-6 text-neutral-950">
                {majorNote.title}
              </p>
            </div>
            <p className="mt-1 text-[15px] leading-6 text-neutral-800">
              {majorNote.what_changed}
            </p>
          </div>
        </div>

        <div className="flex shrink-0 items-center gap-2 pl-11 sm:pl-0">
          <Link
            to={`/app/whats-new#note-${majorNote.id}`}
            className="inline-flex min-h-10 items-center gap-1.5 rounded-lg bg-primary-700 px-3.5 py-2 text-[15px] font-semibold text-white transition hover:bg-primary-800"
          >
            See what changed
            <ArrowRight className="h-4 w-4" aria-hidden="true" />
          </Link>
          <button
            type="button"
            onClick={() => void dismissMajorNote(majorNote.id)}
            aria-label="Dismiss update announcement"
            className="inline-flex min-h-10 items-center gap-1 rounded-lg border border-primary-200 bg-white px-3 py-2 text-[15px] font-medium text-neutral-700 transition hover:bg-neutral-50 hover:text-neutral-950"
          >
            <X className="h-4 w-4" aria-hidden="true" />
            <span>Dismiss</span>
          </button>
        </div>
      </div>
    </div>
  );
}

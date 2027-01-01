import { type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { ArrowRight, Sparkles, X } from 'lucide-react';
import { useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';
import { type MajorReleaseBannerNote } from '@/services/release-notes-api';

export interface MajorReleaseBannerContentProps {
  note: Pick<MajorReleaseBannerNote, 'id' | 'title' | 'what_changed'>;
  onDismiss?: () => void;
  previewOnly?: boolean;
  className?: string;
}

export function MajorReleaseBannerContent({
  note,
  onDismiss,
  previewOnly = false,
  className = '',
}: MajorReleaseBannerContentProps): ReactElement {
  return (
    <div
      role={previewOnly ? undefined : 'region'}
      aria-label={previewOnly ? undefined : 'Important product update'}
      data-testid={previewOnly ? 'major-release-banner-preview' : 'major-release-banner'}
      className={`border-b border-warning-200 bg-warning-50 px-4 py-3.5 text-warning-950 sm:px-6 ${className}`.trim()}
    >
      <div className="mx-auto flex max-w-screen-2xl flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="flex items-start gap-3">
          <span className="mt-0.5 flex h-8 w-8 shrink-0 items-center justify-center rounded-full bg-warning-100 text-warning-800">
            <Sparkles className="h-4 w-4" aria-hidden="true" />
          </span>
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-2">
              <span className="rounded-full bg-warning-100 px-2.5 py-0.5 text-[15px] font-semibold text-warning-900 ring-1 ring-inset ring-warning-300/80">
                What&apos;s new
              </span>
              <p className="text-[15px] font-semibold leading-6 text-warning-950">
                {note.title || 'Untitled update'}
              </p>
            </div>
            <p className="mt-1 text-[15px] leading-6 text-warning-900">
              {note.what_changed || 'Describe what changed so people know why to look.'}
            </p>
          </div>
        </div>

        <div className="flex shrink-0 flex-wrap items-center gap-2">
          {previewOnly ? (
            <>
              <span className="inline-flex min-h-11 items-center gap-1.5 rounded-full bg-warning-900 px-4 py-2 text-[15px] font-semibold text-white">
                See what changed
                <ArrowRight className="h-4 w-4" aria-hidden="true" />
              </span>
              <span className="inline-flex min-h-11 items-center gap-1 rounded-full border border-warning-300 bg-white px-4 py-2 text-[15px] font-medium text-warning-950">
                <X className="h-4 w-4" aria-hidden="true" />
                <span>Dismiss</span>
              </span>
            </>
          ) : (
            <>
              <Link
                to={`/app/whats-new#note-${note.id}`}
                className="inline-flex min-h-11 items-center gap-1.5 rounded-full bg-warning-900 px-4 py-2 text-[15px] font-semibold text-white transition hover:bg-warning-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-warning-500 focus-visible:ring-offset-2"
              >
                See what changed
                <ArrowRight className="h-4 w-4" aria-hidden="true" />
              </Link>
              <button
                type="button"
                onClick={onDismiss}
                aria-label="Dismiss update announcement"
                className="inline-flex min-h-11 items-center gap-1 rounded-full border border-warning-300 bg-white px-4 py-2 text-[15px] font-medium text-warning-950 transition hover:bg-warning-100/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-warning-500 focus-visible:ring-offset-2"
              >
                <X className="h-4 w-4" aria-hidden="true" />
                <span>Dismiss</span>
              </button>
            </>
          )}
        </div>
      </div>
    </div>
  );
}

export function MajorReleaseBanner({ className }: { className?: string } = {}): ReactElement | null {
  const location = useLocation();
  const { majorNote, dismissMajorNote } = useReleaseNotesUnread();

  if (!majorNote) return null;
  if (location.pathname.replace(/\/$/, '').toLowerCase() === '/app/whats-new') return null;

  return (
    <MajorReleaseBannerContent
      note={majorNote}
      className={className}
      onDismiss={() => void dismissMajorNote(majorNote.id)}
    />
  );
}

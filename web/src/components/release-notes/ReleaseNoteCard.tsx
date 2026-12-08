import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ArrowRight, ImageOff } from 'lucide-react';
import {
  formatReleaseDate,
  releaseNotesApi,
  resolveReleaseNotePath,
  type ReleaseNoteCategory,
  type ReleaseNoteItem,
  type ReleaseNoteScreenshot,
} from '@/services/release-notes-api';

const RELEASE_NOTE_CATEGORY_STYLES: Record<Exclude<ReleaseNoteCategory, 'summary'>, { label: string; className: string }> = {
  new: {
    label: 'New',
    className: 'border-emerald-200 bg-emerald-50 text-emerald-900',
  },
  changed: {
    label: 'Changed',
    className: 'border-blue-200 bg-blue-50 text-blue-900',
  },
  fixed: {
    label: 'Fixed',
    className: 'border-amber-200 bg-amber-50 text-amber-900',
  },
  moved: {
    label: 'Moved',
    className: 'border-purple-200 bg-purple-50 text-purple-900',
  },
};

const SAFE_SCREENSHOT_PATH_RE = /^\/api\/v1\/(?:admin\/)?release_notes\/[1-9]\d*\/screenshots\/[1-9]\d*$/;

function isSafeScreenshotUrl(url: string | null | undefined): url is string {
  return typeof url === 'string' && SAFE_SCREENSHOT_PATH_RE.test(url.trim());
}

interface PrivateScreenshotFigureProps {
  screenshot: ReleaseNoteScreenshot;
  companyScope?: number | null;
}

function PrivateScreenshotFigure({ screenshot, companyScope }: PrivateScreenshotFigureProps): ReactElement | null {
  const [objectUrl, setObjectUrl] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  const safeUrl = isSafeScreenshotUrl(screenshot.url) ? screenshot.url.trim() : null;

  useEffect(() => {
    if (!safeUrl) return undefined;
    let active = true;
    let createdUrl: string | null = null;
    setObjectUrl(null);
    setFailed(false);

    void releaseNotesApi
      .fetchScreenshotBlob(safeUrl, companyScope)
      .then((blob) => {
        if (!active) return;
        createdUrl = URL.createObjectURL(blob);
        setObjectUrl(createdUrl);
      })
      .catch(() => {
        if (active) setFailed(true);
      });

    return () => {
      active = false;
      if (createdUrl) {
        URL.revokeObjectURL(createdUrl);
      }
    };
  }, [safeUrl, companyScope]);

  if (!safeUrl) return null;

  return (
    <figure className="overflow-hidden rounded-xl border border-neutral-200 bg-neutral-50">
      {objectUrl ? (
        <img
          src={objectUrl}
          alt={screenshot.caption}
          className="max-h-[420px] w-full bg-white object-contain"
        />
      ) : failed ? (
        <div className="flex items-center gap-2.5 px-4 py-6 text-[15px] text-neutral-600">
          <ImageOff className="h-5 w-5 shrink-0 text-neutral-500" aria-hidden="true" />
          <span>Screenshot preview unavailable.</span>
        </div>
      ) : (
        <div className="px-4 py-8 text-center text-[15px] text-neutral-600">
          Loading screenshot…
        </div>
      )}
      <figcaption className="border-t border-neutral-200 bg-white px-4 py-2.5 text-[15px] leading-6 text-neutral-700">
        {screenshot.caption}
      </figcaption>
    </figure>
  );
}

export interface ReleaseNoteCardProps {
  note: ReleaseNoteItem;
  activeCompanyId: number | null;
  highlighted?: boolean;
  isSummary?: boolean;
  previewOnly?: boolean;
  screenshotCompanyScope?: number | null;
}

export function ReleaseNoteCard({
  note,
  activeCompanyId,
  highlighted = false,
  isSummary = false,
  previewOnly = false,
  screenshotCompanyScope,
}: ReleaseNoteCardProps): ReactElement {
  const destinationPath = resolveReleaseNotePath(note.where_path, activeCompanyId);
  const categoryBadge = !isSummary && note.category !== 'summary' ? RELEASE_NOTE_CATEGORY_STYLES[note.category] : null;
  const screenshots = Array.isArray(note.screenshots) ? note.screenshots : [];

  return (
    <article
      id={previewOnly ? undefined : `note-${note.id}`}
      data-testid={previewOnly ? 'release-note-preview-card' : `release-note-${note.id}`}
      className={`rounded-2xl border bg-white p-6 shadow-xs sm:p-7 ${
        highlighted ? 'border-primary-400 ring-2 ring-primary-200' : 'border-neutral-200'
      }`}
    >
      <div className="flex flex-wrap items-center gap-2.5">
        <time dateTime={note.released_on} className="text-[15px] font-medium text-neutral-600">
          {formatReleaseDate(note.released_on)}
        </time>
        {categoryBadge && (
          <span
            className={`inline-flex items-center rounded-full border px-3 py-0.5 text-[15px] font-semibold ${categoryBadge.className}`}
          >
            {categoryBadge.label}
          </span>
        )}
        {note.unread && !isSummary && (
          <span className="inline-flex items-center rounded-full bg-primary-100 px-2.5 py-0.5 text-[15px] font-semibold text-primary-800">
            New for you
          </span>
        )}
      </div>

      <h2 className="mt-3 font-display text-xl font-bold leading-snug text-neutral-950 sm:text-2xl">
        {note.title || 'Untitled update'}
      </h2>

      <div className="mt-5 space-y-4">
        <div>
          <h3 className="text-[15px] font-semibold text-neutral-900">What changed</h3>
          <p className="mt-1 whitespace-pre-line text-base leading-7 text-neutral-800">
            {note.what_changed || 'Describe what changed in plain language.'}
          </p>
        </div>

        <div>
          <h3 className="text-[15px] font-semibold text-neutral-900">Why</h3>
          <p className="mt-1 whitespace-pre-line text-base leading-7 text-neutral-800">
            {note.why || 'Explain why this update helps staff or clients.'}
          </p>
        </div>

        <div className="rounded-xl bg-neutral-50 px-4 py-3">
          <p className="text-[15px] leading-6 text-neutral-800">
            <span className="font-semibold text-neutral-900">Who it affects:</span>{' '}
            {note.who_it_affects}
          </p>
        </div>
      </div>

      {screenshots.length > 0 && (
        <div className="mt-5 space-y-4" aria-label="Screenshots">
          {screenshots.map((screenshot) => (
            <PrivateScreenshotFigure
              key={screenshot.id}
              screenshot={screenshot}
              companyScope={screenshotCompanyScope}
            />
          ))}
        </div>
      )}

      {note.where_label && (destinationPath || (previewOnly && note.where_path)) && (
        <div className="mt-6 flex flex-wrap items-center justify-between gap-3 border-t border-neutral-100 pt-5">
          <p className="text-[15px] text-neutral-700">
            <span className="font-semibold text-neutral-900">Where:</span> {note.where_label}
          </p>
          {previewOnly ? (
            <span
              className="inline-flex min-h-11 items-center gap-2 rounded-xl bg-primary-700 px-4 py-2.5 text-[15px] font-semibold text-white"
            >
              Take me there
              <ArrowRight className="h-4 w-4" aria-hidden="true" />
            </span>
          ) : destinationPath ? (
            <Link
              to={destinationPath}
              aria-label={`Take me there: ${note.where_label}`}
              className="inline-flex min-h-11 items-center gap-2 rounded-xl bg-primary-700 px-4 py-2.5 text-[15px] font-semibold text-white transition hover:bg-primary-800"
            >
              Take me there
              <ArrowRight className="h-4 w-4" aria-hidden="true" />
            </Link>
          ) : null}
        </div>
      )}
    </article>
  );
}

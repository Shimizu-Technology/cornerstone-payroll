import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ArrowRight, ChevronDown, ImageOff } from 'lucide-react';
import {
  formatReleaseDate,
  formatReleaseNoteWhoItAffects,
  releaseNotesApi,
  resolveReleaseNotePath,
  type ReleaseNoteCategory,
  type ReleaseNoteItem,
  type ReleaseNoteScreenshot,
} from '@/services/release-notes-api';

const RELEASE_NOTE_CATEGORY_STYLES: Record<Exclude<ReleaseNoteCategory, 'summary'>, { label: string; className: string }> = {
  new: {
    label: 'New',
    className: 'bg-success-50 text-success-800 ring-1 ring-inset ring-success-200/80',
  },
  changed: {
    label: 'Changed',
    className: 'bg-primary-50 text-primary-800 ring-1 ring-inset ring-primary-200/80',
  },
  fixed: {
    label: 'Fixed',
    className: 'bg-warning-50 text-warning-900 ring-1 ring-inset ring-warning-200/80',
  },
  moved: {
    label: 'Moved',
    className: 'bg-purple-50 text-purple-900 ring-1 ring-inset ring-purple-200/80',
  },
};

const DEFAULT_SUMMARY_AUDIENCES = new Set(['firm staff', 'client portal users', 'employees']);
const BULLET_LINE_RE = /^(?:[•●▪]|[-*])\s*/;

const SAFE_SCREENSHOT_PATH_RE = /^\/api\/v1\/(?:admin\/)?release_notes\/[1-9]\d*\/screenshots\/[1-9]\d*$/;

function isSafeScreenshotUrl(url: string | null | undefined): url is string {
  return typeof url === 'string' && SAFE_SCREENSHOT_PATH_RE.test(url.trim());
}

type SummaryContentBlock =
  | { kind: 'bullets'; items: string[] }
  | { kind: 'paragraph'; text: string };

function parseSummaryBlocks(text: string): SummaryContentBlock[] {
  const lines = text.split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  const blocks: SummaryContentBlock[] = [];

  for (const line of lines) {
    const isBullet = BULLET_LINE_RE.test(line);
    if (isBullet) {
      const item = line.replace(BULLET_LINE_RE, '').trim();
      if (!item) continue;
      const last = blocks[blocks.length - 1];
      if (last && last.kind === 'bullets') {
        last.items.push(item);
      } else {
        blocks.push({ kind: 'bullets', items: [item] });
      }
    } else {
      blocks.push({ kind: 'paragraph', text: line });
    }
  }

  return blocks;
}

function FormattedSummaryBody({ text }: { text: string }): ReactElement {
  const blocks = parseSummaryBlocks(text);
  if (blocks.length === 0) {
    return (
      <p className="max-w-[68ch] text-base leading-7 text-neutral-800">
        Describe what changed in this monthly summary.
      </p>
    );
  }

  return (
    <div className="space-y-3">
      {blocks.map((block, index) =>
        block.kind === 'bullets' ? (
          <ul
            key={index}
            className="max-w-[68ch] list-disc space-y-1.5 pl-5 text-base leading-7 text-neutral-800"
          >
            {block.items.map((item, itemIndex) => (
              <li key={itemIndex}>{item}</li>
            ))}
          </ul>
        ) : (
          <p key={index} className="max-w-[68ch] text-base leading-7 text-neutral-800">
            {block.text}
          </p>
        ),
      )}
    </div>
  );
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

export interface EarlierChangeSummaryItemProps {
  note: ReleaseNoteItem;
  activeCompanyId: number | null;
  highlighted?: boolean;
  previewOnly?: boolean;
  screenshotCompanyScope?: number | null;
}

export function EarlierChangeSummaryItem({
  note,
  activeCompanyId,
  highlighted = false,
  previewOnly = false,
  screenshotCompanyScope,
}: EarlierChangeSummaryItemProps): ReactElement {
  const destinationPath = resolveReleaseNotePath(note.where_path, activeCompanyId);
  const screenshots = Array.isArray(note.screenshots) ? note.screenshots : [];
  const formattedWho = formatReleaseNoteWhoItAffects(note.who_it_affects || '').trim();
  const showWho = Boolean(formattedWho) && !DEFAULT_SUMMARY_AUDIENCES.has(formattedWho.toLowerCase());

  return (
    <details
      id={previewOnly ? undefined : `note-${note.id}`}
      data-testid={previewOnly ? 'earlier-change-preview' : `earlier-change-${note.id}`}
      open={highlighted || previewOnly || undefined}
      className={`group scroll-mt-24 lg:scroll-mt-32 ${highlighted && !previewOnly ? 'bg-primary-50/40' : ''}`}
    >
      <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-3 px-5 py-3.5 text-left font-display text-lg font-bold text-neutral-950 transition hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:px-6 [&::-webkit-details-marker]:hidden">
        <span>{note.title || 'Earlier summary'}</span>
        <ChevronDown
          className="h-5 w-5 shrink-0 text-neutral-500 transition-transform duration-150 group-open:rotate-180"
          aria-hidden="true"
        />
      </summary>
      <div className="space-y-4 px-5 pb-5 pt-1 sm:px-6 sm:pb-6">
        <FormattedSummaryBody text={note.what_changed} />

        {note.why.trim() && (
          <p className="max-w-[68ch] whitespace-pre-line text-[15px] leading-6 text-neutral-600">
            {note.why}
          </p>
        )}

        {showWho && (
          <p className="text-[15px] leading-6 text-neutral-600">
            <span className="font-semibold text-neutral-800">Who it affects:</span> {formattedWho}
          </p>
        )}

        {screenshots.length > 0 && (
          <div className="space-y-4" aria-label="Screenshots">
            {screenshots.map((screenshot) => (
              <PrivateScreenshotFigure
                key={screenshot.id}
                screenshot={screenshot}
                companyScope={screenshotCompanyScope}
              />
            ))}
          </div>
        )}

        {note.where_label && destinationPath && (
          <div className="flex flex-wrap items-center justify-between gap-3 border-t border-neutral-100 pt-4">
            <p className="text-[15px] text-neutral-700">
              <span className="font-semibold text-neutral-900">Where:</span> {note.where_label}
            </p>
            {previewOnly ? (
              <span className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-5 py-2.5 text-[15px] font-semibold text-white">
                Take me there
                <ArrowRight className="h-4 w-4" aria-hidden="true" />
              </span>
            ) : (
              <Link
                to={destinationPath}
                aria-label={`Take me there: ${note.where_label}`}
                className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-5 py-2.5 text-[15px] font-semibold text-white transition hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2"
              >
                Take me there
                <ArrowRight className="h-4 w-4" aria-hidden="true" />
              </Link>
            )}
          </div>
        )}
      </div>
    </details>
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
  const formattedWho = formatReleaseNoteWhoItAffects(note.who_it_affects);
  const isUnreadCard = note.unread && !isSummary;

  return (
    <article
      id={previewOnly ? undefined : `note-${note.id}`}
      data-testid={previewOnly ? 'release-note-preview-card' : `release-note-${note.id}`}
      className={`scroll-mt-24 rounded-xl border bg-white p-6 sm:p-7 lg:scroll-mt-32 ${
        highlighted
          ? 'border-primary-500 ring-2 ring-primary-200'
          : isUnreadCard
            ? 'border-primary-300 ring-1 ring-primary-200/70'
            : 'border-neutral-200'
      }`}
    >
      <div className="flex flex-wrap items-center gap-2.5">
        <time dateTime={note.released_on} className="text-[15px] font-medium text-neutral-600">
          {formatReleaseDate(note.released_on)}
        </time>
        {categoryBadge && (
          <span
            className={`inline-flex items-center rounded-full px-3 py-0.5 text-[15px] font-semibold ${categoryBadge.className}`}
          >
            {categoryBadge.label}
          </span>
        )}
        {isUnreadCard && (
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
          {isSummary ? (
            <div className="mt-1">
              <FormattedSummaryBody text={note.what_changed} />
            </div>
          ) : (
            <p className="mt-1 max-w-[68ch] whitespace-pre-line text-base leading-7 text-neutral-800">
              {note.what_changed || 'Describe what changed so people know what to expect.'}
            </p>
          )}
        </div>

        <div>
          <h3 className="text-[15px] font-semibold text-neutral-900">Why</h3>
          <p className="mt-1 max-w-[68ch] whitespace-pre-line text-base leading-7 text-neutral-800">
            {note.why || 'Explain why this update helps staff or clients.'}
          </p>
        </div>

        <div className="rounded-xl bg-neutral-50 px-4 py-3">
          <p className="text-[15px] leading-6 text-neutral-800">
            <span className="font-semibold text-neutral-900">Who it affects:</span>{' '}
            {formattedWho}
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

      {note.where_label && destinationPath && (
        <div className="mt-6 flex flex-wrap items-center justify-between gap-3 border-t border-neutral-100 pt-5">
          <p className="text-[15px] text-neutral-700">
            <span className="font-semibold text-neutral-900">Where:</span> {note.where_label}
          </p>
          {previewOnly ? (
            <span
              className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-5 py-2.5 text-[15px] font-semibold text-white"
            >
              Take me there
              <ArrowRight className="h-4 w-4" aria-hidden="true" />
            </span>
          ) : destinationPath ? (
            <Link
              to={destinationPath}
              aria-label={`Take me there: ${note.where_label}`}
              className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-5 py-2.5 text-[15px] font-semibold text-white transition hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2"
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

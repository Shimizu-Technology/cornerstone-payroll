import { useCallback, useEffect, useId, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { CircleCheck, CircleX, ExternalLink, RotateCcw, Upload } from 'lucide-react';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { formatGuamDateTime } from '@/lib/utils';
import { releaseDisplay, shortHash, websiteErrorMessage } from '@/lib/website-admin';
import {
  websiteAdminApi, type WebsitePublishingStatus, type WebsiteRelease, type WebsiteScope,
} from '@/services/website-admin';
import { safeHttpsUrl } from '@/website/site-data';

/** How often a running publish is checked, and for how long. */
const BUILD_POLL_MS = 4000;
const BUILD_POLL_LIMIT = 45;

interface WebsiteReleasesProps {
  scope: WebsiteScope;
  readOnly: boolean;
  /** Unsaved changes in Pages & look aren't part of a publish. */
  hasUnsavedDraft: boolean;
  contentHref: string;
  addressHref: string;
  onPublished: () => void;
}

/**
 * Publishing turns the saved pages into a static copy that stays online
 * even when the app is down; each publish is a numbered release, and any
 * earlier release can be put back in one step.
 */
export function WebsiteReleases({ scope, readOnly, hasUnsavedDraft, contentHref, addressHref, onPublished }: WebsiteReleasesProps): ReactElement {
  const ids = useId();
  const [status, setStatus] = useState<WebsitePublishingStatus>();
  const [releases, setReleases] = useState<WebsiteRelease[]>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [polls, setPolls] = useState(0);
  const [failure, setFailure] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [rollbackTarget, setRollbackTarget] = useState<WebsiteRelease | null>(null);
  const [publishing, runPublish] = useSingleFlight();
  const [rollingBack, runRollback] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    Promise.all([websiteAdminApi.publishing(scope, controller.signal), websiteAdminApi.releases(scope, controller.signal)])
      .then(([nextStatus, nextReleases]) => {
        if (controller.signal.aborted) return;
        setLoadError(undefined);
        setStatus(nextStatus);
        setReleases(nextReleases.releases);
      })
      .catch(() => { if (!controller.signal.aborted) setLoadError('Publishing details couldn’t be loaded. Check your connection and try again.'); });
    return () => controller.abort();
  }, [scope, attempt]);

  const reload = useCallback(() => setAttempt((value) => value + 1), []);
  const building = status?.building_release ?? releases?.find((release) => release.status === 'building') ?? null;

  // When a build finishes (live or failed), the page's status line and the address lock
  // change too, so the page reloads its overview once.
  const wasBuilding = useRef(false);
  const buildingNow = Boolean(building);
  useEffect(() => {
    if (!releases) return;
    if (wasBuilding.current && !buildingNow) onPublished();
    wasBuilding.current = buildingNow;
  }, [buildingNow, releases, onPublished]);

  // While a release builds, check back until it's live or failed.
  useEffect(() => {
    if (!building || polls >= BUILD_POLL_LIMIT) return undefined;
    const timer = window.setTimeout(() => { setPolls((value) => value + 1); reload(); }, BUILD_POLL_MS);
    return () => window.clearTimeout(timer);
  }, [building, polls, reload]);

  const publish = () => runPublish(async () => {
    setFailure(undefined);
    setNotice(undefined);
    try {
      const { release } = await websiteAdminApi.publish(scope);
      setNotice(`Release ${release.version_number} is being published. This page updates when it’s live.`);
      setPolls(0);
      reload();
      onPublished();
    } catch (error) {
      setFailure(websiteErrorMessage(error, 'Publishing couldn’t start.'));
      reload();
    }
  });

  const rollback = () => runRollback(async () => {
    const target = rollbackTarget;
    if (!target) return;
    setFailure(undefined);
    setNotice(undefined);
    try {
      const result = await websiteAdminApi.rollback(scope, target.id);
      setRollbackTarget(null);
      setNotice(`Release ${result.release.version_number} is live again.`);
      reload();
      onPublished();
    } catch (error) {
      setRollbackTarget(null);
      setFailure(websiteErrorMessage(error, 'The rollback didn’t finish.'));
      reload();
    }
  });

  if (loadError) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>{loadError}</span>
        <Button type="button" variant="outline" onClick={reload}>Try again</Button>
      </Alert>
    );
  }
  if (!status || !releases) return <p role="status" className="text-sm text-neutral-600">Loading publishing details…</p>;

  const failing = status.readiness_checks.filter((check) => check.status === 'failed');
  const live = status.live_release;
  const liveUrl = status.default_host && status.site_status === 'published' ? safeHttpsUrl(`https://${status.default_host}`) : null;
  const canPublish = !readOnly && failing.length === 0 && !building;

  return (
    <div className="space-y-6">
      <section aria-labelledby={`${ids}-now`} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div className="min-w-0">
            <h3 id={`${ids}-now`} className="text-base font-bold text-neutral-950">What visitors see</h3>
            <p className="mt-1 text-sm text-neutral-700" data-testid="website-live-summary">
              {live
                ? `Release ${live.version_number}, published ${formatGuamDateTime(live.published_at, { second: undefined })} (Guam time).`
                : status.site_status === 'unpublished' ? 'The site is offline.' : 'Nothing is published yet.'}
            </p>
            {liveUrl && (
              <a href={liveUrl} target="_blank" rel="noopener noreferrer" className="inline-flex min-h-11 items-center gap-2 text-sm font-semibold text-primary-700 underline-offset-4 hover:underline">
                Open the live site<ExternalLink aria-hidden="true" className="h-4 w-4" /><span className="sr-only">(opens in a new tab)</span>
              </a>
            )}
          </div>
          {!readOnly && (
            <Button type="button" loading={publishing} disabled={!canPublish} onClick={() => { void publish(); }}>
              <Upload aria-hidden="true" className="mr-2 h-4 w-4" />Publish saved changes
            </Button>
          )}
        </div>
        {building && <Alert tone="info" role="status">Release {building.version_number} is being published…</Alert>}
        {hasUnsavedDraft && !readOnly && (
          <Alert tone="warning">
            You have unsaved changes in Pages & look. A publish uses the saved website only.{' '}
            <Link to={contentHref} className="font-semibold underline underline-offset-4">Go to Pages & look</Link>
          </Alert>
        )}
        {failing.length > 0 && (
          <div>
            <h4 className="text-sm font-semibold text-neutral-900">Before you can publish</h4>
            <ul className="mt-2 space-y-2" aria-label="Publishing checks">
              {status.readiness_checks.map((check) => (
                <li key={check.key} className="flex gap-2 text-sm">
                  {check.status === 'passed'
                    ? <CircleCheck aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-success-700" />
                    : <CircleX aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-danger-700" />}
                  <span><span className="font-semibold text-neutral-900">{check.label}</span><span className="sr-only">{check.status === 'passed' ? ' (passed)' : ' (not passed)'}</span></span>
                </li>
              ))}
            </ul>
            {!status.publishing_on && (
              <p className="mt-2 text-sm text-neutral-700">Turn publishing on in <Link to={addressHref} className="font-semibold text-primary-700 underline underline-offset-4">Address & publishing</Link>.</p>
            )}
            {status.publisher_unavailable_reason && <p className="mt-2 text-sm text-neutral-700">{status.publisher_unavailable_reason}</p>}
          </div>
        )}
        {notice && <Alert tone="success" role="status">{notice}</Alert>}
        {failure && <Alert tone="error">{failure}</Alert>}
      </section>

      <section aria-labelledby={`${ids}-history`} className="space-y-3">
        <div>
          <h3 id={`${ids}-history`} className="text-base font-bold text-neutral-950">Release history</h3>
          <p className="text-sm text-neutral-600">Each publish is kept. Put an earlier one back in one step if something looks wrong. Times are Guam time.</p>
        </div>
        {releases.length === 0 ? <p className="text-sm text-neutral-700">No releases yet.</p> : (
          <ol className="space-y-3">
            {releases.map((release) => {
              const display = releaseDisplay(release);
              const hash = shortHash(release.content_sha256);
              return (
                <li key={release.id} data-testid={`website-release-${release.version_number}`} className="flex min-w-0 flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-3 sm:flex-row sm:items-start sm:justify-between sm:p-4">
                  <div className="min-w-0 space-y-1">
                    <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">Release {release.version_number}<Badge variant={display.variant}>{display.label}</Badge></p>
                    <p className="text-sm text-neutral-700">
                      {release.published_at ? `Published ${formatGuamDateTime(release.published_at, { second: undefined })}` : `Started ${formatGuamDateTime(release.created_at, { second: undefined })}`}
                      {release.file_count ? ` · ${release.file_count} files` : ''}
                    </p>
                    {hash && <p className="break-all text-xs text-neutral-600">Content fingerprint {hash}</p>}
                    {release.notes && <p className={`whitespace-pre-line break-words text-sm ${release.status === 'failed' ? 'text-danger-700' : 'text-neutral-700'}`}>{release.notes}</p>}
                  </div>
                  {!readOnly && release.rollback_eligible && (
                    <Button type="button" variant="outline" disabled={rollingBack || Boolean(building) || !status.publishing_on} onClick={() => setRollbackTarget(release)}>
                      <RotateCcw aria-hidden="true" className="mr-2 h-4 w-4" />Put release {release.version_number} back
                    </Button>
                  )}
                </li>
              );
            })}
          </ol>
        )}
      </section>

      <TaxDialog
        open={Boolean(rollbackTarget)}
        onOpenChange={(open) => { if (!open) setRollbackTarget(null); }}
        busy={rollingBack}
        title={rollbackTarget ? `Put release ${rollbackTarget.version_number} back online?` : 'Roll back'}
        description="Visitors see that earlier version within a minute. The current release stays in the history, so you can switch back."
        footer={(
          <>
            <Button type="button" variant="ghost" disabled={rollingBack} onClick={() => setRollbackTarget(null)}>Cancel</Button>
            <Button type="button" loading={rollingBack} onClick={() => { void rollback(); }}>Roll back</Button>
          </>
        )}
      >
        <p className="text-sm text-neutral-700">Your saved pages in Pages & look don’t change. Publish again later to put them online.</p>
      </TaxDialog>
    </div>
  );
}

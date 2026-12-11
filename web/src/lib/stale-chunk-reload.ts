// After a deploy, a tab that stayed open still asks for the old build's hashed
// chunks, which no longer exist. The error boundary then reloads the page once
// so the tab picks up the new build. The guard is keyed by build: if the same
// build fails again after its reload, the chunk is really broken and the
// normal error screen shows instead of reloading forever.

import { reloadPage } from './reload-page';

export const STALE_CHUNK_RELOAD_KEY = 'cornerstone:stale-chunk-reload';

// A reload normally replaces the page well within this. If it has not, the user
// cancelled a "Leave site?" prompt or the request stalled.
export const STALE_RELOAD_STALL_MS = 4_000;

// Chrome, Firefox, Safari, and Vite's CSS preload helper, in that order.
const STALE_CHUNK_MESSAGE = /Failed to fetch dynamically imported module|error loading dynamically imported module|Importing a module script failed|Unable to preload CSS for/i;

type GuardOptions = { buildId?: string; storage?: Storage | null };
type ReloadOptions = GuardOptions & { reload?: () => void };

export function isStaleChunkError(error: unknown): boolean {
  return error instanceof Error && STALE_CHUNK_MESSAGE.test(error.message);
}

/** Pure read, safe during render: would this error get its one reload? */
export function canReloadForStaleChunk(
  error: unknown,
  { buildId = __APP_BUILD_ID__, storage = safeSessionStorage() }: GuardOptions = {},
): boolean {
  if (!isStaleChunkError(error) || !storage) return false;
  try {
    return storage.getItem(STALE_CHUNK_RELOAD_KEY) !== buildId;
  } catch {
    return false;
  }
}

/**
 * Records the attempt for this build and reloads. Call it from an effect, after
 * commit. Returns false, without reloading, when the error is not a stale chunk,
 * this build already had its reload, or the guard could not be saved.
 */
export function reloadForStaleChunk(
  error: unknown,
  { buildId = __APP_BUILD_ID__, storage = safeSessionStorage(), reload = reloadPage }: ReloadOptions = {},
): boolean {
  if (!canReloadForStaleChunk(error, { buildId, storage }) || !storage) return false;
  try {
    storage.setItem(STALE_CHUNK_RELOAD_KEY, buildId);
    // Some privacy shims drop writes silently. Without a saved guard a broken chunk could reload forever.
    if (storage.getItem(STALE_CHUNK_RELOAD_KEY) !== buildId) return false;
  } catch {
    return false;
  }
  reload();
  return true;
}

function safeSessionStorage(): Storage | null {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

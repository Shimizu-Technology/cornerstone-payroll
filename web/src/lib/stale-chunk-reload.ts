// After a deploy, a tab that stayed open still asks for the old build's hashed
// chunks, which no longer exist. The error boundary then reloads the page once
// so the tab picks up the new build. The guard is keyed by build: if the same
// build fails again after its reload, the chunk is really broken and the
// normal error screen shows instead of reloading forever.

export const STALE_CHUNK_RELOAD_KEY = 'cornerstone:stale-chunk-reload';

// Chrome, Firefox, Safari, and Vite's CSS preload helper, in that order.
const STALE_CHUNK_MESSAGE = /Failed to fetch dynamically imported module|error loading dynamically imported module|Importing a module script failed|Unable to preload CSS for/i;

let reloadStarted = false;

export function isStaleChunkError(error: unknown): boolean {
  return error instanceof Error && STALE_CHUNK_MESSAGE.test(error.message);
}

/**
 * Reloads the page once per build for a failed chunk load. Returns true when a
 * reload is under way, so the caller shows "Updating" instead of an error.
 */
export function reloadForStaleChunk(
  error: unknown,
  { buildId = __APP_BUILD_ID__, storage = safeSessionStorage(), reload = () => window.location.reload() } = {},
): boolean {
  if (reloadStarted) return true;
  if (!isStaleChunkError(error) || !storage) return false;
  try {
    if (storage.getItem(STALE_CHUNK_RELOAD_KEY) === buildId) return false;
    storage.setItem(STALE_CHUNK_RELOAD_KEY, buildId);
  } catch {
    // Without a working guard a broken chunk could reload forever.
    return false;
  }
  reloadStarted = true;
  reload();
  return true;
}

export function resetStaleChunkReloadForTests(): void {
  reloadStarted = false;
}

function safeSessionStorage(): Storage | null {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

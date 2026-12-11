// Every request the staff app sends goes through trackedFetch (a test fails on
// a bare fetch() in staff code). A write moves the read generation forward
// when it starts and again when it settles, and counts as in flight between
// the two. Prefetched reads remember the generation they started in and are
// never served from an older one, so nothing read before a save is shown after it.

let readGeneration = 0;
let writesInFlight = 0;

// The only posts that leave the read generation alone. Both fire on every
// navigation and write no record any read returns: a 60-second socket ticket
// and the signed-in user's presence ping. Treating them as writes discarded
// every prefetch on every navigation. Matched on the exact API path.
const SESSION_ONLY_POSTS = /\/api\/v1\/(?:cable_ticket|activity\/heartbeat)$/;

// A Request passed without init carries its own method.
function requestMethod(init?: RequestInit, input?: RequestInfo | URL): string {
  return (init?.method || (input instanceof Request ? input.method : '') || 'GET').toUpperCase();
}

function sessionOnlyPost(input: RequestInfo | URL, init?: RequestInit): boolean {
  if (requestMethod(init, input) !== 'POST') return false;
  try {
    const url = input instanceof Request ? input.url : String(input);
    return SESSION_ONLY_POSTS.test(new URL(url, 'http://local.invalid').pathname);
  } catch {
    return false;
  }
}

export function isReadRequest(init?: RequestInit, input?: RequestInfo | URL): boolean {
  return ['GET', 'HEAD'].includes(requestMethod(init, input));
}

/** The current read generation; a prefetched read from an older one is stale. */
export function currentReadGeneration(): number {
  return readGeneration;
}

/** True while any write is between its start and its answer. */
export function writeInFlight(): boolean {
  return writesInFlight > 0;
}

/** Makes every earlier read stale: after a write, or when the signed-in identity or scope changes. */
export function invalidateReads(): void {
  readGeneration += 1;
}

export async function trackedFetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
  if (isReadRequest(init, input) || sessionOnlyPost(input, init)) return fetch(input, init);
  invalidateReads();
  writesInFlight += 1;
  try {
    return await fetch(input, init);
  } finally {
    writesInFlight -= 1;
    invalidateReads();
  }
}

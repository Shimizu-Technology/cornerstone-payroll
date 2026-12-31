/**
 * Why someone asked for a payroll file: they pressed Print or Save, or only
 * opened it. The request that fetches the file carries it, so the pay run's
 * print history can say what happened. A page can't know whether paper came
 * out, only that the print window opened.
 */
export type FilePurpose = 'print' | 'save' | 'view';

let requested: FilePurpose | undefined;

/**
 * Runs one file request with its purpose. `request` must call the API
 * directly: the purpose is read while that call starts, before any waiting,
 * so two requests can't mix up theirs.
 */
export function forPurpose<T>(purpose: FilePurpose, request: () => Promise<T>): Promise<T> {
  const previous = requested;
  requested = purpose;
  try {
    return request();
  } finally {
    requested = previous;
  }
}

/** The purpose of the request being started now, if the screen gave one. */
export const currentFilePurpose = (): FilePurpose | undefined => requested;

// How to record what later happens to a file already on screen.
type Recorder = (purpose: 'print' | 'save') => Promise<unknown>;
const recorders = new WeakMap<Blob, Recorder>();
const listeners = new Set<() => void>();

/** Called when the server says it recorded a file being fetched. */
export function rememberFile(blob: Blob, recorder: Recorder): void {
  recorders.set(blob, recorder);
  announce();
}

/**
 * Records that an open file was printed or saved from its preview. It never
 * throws and nothing waits for it: printing works even when this fails.
 */
export function recordFileUse(blob: Blob | null | undefined, purpose: 'print' | 'save'): void {
  const record = blob ? recorders.get(blob) : undefined;
  if (!record) return;
  try {
    void record(purpose).then(announce, () => undefined);
  } catch {
    // The file still prints or saves; only the history misses this line.
  }
}

/** Tells the print history that a new line may be waiting. */
export function onFileRecorded(listener: () => void): () => void {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}

function announce(): void {
  listeners.forEach((listener) => listener());
}

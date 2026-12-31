import { useCallback, useState } from 'react';
import { useReadySession } from './contexts';
import { isSessionError } from './useEmployeeData';

/**
 * Hands a PDF held in memory to the browser as a download. The PDF came from
 * the API with no-store, so it isn't kept in the HTTP cache, and the object URL
 * is released once the browser has it.
 */
export function savePdf(blob: Blob, filename: string): void {
  saveAttachment(blob.type === 'application/pdf' ? blob : new Blob([blob], { type: 'application/pdf' }), filename);
}

/** Hands any file held in memory (a CSV, for example) to the browser as a download. */
export function saveAttachment(blob: Blob, filename: string): void {
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = filename;
  link.rel = 'noopener';
  document.body.appendChild(link);
  link.click();
  link.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

export type DownloadState = 'idle' | 'working' | 'failed' | 'offline' | 'network' | 'employee_app_unavailable';

/**
 * One download button's state: "Downloading…", then done, or a short message
 * with Try again.
 */
export function useDownload(fetchPdf: () => Promise<Blob>, filename: string, attachment = false): { state: DownloadState; start: () => void } {
  const save = useCallback((blob: Blob) => {
    if (attachment) saveAttachment(blob, filename);
    else savePdf(blob, filename);
  }, [filename, attachment]);
  return usePrivateFile(fetchPdf, save);
}

/**
 * Asks the API for a private file, hands it to `onReady` and keeps the button's
 * state. A session failure goes to the app shell.
 */
export function usePrivateFile<T>(fetchFile: () => Promise<T>, onReady: (file: T) => void): { state: DownloadState; start: () => void } {
  const { reportError } = useReadySession();
  const [state, setState] = useState<DownloadState>('idle');
  const start = useCallback(() => {
    setState('working');
    fetchFile().then((file) => {
      onReady(file);
      setState('idle');
    }, (error: unknown) => {
      // Signed out or access ended: the session's own screen, as for any other load.
      if (isSessionError(error)) {
        setState('idle');
        reportError(error);
      } else {
        const kind = (error as { kind?: string } | null)?.kind;
        setState(
          kind === 'offline' ? 'offline'
            : kind === 'network' ? 'network'
              : kind === 'employee_app_unavailable' ? 'employee_app_unavailable'
                : 'failed',
        );
      }
    });
  }, [fetchFile, onReady, reportError]);
  return { state, start };
}

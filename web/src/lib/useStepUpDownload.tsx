import { useCallback, useRef, useState, type ReactNode } from 'react';
import { FullCopyReasonForm } from '@/components/employees/FullCopyReasonForm';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { ApiError, type BlobDownload } from '@/services/api';
import { signedFormUploadsApi } from '@/services/signed-form-uploads';
import { readDownload, sendDownloadRequest, type DownloadRequest } from '@/services/step-up-download';

/**
 * A file download that can ask for the person's own fresh second factor:
 * when the API answers with Clerk's reverification, Clerk prompts and the
 * request goes out again, instead of ending on the 403.
 */
export function useStepUpDownload() {
  const send = useOptionalStepUpRequest(
    (token: string, companyId: number, path: string, request: DownloadRequest) =>
      sendDownloadRequest(token, companyId, path, request),
  );
  return useCallback(
    async (companyId: number, path: string, request: DownloadRequest): Promise<BlobDownload> =>
      readDownload(await send(companyId, path, request), { readOnly: request.method === 'GET' }),
    [send],
  );
}

export function apiErrorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return undefined;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

const STILL_FINISHING = 'Another scan download is still finishing. Try again when it is done.';

interface PendingScan {
  path: string;
  resolve: (download: BlobDownload | null) => void;
  reject: (error: unknown) => void;
}

/**
 * A signed W-4 or W-9 scan. Staff download it as before. For a client
 * manager, once the company's form gate is open a scan is a full copy: the
 * API asks for a reason (code full_copy_reason_required), this shows the
 * reason form in `reasonPrompt`, and the retry goes through the second-factor
 * step-up. The retry is a POST with the reason in its JSON body, so the reason
 * never appears in a URL (proxy and CDN logs). `download` resolves to null if
 * the manager cancels.
 *
 * One prompt at a time: a new scan's prompt replaces an earlier one that is
 * still waiting (the earlier download resolves to null), but while a reason is
 * being sent, another download is refused, and a finished request clears the
 * prompt only if it is still the one it answered.
 */
export function useScanDownload(audience: 'client' | 'staff', companyId: number) {
  const stepUpDownload = useStepUpDownload();
  const [pending, setPending] = useState<PendingScan | null>(null);
  const [busy, setBusy] = useState(false);
  const pendingRef = useRef<PendingScan | null>(null);
  const submittingRef = useRef(false);

  const settle = useCallback((next: PendingScan | null) => {
    pendingRef.current = next;
    setPending(next);
  }, []);

  const download = useCallback(
    async (employeeId: number, uploadId: number): Promise<BlobDownload | null> => {
      if (audience !== 'client') {
        return signedFormUploadsApi.download({ employeeId, uploadId, audience: 'admin', companyId });
      }
      if (submittingRef.current) throw new Error(STILL_FINISHING);
      const path = `/client/employees/${employeeId}/signed_form_uploads/${uploadId}/download`;
      try {
        return await stepUpDownload(companyId, path, { method: 'GET' });
      } catch (error) {
        if (apiErrorCode(error) !== 'full_copy_reason_required') throw error;
        if (submittingRef.current) throw new Error(STILL_FINISHING);
        pendingRef.current?.resolve(null);
        return new Promise<BlobDownload | null>((resolve, reject) => settle({ path, resolve, reject }));
      }
    },
    [audience, companyId, settle, stepUpDownload],
  );

  const reasonPrompt: ReactNode = pending ? (
    <FullCopyReasonForm
      key={pending.path}
      busy={busy}
      onCancel={() => {
        if (submittingRef.current || pendingRef.current !== pending) return;
        pending.resolve(null);
        settle(null);
      }}
      onSubmit={(reason) => {
        if (submittingRef.current || pendingRef.current !== pending) return;
        const owner = pending;
        submittingRef.current = true;
        setBusy(true);
        stepUpDownload(companyId, owner.path, { method: 'POST', body: { reason } })
          .then((result) => owner.resolve(result), (error: unknown) => owner.reject(error))
          .finally(() => {
            submittingRef.current = false;
            setBusy(false);
            if (pendingRef.current === owner) settle(null);
          });
      }}
    />
  ) : null;

  return { download, reasonPrompt };
}

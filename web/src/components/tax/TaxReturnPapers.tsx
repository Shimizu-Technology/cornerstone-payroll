import { useCallback, useState, type ReactElement } from 'react';
import { FileQuestion, Paperclip } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { signatureComplete } from '@/lib/tax-practice';
import type { TaxDocumentRequest, TaxReturnDetail } from '@/services/tax-practice';
import { ReturnCard } from './ReturnCard';
import { SignedReturnOffer } from './SignedReturnOffer';
import { TaxDocumentRequests } from './TaxDocumentRequests';
import { TaxDocumentVault } from './TaxDocumentVault';
import { TaxPanelErrorBoundary } from './TaxPanelErrorBoundary';
import { TaxPreparerPacketButton } from './TaxPreparerPacketButton';

export type AddingPaper = 'paper' | 'signed';

interface Props {
  taxReturn: TaxReturnDetail;
  asking: boolean;
  onAskingChange: (asking: boolean) => void;
  adding?: AddingPaper;
  onAddingChange: (adding?: AddingPaper) => void;
  /** The next step asked what came in. */
  receiving: boolean;
  onReceivingDone: () => void;
  /** How many papers the client still owes, once known. */
  onWaiting: (waiting: number) => void;
  onSaved: (saved: TaxReturnDetail) => void;
  onSigned: (saved: TaxReturnDetail, message: string) => void;
  onDocumentsChanged: (delta: number) => void;
  /** What was asked for, or what came in, changed on the server. */
  onChanged: () => void;
}

/** What we asked for and the files that came in, together. The two lists keep each other current. */
export function TaxReturnPapers({
  taxReturn, asking, onAskingChange, adding, onAddingChange, receiving, onReceivingDone, onWaiting, onSaved, onSigned, onDocumentsChanged, onChanged,
}: Props): ReactElement {
  // A file the client sent shows among the files, and a file deleted there shows on the request it answered.
  const [clientFiles, setClientFiles] = useState(0);
  const [deletes, setDeletes] = useState(0);
  // Deleting a file says what it asks the client for again; if staff have that in another file, they choose it above.
  const [asked, setAsked] = useState<{ requests: TaxDocumentRequest[]; clientSees: boolean }>();
  const [receiveId, setReceiveId] = useState<number>();
  const [signedForm, setSignedForm] = useState<string>();
  const firstWaiting = asked?.requests.find((request) => request.status === 'needed')?.id;

  const requestsLoaded = useCallback((requests: TaxDocumentRequest[], clientSees: boolean) => {
    setAsked({ requests, clientSees });
    onWaiting(requests.filter((request) => request.status === 'needed').length);
  }, [onWaiting]);
  const receiveOpened = useCallback(() => { setReceiveId(undefined); onReceivingDone(); }, [onReceivingDone]);
  const clientSentFile = useCallback(() => { setClientFiles((value) => value + 1); onChanged(); }, [onChanged]);
  const closeAdd = () => { setSignedForm(undefined); onAddingChange(undefined); };

  return (
    <ReturnCard part="documents" title="Papers" actions={<>
      <Button type="button" variant="ghost" size="sm" onClick={() => onAskingChange(true)}><FileQuestion aria-hidden="true" className="mr-1.5 h-4 w-4" />Ask for a paper</Button>
      <Button type="button" variant="outline" size="sm" onClick={() => onAddingChange('paper')}><Paperclip aria-hidden="true" className="mr-1.5 h-4 w-4" />Add a paper</Button>
    </>}
    >
      <div className="mt-1 space-y-2">
        <TaxPanelErrorBoundary title="What you asked the client for couldn’t be shown. Nothing was lost.">
          <TaxDocumentRequests
            returnId={taxReturn.id}
            asking={asking}
            onAskingChange={onAskingChange}
            onClientFile={clientSentFile}
            onRequests={requestsLoaded}
            receiveId={receiveId ?? (receiving ? firstWaiting : undefined)}
            receiveAny={receiveId === undefined && receiving}
            onReceiveOpened={receiveOpened}
            onReturnSaved={onSaved}
            onChanged={onChanged}
            onAddFile={() => onAddingChange('paper')}
            refreshKey={deletes}
          />
        </TaxPanelErrorBoundary>
        <TaxPanelErrorBoundary title="The files couldn’t be shown. Nothing was lost.">
          <TaxDocumentVault
            returnId={taxReturn.id}
            adding={adding}
            onAddingChange={(next) => (next ? onAddingChange(next) : closeAdd())}
            refreshKey={clientFiles}
            requests={asked?.requests}
            clientSeesRequests={asked?.clientSees}
            onHaveAnotherFile={setReceiveId}
            onDocumentsChanged={(delta) => {
              onDocumentsChanged(delta);
              if (delta < 0) {
                setDeletes((value) => value + 1);
                onChanged();
              }
            }}
            onSignedForm={(document) => {
              if (signatureComplete(taxReturn.signature_status)) return false;
              setSignedForm(document.filename);
              return true;
            }}
            offer={signedForm && (
              <SignedReturnOffer
                filename={signedForm} returnId={taxReturn.id} onClose={closeAdd}
                onSigned={(saved, message) => { closeAdd(); onSigned(saved, message); }}
              />
            )}
          />
        </TaxPanelErrorBoundary>
        {(taxReturn.document_count ?? 0) > 0 && (
          <div className="border-t border-neutral-200 pt-2"><TaxPreparerPacketButton returnId={taxReturn.id} documentCount={taxReturn.document_count} /></div>
        )}
      </div>
    </ReturnCard>
  );
}
